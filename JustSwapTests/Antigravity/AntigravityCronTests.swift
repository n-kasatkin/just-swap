import Foundation
import Testing
@testable import JustSwapCore

struct AntigravityCronTests {
    @Test func nextLocalMinuteOnSundayOrTheThirtyFirst() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 7200))
        let cron = try #require(AntigravityCron("5-40/10 8,20 31 1 7"))
        let sunday = try Date("2026-01-04T06:15:00Z", strategy: .iso8601)
        let expected = try Date("2026-01-04T06:25:00Z", strategy: .iso8601)
        #expect(cron.next(after: sunday, calendar: calendar) == expected)
    }

    @Test func rejectsZeroMinuteStep() {
        #expect(AntigravityCron("*/0 * * * *") == nil)
    }
}
