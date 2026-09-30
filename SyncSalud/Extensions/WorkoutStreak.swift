import Foundation

/// Racha de días con entrenamiento. Única implementación: la usan el Dashboard y `/v1/summary`.
struct WorkoutStreak: Equatable {
    var current = 0
    var longest = 0
    var isActiveToday = false

    init(current: Int = 0, longest: Int = 0, isActiveToday: Bool = false) {
        self.current = current
        self.longest = longest
        self.isActiveToday = isActiveToday
    }

    init(startDates: [Date], calendar: Calendar = .current, now: Date = Date()) {
        let days = Set(startDates.map { calendar.startOfDay(for: $0) }).sorted(by: >)
        guard !days.isEmpty else { return }

        let today = calendar.startOfDay(for: now)
        isActiveToday = days.contains(today)

        // Racha actual: días consecutivos hacia atrás desde hoy (o desde ayer si hoy aún no hay).
        if var expected = isActiveToday ? today : calendar.date(byAdding: .day, value: -1, to: today) {
            for day in days {
                if day == expected {
                    current += 1
                    guard let prev = calendar.date(byAdding: .day, value: -1, to: expected) else { break }
                    expected = prev
                } else if day < expected {
                    break
                }
            }
        }

        // Racha más larga en todo el historial.
        var run = 1
        longest = 1
        for i in 1..<days.count {
            let gap = calendar.dateComponents([.day], from: days[i], to: days[i - 1]).day ?? 0
            run = gap == 1 ? run + 1 : 1
            longest = max(longest, run)
        }
    }
}
