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
    /// Evita dos syncs simultáneos: se comprueba y marca de forma síncrona, antes de cualquier await
    /// (`isSyncing` es solo para la UI y se actualiza después en el main actor).
    private let syncGate = NSLock()
    private var syncInFlight = false

    private func beginSync() -> Bool {
        syncGate.withLock {
            if syncInFlight { return false }
            syncInFlight = true
            return true
        }
    }

    private func endSync() {
        syncGate.withLock { syncInFlight = false }
    }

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

            // Cursor por startDate: sin él, los workouts que de verdad no tienen HR se re-elegían
            // en cada ronda y bloqueaban a los más antiguos.
            let cursor = UserDefaults.standard.object(forKey: "hrBackfillCursor") as? Date ?? .distantFuture
            let batchSize = 200
            var descriptor = FetchDescriptor<WorkoutRecord>(
                predicate: #Predicate { $0.avgHeartRate == nil && $0.startDate < cursor },
                sortBy: [SortDescriptor(\.startDate, order: .reverse)]
            )
            descriptor.fetchLimit = batchSize
            let records = (try? context.fetch(descriptor)) ?? []
            if let last = records.last, records.count == batchSize {
                UserDefaults.standard.set(last.startDate, forKey: "hrBackfillCursor")
            } else {
                UserDefaults.standard.removeObject(forKey: "hrBackfillCursor")  // fin: la próxima ronda empieza de nuevo
            }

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
                    if updated % 10 == 0 { try? context.save() }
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
        // La recuperación diaria va antes del throttle de workouts: abrir la app justo después
        // de otro sync no debe dejar el vault sin VFC/FC reposo/sueño de hoy
        await exportDailyHealthIfNeeded(force: force)

        if !force, let lastSync = lastCompletedSync, Date().timeIntervalSince(lastSync) < 300 {
            print("⏸️ Sync reciente (\(Int(Date().timeIntervalSince(lastSync)))s), saltando")
            return
        }

        guard beginSync() else {
            print("⚠️ Sync ya en progreso, ignorando...")
            return
        }
        defer { endSync() }

        // Context dedicado del container compartido. NO usar el modelContext de la UI
        // (MainActor-bound, no thread-safe): esta función corre fuera del main thread.
        let modelContext = ModelContext(AppModelContainer.shared)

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
            logSync(context: modelContext, type: SyncLog.SyncType.healthKitImport, count: 0, success: false, error: "HealthKit no autorizado")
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
            logSync(context: modelContext, type: SyncLog.SyncType.healthKitImport, count: 0, success: false, error: msg)
            return
        }
        await MainActor.run { syncProgress = 0.3 }

        print("📊 HealthKit devolvió \(workouts.count) workouts desde \(fromDate?.description ?? "inicio")")

        guard !workouts.isEmpty else {
            #if os(iOS)
            // Con el móvil bloqueado Salud no es legible y devuelve vacío: no avanzar el cursor.
            if !(await MainActor.run { UIApplication.shared.isProtectedDataAvailable }) {
                logSync(context: modelContext, type: SyncLog.SyncType.healthKitImport, count: 0, success: false, error: "Datos protegidos no disponibles")
                return
            }
            #endif
            lastCompletedSync = syncStart
            hasDoneInitialSync = true
            logSync(context: modelContext, type: SyncLog.SyncType.healthKitImport, count: 0, success: true)
            return
        }

        // 5. Obtener healthKitIDs existentes para deduplicación
        var existing = fetchExistingRecords(context: modelContext)
        await MainActor.run { syncProgress = 0.4 }

        // 6. Mapear y filtrar duplicados
        var newCount = 0
        var skipCount = 0
        var updatedCount = 0

        // Los entrenos de los últimos 60 días siempre llevan pulso (el Coach lo usa para FC media, zonas y TRIMP)
        let hrRecentCutoff = Calendar.current.date(byAdding: .day, value: -60, to: Date()) ?? .distantPast
        var cancelled = false
        for (index, hkWorkout) in workouts.enumerated() {
            // BG task expirada: parar, guardar lo hecho y NO avanzar el cursor
            if Task.isCancelled { cancelled = true; break }
            let hkID = hkWorkout.uuid.uuidString

            if let record = existing[hkID] {
                // Ya existe: actualizar solo si Salud lo modificó (p.ej. Strava reescribe el workout)
                var changed = false
                if record.differs(from: hkWorkout) {
                    updateRecord(record, from: hkWorkout)
                    changed = true
                }
                // Pulso pendiente en entrenos recientes (entraron en un sync grande sin HR)
                if record.avgHeartRate == nil, hkWorkout.startDate > hrRecentCutoff,
                   let avgHR = await healthService.fetchAverageHeartRate(for: hkWorkout) {
                    record.avgHeartRate = avgHR
                    record.updatedAt = Date()
                    changed = true
                }
                if changed { updatedCount += 1 } else { skipCount += 1 }
                continue
            }

            // Crear nuevo registro
            let record = WorkoutRecord.fromHKWorkout(hkWorkout)

            // HR solo en syncs incrementales pequeños — syncs iniciales grandes (≥20 workouts)
            // se saltean para no bloquear UI; los syncs siguientes añaden pocos y sí buscan HR
            if workouts.count < 20 || hkWorkout.startDate > hrRecentCutoff {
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
                    logSync(context: modelContext, type: SyncLog.SyncType.healthKitImport, count: newCount, success: false, error: msg)
                }
            }

            let progress = 0.4 + (Double(index) / Double(workouts.count)) * 0.5
            await MainActor.run { syncProgress = progress }
        }

        // 7. Guardar final
        if cancelled {
            try? modelContext.save()
            let msg = "Sync cancelado antes de terminar"
            await MainActor.run { lastError = msg }
            logSync(context: modelContext, type: SyncLog.SyncType.healthKitImport, count: newCount, success: false, error: msg)
            return
        }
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
            logSync(context: modelContext, type: SyncLog.SyncType.healthKitImport, count: finalCount, success: true)
            print("✅ Sync completado: \(finalCount) nuevos, \(updatedCount) actualizados, \(skipCount) sin cambios")
            if finalCount > 0 {
                // Otro dispositivo pudo insertar el mismo workout vía CloudKit mientras tanto
                cleanDuplicates(context: modelContext)
            }
            if finalCount > 0 || updatedCount > 0 {
                await refreshVault(context: modelContext)
            }
        } catch {
            let msg = "Error al guardar: \(error.localizedDescription)"
            let finalCount = newCount
            await MainActor.run { lastError = msg }
            logSync(context: modelContext, type: SyncLog.SyncType.healthKitImport, count: finalCount, success: false, error: msg)
        }
    }

    // MARK: - Recuperación diaria

    private static let dailyHealthExportKey = "lastDailyHealthExport"

    /// Exporta health-daily.json como mucho una vez por hora (o siempre con `force`).
    func exportDailyHealthIfNeeded(force: Bool = false) async {
        let last = UserDefaults.standard.object(forKey: Self.dailyHealthExportKey) as? Date
        if !force, let last, Date().timeIntervalSince(last) < 3600 { return }
        await healthService.requestAuthorization()
        guard healthService.isAuthorized else { return }
        await DailyHealthExporter.export(using: healthService)
        UserDefaults.standard.set(Date(), forKey: Self.dailyHealthExportKey)
    }

    /// Una vez por instalación de 1.3: sync completo para que los workouts antiguos guarden
    /// healthKitID y sourceBundleID (solo se actualizan los que se releen de Salud).
    func backfillSourceIdentifiersIfNeeded() async {
        let key = "backfill.full.v2-hr"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        await syncFromHealthKit(force: true)
        if lastError == nil { UserDefaults.standard.set(true, forKey: key) }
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
        record.sourceBundleID = fresh.sourceBundleID
        record.updatedAt = Date()
    }

    private func logSync(context: ModelContext, type: String, count: Int, success: Bool, error: String? = nil) {
        // Solo contadores y booleanos: el texto del error puede contener datos del usuario.
        Analytics.track("sync_completed", ["type": type, "count": count, "success": success])
        let log = SyncLog(
            type: type,
            workoutsCount: count,
            success: success,
            errorDescription: error
        )
        context.insert(log)
        try? context.save()
    }
}
