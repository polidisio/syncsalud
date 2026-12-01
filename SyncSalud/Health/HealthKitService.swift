import Foundation
import HealthKit
import Observation

/// Garantiza que una CheckedContinuation se resume exactamente una vez,
/// aunque compitan un timeout y un completion handler de HealthKit.
private final class OnceResumer<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private let continuation: CheckedContinuation<T, Never>
    private let fallback: T

    init(_ continuation: CheckedContinuation<T, Never>, default fallback: T) {
        self.continuation = continuation
        self.fallback = fallback
    }

    func finish(_ value: T?) {
        lock.lock()
        defer { lock.unlock() }
        guard !done else { return }
        done = true
        continuation.resume(returning: value ?? fallback)
    }
}

/// States de autorización expuestos a la UI
enum HealthKitAuthorizationState: Equatable {
    case notRequested
    case authorized
    case denied
    case notAvailable
    case error(String)
}

/// Errores al leer workouts de HealthKit. Distinguir fallo de "sin datos nuevos"
/// evita que un sync marque lastCompletedSync como exitoso cuando en realidad falló.
enum HealthKitFetchError: LocalizedError {
    case notAuthorized
    case timeout
    case queryFailed(String)

    var errorDescription: String? {
        switch self {
        case .notAuthorized: return "HealthKit no disponible o no autorizado"
        case .timeout: return "HealthKit tardó demasiado en responder"
        case .queryFailed(let msg): return msg
        }
    }
}

/// Como OnceResumer pero para continuations que pueden fallar (Result en vez de fallback silencioso).
private final class OnceThrowingResumer<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private let continuation: CheckedContinuation<T, Error>

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func finish(_ result: Result<T, Error>) {
        lock.lock()
        defer { lock.unlock() }
        guard !done else { return }
        done = true
        continuation.resume(with: result)
    }
}

@Observable
final class HealthKitService {
    // MARK: - Properties

    private let healthStore = HKHealthStore.isHealthDataAvailable() ? HKHealthStore() : nil

    private(set) var authorizationState: HealthKitAuthorizationState = .notRequested
    private(set) var isLoading = false
    private(set) var lastError: String?

    /// Los tipos de cantidad que Synctrackers consulta de verdad.
    /// heartRate para el pulso de cada workout; FC en reposo y VFC para la recuperación diaria
    /// (calorías/distancia salen del objeto HKWorkout directo).
    private var quantityTypesToRead: Set<HKQuantityType> {
        [
            HKQuantityType(.heartRate),
            HKQuantityType(.restingHeartRate),
            HKQuantityType(.heartRateVariabilitySDNN)
        ]
    }

    var isAuthorized: Bool {
        authorizationState == .authorized
    }

    var isAvailable: Bool {
        HKHealthStore.isHealthDataAvailable()
    }

    /// Versión estática para usar desde background tasks (AppDelegate)
    static var isAvailableStatic: Bool {
        HKHealthStore.isHealthDataAvailable()
    }

    // MARK: - Autorización

    /// Solicita autorización a HealthKit
    @MainActor
    func requestAuthorization() async {
        guard !isLoading else { return }  // evita peticiones concurrentes por taps múltiples
        isLoading = true
        defer { isLoading = false }

        print("🏥 Solicitando autorización HealthKit...")
        print("   - isAvailable: \(isAvailable)")
        print("   - healthStore: \(healthStore != nil)")

        guard isAvailable else {
            print("❌ HealthKit no disponible en este dispositivo")
            authorizationState = .notAvailable
            return
        }

        guard let healthStore else {
            print("❌ No se pudo crear HKHealthStore")
            authorizationState = .notAvailable
            return
        }

        // Construir tipos a leer: workouts + quantity types
        var readTypes: Set<HKObjectType> = [HKObjectType.workoutType(), HKCategoryType(.sleepAnalysis)]
        readTypes.formUnion(quantityTypesToRead)

        do {
            let t0 = Date()
            try await healthStore.requestAuthorization(
                toShare: [],  // Solo lectura, no escribimos datos
                read: readTypes
            )
            print("⏱️ requestAuthorization tardó \(String(format: "%.2f", Date().timeIntervalSince(t0)))s")

            // HealthKit NO informa si la autorización fue otorgada o denegada
            // (es privado por diseño). Asumimos que si no hubo error, está disponible.
            // La verificación real ocurre cuando intentamos leer datos.
            authorizationState = .authorized
            lastError = nil
            print("✅ Autorización HealthKit solicitada correctamente")
            Analytics.track("healthkit_auth", ["success": true])
        } catch {
            Analytics.track("healthkit_auth", ["success": false])
            print("❌ Error en requestAuthorization: \(error.localizedDescription)")
            authorizationState = .error(error.localizedDescription)
            lastError = error.localizedDescription
        }
    }

    // NOTA: authorizationStatus(for:) comprueba permisos de ESCRITURA, no de lectura.
    // Esta app solo solicita lectura (toShare: []), por lo que siempre devolvería .sharingDenied.
    // No hay API pública en HealthKit para verificar permisos de lectura — se detecta
    // intentando un fetch real y observando si devuelve resultados.

    // MARK: - Lectura de Workouts

    /// Lee todos los workouts desde HealthKit en un rango de fechas
    /// - Throws: `HealthKitFetchError` si falla la autorización, la query o hay timeout —
    ///   nunca devuelve `[]` para un fallo, así el caller no lo confunde con "sin datos nuevos".
    func fetchWorkouts(from startDate: Date? = nil, to endDate: Date = Date()) async throws -> [HKWorkout] {
        guard isAvailable, isAuthorized, let healthStore else {
            await MainActor.run { lastError = "HealthKit no disponible o no autorizado" }
            throw HealthKitFetchError.notAuthorized
        }

        await MainActor.run { isLoading = true }
        defer { Task { @MainActor in isLoading = false } }

        let predicate: NSPredicate
        if let start = startDate {
            predicate = HKQuery.predicateForSamples(withStart: start, end: endDate, options: .strictStartDate)
        } else {
            // Si no hay fecha de inicio, traemos todo
            predicate = HKQuery.predicateForSamples(withStart: nil, end: endDate, options: [])
        }

        let sortDescriptor = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: false)

        return try await withCheckedThrowingContinuation { continuation in
            let store = healthStore
            let resumer = OnceThrowingResumer<[HKWorkout]>(continuation)
            // 30s timeout — fetch de workouts es el más largo
            Task { try? await Task.sleep(for: .seconds(30)); resumer.finish(.failure(HealthKitFetchError.timeout)) }

            let query = HKSampleQuery(
                sampleType: .workoutType(),
                predicate: predicate,
                limit: HKObjectQueryNoLimit,
                sortDescriptors: [sortDescriptor]
            ) { _, samples, error in
                if let error {
                    resumer.finish(.failure(HealthKitFetchError.queryFailed(error.localizedDescription)))
                } else {
                    resumer.finish(.success(samples as? [HKWorkout] ?? []))
                }
            }

            store.execute(query)
        }
    }

    /// Obtener frecuencia cardíaca promedio para un workout específico
    func fetchAverageHeartRate(for workout: HKWorkout) async -> Double? {
        guard isAvailable, isAuthorized, let healthStore else { return nil }

        let heartRateType = HKQuantityType(.heartRate)
        let predicate = HKQuery.predicateForSamples(
            withStart: workout.startDate, end: workout.endDate, options: .strictStartDate
        )

        return await withCheckedContinuation { continuation in
            let resumer = OnceResumer(continuation, default: nil as Double?)
            // 5s timeout por query individual
            Task { try? await Task.sleep(for: .seconds(5)); resumer.finish(nil) }

            let query = HKStatisticsQuery(
                quantityType: heartRateType,
                quantitySamplePredicate: predicate,
                options: .discreteAverage
            ) { _, statistics, _ in
                let avg = statistics?.averageQuantity()?
                    .doubleValue(for: HKUnit.count().unitDivided(by: .minute()))
                resumer.finish(avg)
            }
            healthStore.execute(query)
        }
    }

    /// Obtener frecuencia cardíaca promedio para un rango de fechas (backfill, sin HKWorkout en memoria)
    func fetchAverageHeartRate(from startDate: Date, to endDate: Date) async -> Double? {
        guard isAvailable, isAuthorized, let healthStore else { return nil }

        let heartRateType = HKQuantityType(.heartRate)
        let predicate = HKQuery.predicateForSamples(
            withStart: startDate, end: endDate, options: .strictStartDate
        )

        return await withCheckedContinuation { continuation in
            let resumer = OnceResumer(continuation, default: nil as Double?)
            Task { try? await Task.sleep(for: .seconds(5)); resumer.finish(nil) }

            let query = HKStatisticsQuery(
                quantityType: heartRateType,
                quantitySamplePredicate: predicate,
                options: .discreteAverage
            ) { _, statistics, _ in
                let avg = statistics?.averageQuantity()?
                    .doubleValue(for: HKUnit.count().unitDivided(by: .minute()))
                resumer.finish(avg)
            }
            healthStore.execute(query)
        }
    }

    // MARK: - Recuperación diaria (FC en reposo, VFC, sueño)

    /// Media diaria de una cantidad (lpm o ms) desde `start`, por día natural.
    func fetchDailyAverages(_ id: HKQuantityTypeIdentifier, unit: HKUnit, from start: Date) async -> [Date: Double] {
        guard isAvailable, isAuthorized, let healthStore else { return [:] }
        let cal = Calendar.current
        let anchor = cal.startOfDay(for: start)
        return await withCheckedContinuation { continuation in
            let resumer = OnceResumer(continuation, default: [Date: Double]())
            Task { try? await Task.sleep(for: .seconds(15)); resumer.finish(nil) }
            let query = HKStatisticsCollectionQuery(
                quantityType: HKQuantityType(id),
                quantitySamplePredicate: HKQuery.predicateForSamples(withStart: anchor, end: Date()),
                options: .discreteAverage,
                anchorDate: anchor,
                intervalComponents: DateComponents(day: 1)
            )
            query.initialResultsHandler = { _, collection, _ in
                var out: [Date: Double] = [:]
                collection?.enumerateStatistics(from: anchor, to: Date()) { stats, _ in
                    if let v = stats.averageQuantity()?.doubleValue(for: unit) { out[stats.startDate] = v }
                }
                resumer.finish(out)
            }
            healthStore.execute(query)
        }
    }

    /// Horas dormidas por noche, asignadas al día en que te despiertas.
    /// Une los intervalos de todas las fuentes (Watch, iPhone, apps) para no contar dos veces la misma noche.
    func fetchSleepHours(from start: Date) async -> [Date: Double] {
        guard isAvailable, isAuthorized, let healthStore else { return [:] }
        let asleep: Set<Int> = [
            HKCategoryValueSleepAnalysis.asleepUnspecified.rawValue,
            HKCategoryValueSleepAnalysis.asleepCore.rawValue,
            HKCategoryValueSleepAnalysis.asleepDeep.rawValue,
            HKCategoryValueSleepAnalysis.asleepREM.rawValue
        ]
        let samples: [HKCategorySample] = await withCheckedContinuation { continuation in
            let resumer = OnceResumer(continuation, default: [HKCategorySample]())
            Task { try? await Task.sleep(for: .seconds(15)); resumer.finish(nil) }
            let query = HKSampleQuery(
                sampleType: HKCategoryType(.sleepAnalysis),
                predicate: HKQuery.predicateForSamples(withStart: start, end: Date()),
                limit: HKObjectQueryNoLimit,
                sortDescriptors: [NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)]
            ) { _, results, _ in
                resumer.finish((results as? [HKCategorySample]) ?? [])
            }
            healthStore.execute(query)
        }
        return Self.sleepHoursByWakeDay(samples.filter { asleep.contains($0.value) }.map { ($0.startDate, $0.endDate) })
    }

    /// Une intervalos solapados y suma la duración por día de despertar (fecha de fin de cada tramo unido).
    static func sleepHoursByWakeDay(_ intervals: [(Date, Date)]) -> [Date: Double] {
        let sorted = intervals.sorted { $0.0 < $1.0 }
        var merged: [(Date, Date)] = []
        for (s, e) in sorted {
            if let last = merged.last, s <= last.1 {
                merged[merged.count - 1].1 = max(last.1, e)
            } else {
                merged.append((s, e))
            }
        }
        var out: [Date: Double] = [:]
        for (s, e) in merged {
            out[Calendar.current.startOfDay(for: e), default: 0] += e.timeIntervalSince(s) / 3600
        }
        return out
    }
}
