import Foundation
import Testing
@testable import JustSwapCore

@Suite("Antigravity log watchdog")
struct AntigravityLogWatchdogTests {
    @Test("Detects recent RESOURCE_EXHAUSTED and billing cap lines from cli log tail")
    func detectsRecentExhaustionSignal() throws {
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("justswap-log-watchdog-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let logDir = tempHome.appendingPathComponent(".gemini/antigravity-cli/log", isDirectory: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let now = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 12, day: 16, hour: 13, minute: 42, second: 10
        )))
        let since = now.addingTimeInterval(-30) // 13:41:40

        let logURL = logDir.appendingPathComponent("cli-20261216-134200.log")
        let logContent = """
        I1216 13:41:50.100000 1001 client.go:42] sending model request
        E1216 13:42:08.501393 1001 client.go:88] rpc error: code = RESOURCE_EXHAUSTED desc = individual quota reached for model
        """
        try (logContent + "\n").write(to: logURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: logURL.path)

        let watchdog = AntigravityLogWatchdog(homeDirectory: tempHome)
        let signal = try #require(watchdog.detectRecentExhaustion(since: since, now: now))

        #expect(URL(fileURLWithPath: signal.logFile).resolvingSymlinksInPath().path == logURL.resolvingSymlinksInPath().path)
        #expect(signal.reason.localizedCaseInsensitiveContains("individual quota reached"))
        #expect(signal.detectedAt >= since)
        #expect(signal.detectedAt <= now)

        // Direct pattern matching covers all hard quota exhaustion signatures case-insensitively.
        #expect(AntigravityLogWatchdog.matchExhaustionLine("RESOURCE_EXHAUSTED: individual quota reached") != nil)
        #expect(AntigravityLogWatchdog.matchExhaustionLine("status resource_exhausted: quota exceeded") != nil)
        #expect(AntigravityLogWatchdog.matchExhaustionLine("HTTP code 429 RESOURCE_EXHAUSTED") != nil)
        #expect(AntigravityLogWatchdog.matchExhaustionLine("error RESOURCE_EXHAUSTED reason=QUOTA_EXHAUSTED") != nil)
        #expect(AntigravityLogWatchdog.matchExhaustionLine("Request blocked: Credits balance is too low") != nil)
        #expect(AntigravityLogWatchdog.matchExhaustionLine("Hit daily or billing cap for account") != nil)
    }

    @Test("Ignores missing log dir, stale pre-since lines, non-cli logs, and non-exhaustion messages")
    func ignoresStaleOrNonExhaustionLines() throws {
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("justswap-log-watchdog-stale-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let now = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 12, day: 16, hour: 13, minute: 42, second: 10
        )))
        let since = now.addingTimeInterval(-30) // 13:41:40

        let watchdog = AntigravityLogWatchdog(homeDirectory: tempHome)
        // Missing log directory returns nil cleanly.
        #expect(watchdog.detectRecentExhaustion(since: since, now: now) == nil)

        let logDir = tempHome.appendingPathComponent(".gemini/antigravity-cli/log", isDirectory: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)

        // 1. Non-cli log file is ignored even with a recent mtime and matching text.
        let otherLog = logDir.appendingPathComponent("daemon-20261216.log")
        try "E1216 13:42:05.000000 1001 x.go:1] credits balance is too low\n".write(
            to: otherLog, atomically: true, encoding: .utf8
        )
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: otherLog.path)

        // 2. Old cli log whose mtime is before `since` is ignored.
        let oldCliLog = logDir.appendingPathComponent("cli-20261216-120000.log")
        try "E1216 12:00:05.000000 1001 x.go:1] RESOURCE_EXHAUSTED quota exceeded\n".write(
            to: oldCliLog, atomically: true, encoding: .utf8
        )
        try FileManager.default.setAttributes(
            [.modificationDate: since.addingTimeInterval(-600)],
            ofItemAtPath: oldCliLog.path
        )

        // 3. Recently updated cli log whose exhaustion line occurred BEFORE `since`, followed by benign lines.
        let recentCliLog = logDir.appendingPathComponent("cli-20261216-134000.log")
        let mixedContent = """
        E1216 13:40:00.000000 1001 client.go:88] RESOURCE_EXHAUSTED code 429
        I1216 13:42:05.000000 1001 client.go:90] request succeeded after retry
        W1216 13:42:07.000000 1001 client.go:95] transient 429 retry scheduled
        """
        try (mixedContent + "\n").write(to: recentCliLog, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: recentCliLog.path)

        // 4. Untimestamped exhaustion line at top of tail (e.g., mid-record slice) must be ignored.
        let untimestampedLog = logDir.appendingPathComponent("cli-20261216-134209.log")
        let untimestampedContent = """
        rpc error: code = RESOURCE_EXHAUSTED desc = individual quota reached
        I1216 13:42:09.000000 1001 client.go:99] heartbeat ok
        """
        try (untimestampedContent + "\n").write(to: untimestampedLog, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: untimestampedLog.path)

        #expect(watchdog.detectRecentExhaustion(since: since, now: now) == nil)

        // Non-exhaustion and incomplete signatures must not false-positive.
        #expect(AntigravityLogWatchdog.matchExhaustionLine("I1216 13:42:08.501393 request completed 200 OK") == nil)
        #expect(AntigravityLogWatchdog.matchExhaustionLine("RESOURCE_EXHAUSTED transient concurrency burst") == nil)
        #expect(AntigravityLogWatchdog.matchExhaustionLine("HTTP status code 429 backing off") == nil)
        #expect(AntigravityLogWatchdog.matchExhaustionLine("RESOURCE_EXHAUSTED\ncode 429") == nil)
    }
}
