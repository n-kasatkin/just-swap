import Foundation

struct AntigravityCron: Sendable {
    private let minutes, hours, days, months, weekdays: Set<Int>
    private let eitherDayMatches: Bool

    init?(_ expression: String) {
        let fields = expression.split(whereSeparator: \.isWhitespace)
        guard fields.count == 5,
              let minutes = Self.values(fields[0], in: 0...59),
              let hours = Self.values(fields[1], in: 0...23),
              let days = Self.values(fields[2], in: 1...31),
              let months = Self.values(fields[3], in: 1...12),
              let weekdays = Self.values(fields[4], in: 0...7) else { return nil }
        self.minutes = minutes
        self.hours = hours
        self.days = days
        self.months = months
        self.weekdays = Set(weekdays.map { $0 % 7 + 1 })
        eitherDayMatches = !fields[2].hasPrefix("*") && !fields[4].hasPrefix("*")
    }

    func next(after date: Date, calendar: Calendar = .current) -> Date? {
        guard var cursor = calendar.dateInterval(of: .minute, for: date)?.end else { return nil }
        // Leap days can be eight years apart across a non-leap century.
        for _ in 0..<(8 * 366) {
            guard let day = calendar.dateInterval(of: .day, for: cursor) else { return nil }
            let dayMatches = days.contains(calendar.component(.day, from: cursor))
            let weekdayMatches = weekdays.contains(calendar.component(.weekday, from: cursor))
            if months.contains(calendar.component(.month, from: cursor)),
               eitherDayMatches ? (dayMatches || weekdayMatches) : (dayMatches && weekdayMatches) {
                // Walk actual minutes so skipped or repeated local hours follow the clock.
                for time in stride(from: cursor, to: day.end, by: 60) {
                    if hours.contains(calendar.component(.hour, from: time)),
                       minutes.contains(calendar.component(.minute, from: time)) {
                        return time
                    }
                }
            }
            cursor = day.end
        }
        return nil
    }

    private static func values(_ field: Substring, in bounds: ClosedRange<Int>) -> Set<Int>? {
        func number(_ text: Substring) -> Int? {
            guard text.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int(text)
        }

        var result = Set<Int>()
        for item in field.split(separator: ",", omittingEmptySubsequences: false) {
            let parts = item.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count <= 2 else { return nil }
            let range: ClosedRange<Int>
            if parts[0] == "*" {
                range = bounds
            } else {
                let ends = parts[0].split(separator: "-", omittingEmptySubsequences: false)
                guard ends.count <= 2, ends.count == 2 || parts.count == 1,
                      let start = number(ends[0]), let end = number(ends[ends.count - 1]),
                      bounds.contains(start), bounds.contains(end), start <= end else { return nil }
                range = start...end
            }
            guard let step = parts.count == 2 ? number(parts[1]) : 1, step > 0 else { return nil }
            result.formUnion(stride(from: range.lowerBound, through: range.upperBound, by: min(step, range.count)))
        }
        return result
    }
}
