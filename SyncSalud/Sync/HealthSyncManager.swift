import Foundation
import HealthKit
import SwiftData
import Observation

@Observable
final class HealthSyncManager {
    // MARK: - Properties

    private let healthService = HealthKitService()
    private var modelContext: ModelContext?

    private(set) var isSyncing = false
    private(set) var lastSyncDate: Date?
    private(set) var lastSyncCount = 0
    private(set) var lastError: String?
    private(set) var syncProgress: Double = 0
    private(set) var needsVaultRefresh = false

    private(set) var isBackfilling = false
    private(set) var backfillProgress: Int = 0
    private var backfillTask: Task<Void, Never>?

    /// Fecha del último sync completada (no iniciada)
    private var lastCompletedSync: Date? {
        get { UserDefaults.standard.object(forKey: "lastCompletedSync") as? Date }
        set { UserDefaults.standard.set(newValue, forKey: "lastCompletedSync") }
    }

    /// Si ya hicimos el primer sync completo
    private var hasDoneInitialSync: Bool {
        get { UserDefaults.standard.bool(forKey: "hasDoneInitialSync") }
        set { UserDefaults.standard.set(newValue, forKey: "hasDoneInitialSync") }
    }

    // MARK: - Configuración del contexto

    func configure(with context: ModelContext) {
        self.modelContext = context
    }

    func clearVaultRefreshFlag() {
        needsVaultRefresh = false
    }

    // MARK: - HR Backfill

    /// Rellena avgHeartRate en workouts sin HR, en background (máx 200 por ronda).
    /// Usa un context propio del container compartido (no el de UI).
    func startHeartRateBackfill() {
        guard !isBackfilling else { return }
        isBackfilling = true
        backfillProgress = 0

        backfillTask = Task {
            defer { Task { @MainActor in self.isBackfilling = false } }

            // Context dedicado del container compartido (no el de UI, esto corre en background).
            let context = ModelContext(AppModelContainer.shared)

            var descriptor = FetchDescriptor<WorkoutRecord>(
                predicate: #Predicate { $0.avgHeartRate == nil },
                sortBy: [SortDescriptor(\.startDate, order: .reverse)]
            )
            descriptor.fetchLimit = 200
            let records = (try? context.fetch(descriptor)) ?? []

            print("📊 HR backfill: \(records.count) workouts sin HR")
            var updated = 0
            for record in records {
                guard !Task.isCancelled else { break }
                if let hr = await healthService.fetchAverageHeartRate(
                    from: record.startDate, to: record.endDate
                ) {
                    record.avgHeartRate = hr
                    updated += 1
                    let count = updated
                    await MainActor.run { self.backfillProgress = count }
                }
                if updated % 10 == 0, updated > 0 {
                    try? context.save()
                }
            }
            if updated > 0 { try? context.save() }
            print("📊 HR backfill completado: \(updated)/\(records.count) actualizados")
        }
    }

    func cancelHeartRateBackfill() {
        backfillTask?.cancel()
        backfillTask = nil
    }

    // MARK: - Sincronización

    /// Sincroniza desde HealthKit: lee workouts nuevos y los guarda en SwiftData
    /// - Parameters:
    ///   - force: Si true, ignora el throttle de 5 minutos y el límite de primer año
    ///   - from: Fecha de inicio del rango a sincronizar (nil = automático)
    ///   - to: Fecha de fin del rango a sincronizar (nil = ahora)
    func syncFromHealthKit(force: Bool = false, from: Date? = nil, to: Date? = nil) async {
        guard !isSyncing else {
            print("⚠️ Sync ya en progreso, ignorando...")
            return
        }

        // Context dedicado del container compartido. NO usar el modelContext de la UI
        // (MainActor-bound, no thread-safe): esta función corre fuera del main thread.
        let modelContext = ModelContext(AppModelContainer.shared)

        if !force, let lastSync = lastCompletedSync, Date().timeIntervalSince(lastSync) < 300 {
            print("⏸️ Sync reciente (\(Int(Date().timeIntervalSince(lastSync)))s), saltando")
            return
        }

        await MainActor.run {
            isSyncing = true
            syncProgress = 0
            lastError = nil
        }
        defer {
            Task { @MainActor in
                isSyncing = false
                syncProgress = 1.0
            }
        }

        // 1. Asegurar autorización
        await healthService.requestAuthorization()
        guard healthService.isAuthorized else {
            await MainActor.run {
                lastError = "HealthKit no autorizado"
            }
            logSync(type: SyncLog.SyncType.healthKitImport, count: 0, success: false, error: "HealthKit no autorizado")
            return
        }

        // 2. Determinar fecha de inicio y fin
        // Prioridad: parámetros explícitos > lógica automática
        let fromDate: Date?
        let toDate: Date

        if let explicitFrom = from, let explicitTo = to {
            // Rango explícito del usuario
            fromDate = explicitFrom
            toDate = explicitTo
        } else if hasDoneInitialSync, let last = lastCompletedSync, !force {
            // Sync incremental: desde el último sync
            fromDate = last
            toDate = Date()
        } else if !force {
            // Primer sync automático: solo el último año
            fromDate = Calendar.current.date(byAdding: .year, value: -1, to: Date())
            toDate = Date()
        } else {
            // Force sync sin rango: todo el historial
            fromDate = nil
            toDate = Date()
        }

        await MainActor.run { syncProgress = 0.1 }

        // 3. Limpiar duplicados existentes antes de empezar
        if from == nil && to == nil { // solo en sync automático, no en filtro manual
            cleanDuplicates(context: modelContext)
        }

        // 4. Fetch workouts desde HealthKit
        let workouts: [HKWorkout]
        do {
            workouts = try await healthService.fetchWorkouts(from: fromDate, to: toDate)
        } catch {
            let msg = "Error al leer HealthKit: \(error.localizedDescription)"
            await MainActor.run { lastError = msg }
            // No avanzar lastCompletedSync/hasDoneInitialSync: un fallo real no debe
            // marcarse como sync exitoso ni saltarse el próximo intento.
            logSync(type: SyncLog.SyncType.healthKitImport, count: 0, success: false, error: msg)
            return
        }
        await MainActor.run { syncProgress = 0.3 }

        print("📊 HealthKit devolvió \(workouts.count) workouts desde \(fromDate?.description ?? "inicio")")

        guard !workouts.isEmpty else {
            lastCompletedSync = Date()
            hasDoneInitialSync = true
            logSync(type: SyncLog.SyncType.healthKitImport, count: 0, success: true)
            return
        }

        // 5. Obtener healthKitIDs existentes para deduplicación
        var existingIDs = fetchExistingHealthKitIDs(context: modelContext)
        await MainActor.run { syncProgress = 0.4 }

        // 6. Mapear y filtrar duplicados
        var newCount = 0
        var skipCount = 0

        for (index, hkWorkout) in workouts.enumerated() {
            let hkID = hkWorkout.uuid.uuidString

            if existingIDs.contains(hkID) {
                skipCount += 1
                continue  // Ya existe, no hacer nada
            }

            // Crear nuevo registro
            let record = WorkoutRecord.fromHKWorkout(hkWorkout)

            // HR solo en syncs incrementales pequeños — syncs iniciales grandes (≥20 workouts)
            // se saltean para no bloquear UI; los syncs siguientes añaden pocos y sí buscan HR
            if workouts.count < 20 {
                if let avgHR = await healthService.fetchAverageHeartRate(for: hkWorkout) {
                    record.avgHeartRate = avgHR
                }
            }

            modelContext.insert(record)
            existingIDs.insert(hkID)
            newCount += 1

            // Guardar progreso cada 50 inserts
            if newCount % 50 == 0 {
                do {
                    try modelContext.save()
                } catch {
                    let msg = "Error en save parcial: \(error.localizedDescription)"
                    print("⚠️ \(msg)")
                    logSync(type: SyncLog.SyncType.healthKitImport, count: newCount, success: false, error: msg)
                }
            }

            let progress = 0.4 + (Double(index) / Double(workouts.count)) * 0.5
            await MainActor.run { syncProgress = progress }
        }

        // 7. Guardar final
        do {
            try modelContext.save()
            let now = Date()
            let finalCount = newCount
            lastCompletedSync = now
            hasDoneInitialSync = true
            await MainActor.run {
                lastSyncDate = now
                lastSyncCount = finalCount
                syncProgress = 1.0
            }
            logSync(type: SyncLog.SyncType.healthKitImport, count: finalCount, success: true)
            print("✅ Sync completado: \(finalCount) nuevos, \(skipCount) ya existían")
            if finalCount > 0 {
                await MainActor.run { needsVaultRefresh = true }
            }
        } catch {
            let msg = "Error al guardar: \(error.localizedDescription)"
            let finalCount = newCount
            await MainActor.run { lastError = msg }
            logSync(type: SyncLog.SyncType.healthKitImport, count: finalCount, success: false, error: msg)
        }
    }

    // MARK: - Helpers

    /// Elimina duplicados basándose en healthKitID, manteniendo el más reciente
    private func cleanDuplicates(context: ModelContext) {
        let descriptor = FetchDescriptor<WorkoutRecord>(
            predicate: #Predicate { $0.healthKitID != nil },
            sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
        )

        guard let records = try? context.fetch(descriptor) else { return }

        var seen = Set<String>()
        var toDelete: [WorkoutRecord] = []

        for record in records {
            guard let hkID = record.healthKitID else { continue }
            if seen.contains(hkID) {
                toDelete.append(record)
            } else {
                seen.insert(hkID)
            }
        }

        if !toDelete.isEmpty {
            print("🧹 Limpiando \(toDelete.count) duplicados")
            for record in toDelete {
                context.delete(record)
            }
            try? context.save()
        }
    }

    private func fetchExistingHealthKitIDs(context: ModelContext) -> Set<String> {
        let descriptor = FetchDescriptor<WorkoutRecord>(
            predicate: #Predicate { $0.healthKitID != nil }
        )

        guard let records = try? context.fetch(descriptor) else { return [] }
        return Set(records.compactMap { $0.healthKitID })
    }

    private func findWorkout(byHealthKitID id: String, context: ModelContext) -> WorkoutRecord? {
        let predicate = #Predicate<WorkoutRecord> { $0.healthKitID == id }
        let descriptor = FetchDescriptor<WorkoutRecord>(predicate: predicate)
        return try? context.fetch(descriptor).first
    }

    private func updateRecord(_ record: WorkoutRecord, from hkWorkout: HKWorkout) {
        record.startDate = hkWorkout.startDate
        record.endDate = hkWorkout.endDate
        record.duration = hkWorkout.duration
        record.calories = hkWorkout.totalEnergyBurned?.doubleValue(for: .kilocalorie())
        record.distance = hkWorkout.totalDistance?.doubleValue(for: .meter())
        record.updatedAt = Date()
    }

    private func logSync(type: String, count: Int, success: Bool, error: String? = nil) {
        // Solo contadores y booleanos: el texto del error puede contener datos del usuario.
        Analytics.track("sync_completed", ["type": type, "count": count, "success": success])
        guard let modelContext else { return }

        let log = SyncLog(
            type: type,
            workoutsCount: count,
            success: success,
            errorDescription: error
        )
        modelContext.insert(log)
        try? modelContext.save()
    }
}
