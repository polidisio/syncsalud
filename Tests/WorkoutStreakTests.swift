import XCTest

final class WorkoutStreakTests: XCTestCase {
    private var cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()
    private let now = ISO8601DateFormatter().date(from: "2026-06-10T12:00:00Z")!

    private func day(_ offset: Int) -> Date {
        cal.date(byAdding: .day, value: offset, to: now)!
    }

    func testEmpty() {
        XCTAssertEqual(WorkoutStreak(startDates: [], calendar: cal, now: now), WorkoutStreak())
    }

    func testActiveToday() {
        let s = WorkoutStreak(startDates: [day(0), day(-1), day(-2), day(-5)], calendar: cal, now: now)
        XCTAssertEqual(s, WorkoutStreak(current: 3, longest: 3, isActiveToday: true))
    }

    func testStreakAliveFromYesterday() {
        let s = WorkoutStreak(startDates: [day(-1), day(-2)], calendar: cal, now: now)
        XCTAssertEqual(s, WorkoutStreak(current: 2, longest: 2, isActiveToday: false))
    }

    func testBrokenStreakAndLongestBeyondOneYear() {
        let old = (0..<10).map { day(-500 - $0) }
        let s = WorkoutStreak(startDates: [day(-3)] + old, calendar: cal, now: now)
        XCTAssertEqual(s, WorkoutStreak(current: 0, longest: 10, isActiveToday: false))
    }

    func testSeveralWorkoutsSameDayCountOnce() {
        let s = WorkoutStreak(startDates: [day(0), day(0), day(-1)], calendar: cal, now: now)
        XCTAssertEqual(s.current, 2)
    }
}
