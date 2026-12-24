import Foundation
import Synchronization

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
/// Each look reads only what was written since the last one. It asks for the times of the logs a
/// running `agy` may still write: file-system events report a write only once `agy` closes its log.
public final class AntigravityLogWatchdog: Sendable {
    public let homeDirectory: URL
    public let tailBytes: Int

    private struct LogFile {
        var stamp: FileStamp
        /// Where the last entry starts: lines written later may belong to it.
        var lastEntry: UInt64
        var signal: AntigravityQuotaExhaustionSignal?
    }

    private struct Seen {
        var folder: FileStamp?
        /// The logs a look asks for: all of a new listing, then those last written after `agyStart`.
        var paths: [String] = []
        /// When the first `agy` running at the listing started; the runs before it have ended.
        var agyStart = Date.distantPast
        var files: [String: LogFile] = [:]
    }

    private let seen = Mutex(Seen())
    private let earliestStart: @Sendable () -> Date?

    /// `earliestStart`: when the first of the running `agy` processes started, nil when unknown.
    public init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        tailBytes: Int = 131_072,
        earliestStart: @escaping @Sendable () -> Date? = { nil }
    ) {
        self.homeDirectory = homeDirectory
        self.tailBytes = max(1, tailBytes)
        self.earliestStart = earliestStart
    }

    /// Inspects `cli-*.log` files modified at or after `since` and returns the last hard quota
    /// exhaustion signal written at or after `since`, from the newest file that holds one.
    public func detectRecentExhaustion(
        since: Date,
        now: Date = Date()
    ) -> AntigravityQuotaExhaustionSignal? {
        let folder = homeDirectory.appendingPathComponent(".gemini/antigravity-cli/log", isDirectory: true).path
        return seen.withLock { seen in
            // The folder's own time changes when a file in it is created, renamed or removed.
            let stamp = FileStamp(folder)
            if stamp != seen.folder, let names = try? FileManager.default.contentsOfDirectory(atPath: folder) {
                seen.folder = stamp
                seen.paths = names.filter { $0.hasPrefix("cli-") && $0.hasSuffix(".log") }.map { "\(folder)/\($0)" }
                seen.agyStart = earliestStart() ?? .distantPast
                let paths = Set(seen.paths)
                seen.files = seen.files.filter { paths.contains($0.key) }
            }

            var open: [String] = []
            for path in seen.paths {
                guard let stamp = FileStamp(path) else { continue }
                if stamp.modified >= seen.agyStart { open.append(path) }
                if stamp.modified >= since, seen.files[path]?.stamp != stamp {
                    seen.files[path] = read(path, stamp, after: seen.files[path], now: now)
                }
            }
            seen.paths = open

            return seen.files.values
                .compactMap { file in file.signal.map { (modified: file.stamp.modified, signal: $0) } }
                .filter { $0.modified >= since && $0.signal.detectedAt >= since }
                .max { ($0.modified, $0.signal.logFile) < ($1.modified, $1.signal.logFile) }?
                .signal
        }
    }

    /// Reads a changed file from its last known entry, at most the last `tailBytes`.
    private func read(_ path: String, _ stamp: FileStamp, after last: LogFile?, now: Date) -> LogFile? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }

        // A file that did not grow, or another one under the name, is read from its start.
        let known = last.flatMap { $0.stamp.file == stamp.file && $0.stamp.size < stamp.size ? $0 : nil }
        let tail = stamp.size > UInt64(tailBytes) ? stamp.size - UInt64(tailBytes) : 0
        let entry = known?.lastEntry ?? 0
        let start = tail > entry ? tail - 1 : entry
        guard (try? handle.seek(toOffset: start)) != nil,
              let data = try? handle.readToEnd() ?? Data() else { return nil }
        var bytes = [UInt8](data)[...]
        if tail > entry {
            bytes = bytes[(bytes.firstIndex(of: 0x0A).map { $0 + 1 } ?? bytes.endIndex)...]
        }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let lastEntry = Self.lastEntryStart(in: bytes, now: now, calendar: calendar) ?? bytes.startIndex
        return LogFile(
            stamp: stamp,
            lastEntry: start + UInt64(lastEntry),
            signal: Self.lastSignal(in: bytes, path: path, now: now, calendar: calendar) ?? known?.signal
        )
    }

    private static func lastSignal(
        in bytes: ArraySlice<UInt8>, path: String, now: Date, calendar: Calendar
    ) -> AntigravityQuotaExhaustionSignal? {
        guard mayReportExhaustion(bytes) else { return nil }
        var entryTime: Date?
        var entryLines: [String] = []
        var signal: AntigravityQuotaExhaustionSignal?

        func flushEntry() {
            defer { entryLines.removeAll(keepingCapacity: true) }
            let entry = entryLines.joined(separator: "\n")
            guard let entryTime, mayReportExhaustion(Array(entry.utf8)[...]),
                  let reason = matchExhaustionLine(entry) else { return }
            signal = AntigravityQuotaExhaustionSignal(logFile: path, reason: reason, detectedAt: entryTime)
        }

        for rawLine in String(decoding: bytes, as: UTF8.self).split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            if let time = parseGlogTimestamp(from: line, referenceDate: now, calendar: calendar) {
                flushEntry()
                entryTime = time
            }
            entryLines.append(line)
        }
        flushEntry()
        return signal
    }

    private static func lastEntryStart(in bytes: ArraySlice<UInt8>, now: Date, calendar: Calendar) -> Int? {
        var end = bytes.endIndex
        while end > bytes.startIndex {
            let start = bytes[..<(end - 1)].lastIndex(of: 0x0A).map { $0 + 1 } ?? bytes.startIndex
            let head = bytes[start..<end].prefix(32).prefix { $0 != 0x0A }
            if parseGlogTimestamp(from: String(decoding: head, as: UTF8.self), referenceDate: now, calendar: calendar) != nil {
                return start
            }
            end = start
        }
        return nil
    }

    /// Every entry `matchExhaustionLine` matches holds one of these.
    private static let exhaustionMarks = [
        "resource_exhausted", "quota reached", "quota limit reached",
        "credits balance is too low", "out of ai credits", "daily or billing cap",
    ].map { Array($0.utf8) }

    private static func mayReportExhaustion(_ bytes: ArraySlice<UInt8>) -> Bool {
        let lower = bytes.map { (0x41...0x5A).contains($0) ? $0 | 0x20 : $0 }
        return lower.withUnsafeBytes { text in
            exhaustionMarks.contains { memmem(text.baseAddress, text.count, $0, $0.count) != nil }
        }
    }

    /// Matches hard quota exhaustion signatures across a log line or multi-line entry (case-insensitive).
    /// Returns a concise human-readable reason on match, or `nil` for normal / transient log lines.
    public static func matchExhaustionLine(_ text: String) -> String? {
        var sawResourceExhausted = false
        var sawCode429 = false

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let lower = rawLine.lowercased()

            let hasResourceExhausted = lower.contains("resource_exhausted")
            let has429 = lower.contains("429") && containsCode429(in: lower)
            if hasResourceExhausted { sawResourceExhausted = true }
            if has429 { sawCode429 = true }

            if hasResourceExhausted {
                if lower.contains("individual quota reached") {
                    return "RESOURCE_EXHAUSTED: individual quota reached"
                }
                if lower.contains("quota exceeded") {
                    return "RESOURCE_EXHAUSTED: quota exceeded"
                }
                if lower.contains("quota_exhausted") {
                    return "RESOURCE_EXHAUSTED: QUOTA_EXHAUSTED"
                }
                if has429 {
                    return "RESOURCE_EXHAUSTED: code 429"
                }
            }

            if lower.contains("third-party quota reached") {
                return "Third-party quota reached"
            }
            if lower.contains("individual quota reached") {
                return "Individual quota reached"
            }
            if lower.contains("quota limit reached") {
                return "Quota limit reached"
            }
            if lower.contains("model quota reached") {
                return "Model quota reached"
            }
            if lower.contains("credits balance is too low") {
                return "Credits balance is too low"
            }
            if lower.contains("out of ai credits"), !lower.contains("ai: out of credits") {
                return "Out of AI credits"
            }
            if lower.contains("daily or billing cap") {
                return "Daily or billing cap reached"
            }
        }

        if sawResourceExhausted && sawCode429 {
            return "RESOURCE_EXHAUSTED: code 429"
        }
        return nil
    }

    // MARK: - Helpers

    private static let code429Regex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?<![a-z0-9_])(?:"?(?:code|status(?:[-_]?code)?|error)"?\s*[:=\s]\s*|http(?:/\d(?:\.\d)?)?[\s-]+)"?429"?(?![0-9])"#
    )

    static func containsCode429(in lowercasedLine: String) -> Bool {
        guard let regex = code429Regex else { return false }
        let range = NSRange(lowercasedLine.startIndex..<lowercasedLine.endIndex, in: lowercasedLine)
        return regex.firstMatch(in: lowercasedLine, options: [], range: range) != nil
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
