import Foundation
import HealthKit
import SwiftData
import Observation
#if os(iOS)
import UIKit
#endif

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

    private(set) var isBackfilling = false
    private(set) var backfillProgress: Int = 0
    private var backfillTask: Task<Void, Never>?

    /// Apps de terceros (Strava, Garmin…) escriben en Salud con retraso: un workout puede llegar
    /// con startDate anterior al último sync. Se relee esta ventana; el dedup por healthKitID evita repetidos.
    private static let incrementalLookback: TimeInterval = 30 * 24 * 3600

    /// Fecha de INICIO del último sync completado (cursor; no es el momento de guardado)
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
                    record.updatedAt = Date()  // para que el vault reescriba el mes
                    updated += 1
                    let count = updated
                    await MainActor.run { self.backfillProgress = count }
                }
                if updated % 10 == 0, updated > 0 {
                    try? context.save()
                }
            }
            if updated > 0 {
                try? context.save()
                await self.refreshVault(context: context)
            }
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
            // Sync incremental: desde el último sync menos la ventana de lookback
            fromDate = last.addingTimeInterval(-Self.incrementalLookback)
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
        // Cursor = inicio del fetch: lo que HealthKit reciba durante el sync se releerá en el siguiente.
        let syncStart = Date()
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
            #if os(iOS)
            // Con el móvil bloqueado Salud no es legible y devuelve vacío: no avanzar el cursor.
            if !UIApplication.shared.isProtectedDataAvailable {
                logSync(type: SyncLog.SyncType.healthKitImport, count: 0, success: false, error: "Datos protegidos no disponibles")
                return
            }
            #endif
            lastCompletedSync = syncStart
            hasDoneInitialSync = true
            logSync(type: SyncLog.SyncType.healthKitImport, count: 0, success: true)
            return
        }

        // 5. Obtener healthKitIDs existentes para deduplicación
        var existing = fetchExistingRecords(context: modelContext)
        await MainActor.run { syncProgress = 0.4 }

        // 6. Mapear y filtrar duplicados
        var newCount = 0
        var skipCount = 0
        var updatedCount = 0

        for (index, hkWorkout) in workouts.enumerated() {
            let hkID = hkWorkout.uuid.uuidString

            if let record = existing[hkID] {
                // Ya existe: actualizar solo si Salud lo modificó (p.ej. Strava reescribe el workout)
                if record.differs(from: hkWorkout) {
                    updateRecord(record, from: hkWorkout)
                    updatedCount += 1
                } else {
                    skipCount += 1
                }
                continue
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
            existing[hkID] = record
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
            lastCompletedSync = syncStart
            hasDoneInitialSync = true
            await MainActor.run {
                lastSyncDate = now
                lastSyncCount = finalCount
                syncProgress = 1.0
            }
            logSync(type: SyncLog.SyncType.healthKitImport, count: finalCount, success: true)
            print("✅ Sync completado: \(finalCount) nuevos, \(updatedCount) actualizados, \(skipCount) sin cambios")
            if finalCount > 0 || updatedCount > 0 {
                await refreshVault(context: modelContext)
            }
        } catch {
            let msg = "Error al guardar: \(error.localizedDescription)"
            let finalCount = newCount
            await MainActor.run { lastError = msg }
            logSync(type: SyncLog.SyncType.healthKitImport, count: finalCount, success: false, error: msg)
        }
    }

    // MARK: - Helpers

    /// Actualiza el vault local tras cambios en los datos. Inline (no Task suelta) para que
    /// el sync en background no termine antes de escribir los snapshots.
    private func refreshVault(context: ModelContext) async {
        do {
            let result = try await VaultManager.shared.refreshAll(modelContext: context)
            print("📤 Vault actualizado: \(result.monthsWritten.count) meses escritos")
        } catch {
            print("⚠️ Vault no actualizado: \(error.localizedDescription)")
        }
    }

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

    private func fetchExistingRecords(context: ModelContext) -> [String: WorkoutRecord] {
        let descriptor = FetchDescriptor<WorkoutRecord>(
            predicate: #Predicate { $0.healthKitID != nil }
        )

        guard let records = try? context.fetch(descriptor) else { return [:] }
        return records.reduce(into: [:]) { dict, record in
            if let id = record.healthKitID { dict[id] = dict[id] ?? record }
        }
    }

    private func updateRecord(_ record: WorkoutRecord, from hkWorkout: HKWorkout) {
        let fresh = WorkoutRecord.fromHKWorkout(hkWorkout)
        record.workoutType = fresh.workoutType
        record.startDate = fresh.startDate
        record.endDate = fresh.endDate
        record.duration = fresh.duration
        record.calories = fresh.calories
        record.distance = fresh.distance
        record.distanceUnit = fresh.distanceUnit
        record.source = fresh.source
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
