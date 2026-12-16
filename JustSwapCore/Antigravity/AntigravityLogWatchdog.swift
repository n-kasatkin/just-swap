import Foundation

/// A real-time hard quota exhaustion signal detected in an Antigravity (`agy`) CLI log file.
public struct AntigravityQuotaExhaustionSignal: Sendable, Equatable {
    public let logFile: String
    public let reason: String
    public let detectedAt: Date

    public init(logFile: String, reason: String, detectedAt: Date) {
        self.logFile = logFile
        self.reason = reason
        self.detectedAt = detectedAt
    }
}

/// Scans recent Antigravity (`agy`) CLI log tails (`~/.gemini/antigravity-cli/log/cli-*.log`)
/// to detect HTTP 429 / `RESOURCE_EXHAUSTED` quota errors before `agy`'s long silent backoff.
public struct AntigravityLogWatchdog: Sendable {
    public let homeDirectory: URL
    public let tailBytes: Int

    public init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        tailBytes: Int = 16_384
    ) {
        self.homeDirectory = homeDirectory
        self.tailBytes = max(1, tailBytes)
    }

    /// Inspects `cli-*.log` files modified at or after `since` (newest first) and returns
    /// the most recent hard quota exhaustion signal written at or after `since`.
    public func detectRecentExhaustion(
        since: Date,
        now: Date = Date()
    ) -> AntigravityQuotaExhaustionSignal? {
        let logDir = homeDirectory.appendingPathComponent(".gemini/antigravity-cli/log", isDirectory: true)
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: logDir,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        let candidates: [(url: URL, mtime: Date)] = urls.compactMap { url in
            let name = url.lastPathComponent
            guard name.hasPrefix("cli-"), name.hasSuffix(".log") else { return nil }
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                  values.isRegularFile == true,
                  let mtime = values.contentModificationDate,
                  mtime >= since else {
                return nil
            }
            return (url, mtime)
        }
        .sorted { lhs, rhs in
            if lhs.mtime != rhs.mtime {
                return lhs.mtime > rhs.mtime
            }
            return lhs.url.lastPathComponent > rhs.url.lastPathComponent
        }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current

        for candidate in candidates {
            guard let tailText = readTail(of: candidate.url, maxBytes: tailBytes) else {
                continue
            }

            var currentLineTimestamp: Date?
            var latestSignal: AntigravityQuotaExhaustionSignal?

            for rawLine in tailText.split(whereSeparator: \.isNewline) {
                let line = String(rawLine)
                if let parsedTimestamp = Self.parseGlogTimestamp(from: line, referenceDate: now, calendar: calendar) {
                    currentLineTimestamp = parsedTimestamp
                }

                guard let reason = Self.matchExhaustionLine(line) else {
                    continue
                }

                guard let lineTime = currentLineTimestamp, lineTime >= since else {
                    continue
                }
                latestSignal = AntigravityQuotaExhaustionSignal(
                    logFile: candidate.url.path,
                    reason: reason,
                    detectedAt: lineTime
                )
            }

            if let latestSignal {
                return latestSignal
            }
        }

        return nil
    }

    /// Matches hard quota exhaustion signatures on a single line (case-insensitive).
    /// Returns a concise human-readable reason on match, or `nil` for normal / transient log lines.
    public static func matchExhaustionLine(_ text: String) -> String? {
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let lower = rawLine.lowercased()

            if lower.contains("resource_exhausted") {
                if lower.contains("individual quota reached") {
                    return "RESOURCE_EXHAUSTED: individual quota reached"
                }
                if lower.contains("quota exceeded") {
                    return "RESOURCE_EXHAUSTED: quota exceeded"
                }
                if lower.contains("quota_exhausted") {
                    return "RESOURCE_EXHAUSTED: QUOTA_EXHAUSTED"
                }
                if containsCode429(in: lower) {
                    return "RESOURCE_EXHAUSTED: code 429"
                }
            }

            if lower.contains("credits balance is too low") {
                return "Credits balance is too low"
            }

            if lower.contains("daily or billing cap") {
                return "Daily or billing cap reached"
            }
        }
        return nil
    }

    // MARK: - Helpers

    private static func containsCode429(in lowercasedLine: String) -> Bool {
        for prefix in ["code 429", "code: 429", "code=429"] {
            var searchStart = lowercasedLine.startIndex
            while let range = lowercasedLine.range(of: prefix, range: searchStart..<lowercasedLine.endIndex) {
                if range.upperBound == lowercasedLine.endIndex {
                    return true
                }
                let nextChar = lowercasedLine[range.upperBound]
                if !nextChar.isASCII || !nextChar.isNumber {
                    return true
                }
                searchStart = range.upperBound
            }
        }
        return false
    }

    private func readTail(of url: URL, maxBytes: Int) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? handle.close() }

        guard let fileSize = try? handle.seekToEnd() else {
            return nil
        }
        if fileSize == 0 {
            return nil
        }

        let limit = UInt64(maxBytes)
        let startedMidFile = fileSize > limit
        let startOffset: UInt64 = startedMidFile ? (fileSize - limit - 1) : 0

        do {
            try handle.seek(toOffset: startOffset)
            guard let rawData = try handle.readToEnd(), !rawData.isEmpty else {
                return nil
            }
            var data = rawData
            if startedMidFile {
                if data.first == 0x0A {
                    data.removeFirst()
                } else if let firstNewline = data.firstIndex(of: 0x0A),
                          data.index(after: firstNewline) < data.endIndex {
                    data = data[data.index(after: firstNewline)...]
                }
            }
            return String(decoding: data, as: UTF8.self)
        } catch {
            return nil
        }
    }

    /// Parses a leading glog timestamp (`I1216 13:42:08.501393`, `E1216 ...`, `W1216 ...`, `F1216 ...`)
    /// using the reference date to resolve year rollover cleanly.
    static func parseGlogTimestamp(
        from line: String,
        referenceDate: Date,
        calendar: Calendar
    ) -> Date? {
        let bytes = Array(line.utf8)
        // Minimum length: "I1216 13:42:08" -> 14 bytes
        guard bytes.count >= 14 else { return nil }

        switch bytes[0] {
        case UInt8(ascii: "I"), UInt8(ascii: "W"), UInt8(ascii: "E"), UInt8(ascii: "F"):
            break
        default:
            return nil
        }

        guard bytes[5] == UInt8(ascii: " "),
              bytes[8] == UInt8(ascii: ":"),
              bytes[11] == UInt8(ascii: ":") else {
            return nil
        }

        guard let month = parseTwoDigits(bytes[1], bytes[2]), (1...12).contains(month),
              let day = parseTwoDigits(bytes[3], bytes[4]), (1...31).contains(day),
              let hour = parseTwoDigits(bytes[6], bytes[7]), (0...23).contains(hour),
              let minute = parseTwoDigits(bytes[9], bytes[10]), (0...59).contains(minute),
              let second = parseTwoDigits(bytes[12], bytes[13]), (0...59).contains(second) else {
            return nil
        }

        var nanosecond = 0
        var cursor = 14
        if cursor < bytes.count, bytes[cursor] == UInt8(ascii: ".") {
            cursor += 1
            var digits = 0
            var multiplier = 100_000_000
            while cursor < bytes.count,
                  bytes[cursor] >= UInt8(ascii: "0"),
                  bytes[cursor] <= UInt8(ascii: "9") {
                if multiplier > 0 {
                    nanosecond += Int(bytes[cursor] - UInt8(ascii: "0")) * multiplier
                    multiplier /= 10
                }
                digits += 1
                cursor += 1
            }
            guard digits > 0 else { return nil }
        }

        if cursor < bytes.count,
           bytes[cursor] != UInt8(ascii: " "),
           bytes[cursor] != UInt8(ascii: "\t") {
            return nil
        }

        let refYear = calendar.component(.year, from: referenceDate)

        func buildDate(year: Int) -> Date? {
            var comps = DateComponents()
            comps.calendar = calendar
            comps.timeZone = calendar.timeZone
            comps.year = year
            comps.month = month
            comps.day = day
            comps.hour = hour
            comps.minute = minute
            comps.second = second
            comps.nanosecond = nanosecond
            guard let date = calendar.date(from: comps) else { return nil }
            let check = calendar.dateComponents([.year, .month, .day], from: date)
            guard check.year == year, check.month == month, check.day == day else { return nil }
            return date
        }

        guard var resolved = buildDate(year: refYear) else { return nil }
        if resolved.timeIntervalSince(referenceDate) > 86_400,
           let previousYear = buildDate(year: refYear - 1) {
            resolved = previousYear
        } else if referenceDate.timeIntervalSince(resolved) > 300 * 86_400,
                  let nextYear = buildDate(year: refYear + 1) {
            resolved = nextYear
        }
        return resolved
    }

    private static func parseTwoDigits(_ hi: UInt8, _ lo: UInt8) -> Int? {
        let zero = UInt8(ascii: "0")
        let nine = UInt8(ascii: "9")
        guard hi >= zero, hi <= nine, lo >= zero, lo <= nine else { return nil }
        return Int(hi - zero) * 10 + Int(lo - zero)
    }
}
