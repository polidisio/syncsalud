import Foundation
import HealthKit

/// Exporta al vault (`health-daily.json`) la recuperación diaria de los últimos 90 días:
/// FC en reposo, VFC (SDNN) y horas de sueño. La lee SyncSalud Coach para ajustar la preparación.
/// No pasa por SwiftData: así no hay que tocar el esquema de CloudKit.
enum DailyHealthExporter {
    static let fileName = "health-daily.json"

    static func export(using health: HealthKitService, days: Int = 90) async {
        let start = Calendar.current.date(byAdding: .day, value: -days, to: Date()) ?? Date()
        async let resting = health.fetchDailyAverages(.restingHeartRate, unit: .count().unitDivided(by: .minute()), from: start)
        async let hrv = health.fetchDailyAverages(.heartRateVariabilitySDNN, unit: .secondUnit(with: .milli), from: start)
        async let sleep = health.fetchSleepHours(from: start)
        let (r, h, s) = await (resting, hrv, sleep)
        guard let data = buildJSON(resting: r, hrv: h, sleep: s) else { return }
        await VaultManager.shared.writeAuxiliary(fileName: fileName, data: data)
    }

    static func buildJSON(resting: [Date: Double], hrv: [Date: Double], sleep: [Date: Double], exportedAt: Date = Date()) -> Data? {
        let dayFormatter = DateFormatter()
        dayFormatter.calendar = Calendar(identifier: .gregorian)
        dayFormatter.locale = Locale(identifier: "en_US_POSIX")
        dayFormatter.timeZone = .current
        dayFormatter.dateFormat = "yyyy-MM-dd"
        let allDays = Set(resting.keys).union(hrv.keys).union(sleep.keys).sorted()
        guard !allDays.isEmpty else { return nil }
        let days: [[String: Any]] = allDays.map { day in
            var d: [String: Any] = ["date": dayFormatter.string(from: day)]
            if let v = resting[day] { d["restingHeartRate"] = (v * 10).rounded() / 10 }
            if let v = hrv[day] { d["hrvSDNN"] = (v * 10).rounded() / 10 }
            if let v = sleep[day] { d["sleepHours"] = (v * 100).rounded() / 100 }
            return d
        }
        let root: [String: Any] = [
            "version": "1.0",
            "source": "Synctrackers",
            "exportedAt": ISO8601DateFormatter().string(from: exportedAt),
            "days": days
        ]
        return try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
    }
}
