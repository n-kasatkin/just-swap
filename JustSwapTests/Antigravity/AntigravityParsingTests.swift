import Foundation
import Testing
@testable import JustSwapCore

private final class AntigravityTestBundleToken {}

private func antigravityFixture(_ name: String) throws -> Data {
    let bundle = Bundle(for: AntigravityTestBundleToken.self)
    let url = try #require(bundle.url(forResource: name, withExtension: nil, subdirectory: "Fixtures"))
    return try Data(contentsOf: url)
}

@Suite("Antigravity parsing & pace math")
struct AntigravityParsingTests {
    @Test func goKeyringBase64RoundTripAndPlainJSON() throws {
        let json = """
        {
          "token": {
            "access_token": "ya29.test-access",
            "token_type": "Bearer",
            "refresh_token": "1//test-refresh-secret",
            "expiry": "2026-12-15T12:00:00Z"
          },
          "auth_method": "oauth",
          "unified": true,
          "id_token_email": "alice@example.com"
        }
        """
        let rawEncoded = AntigravityCredentialPayload.goKeyringPrefix + Data(json.utf8).base64EncodedString()
        let decoded = try AntigravityCredentialPayload.decode(raw: rawEncoded)

        #expect(decoded.email == "alice@example.com")
        #expect(decoded.token.tokenType == "Bearer")
        #expect(decoded.expiryDate == AntigravityISO8601.parse("2026-12-15T12:00:00Z"))
        #expect(decoded.refreshTokenFingerprint == AntigravityCredentialPayload.sha256Hex("1//test-refresh-secret"))
        #expect(decoded.refreshTokenFingerprint.count == 64)
        #expect(decoded.encodedForKeychain() == rawEncoded)
        // Secrets must never appear in string descriptions.
        #expect(!decoded.description.contains("test-refresh-secret"))
        #expect(!decoded.description.contains("test-access"))

        // Plain JSON input also decodes and re-encodes with go-keyring-base64 prefix.
        let fromPlain = try AntigravityCredentialPayload.decode(raw: json)
        #expect(fromPlain.email == "alice@example.com")
        #expect(fromPlain.encodedForKeychain().hasPrefix(AntigravityCredentialPayload.goKeyringPrefix))
        let redecoded = try AntigravityCredentialPayload.decode(raw: fromPlain.encodedForKeychain())
        #expect(redecoded.refreshTokenFingerprint == decoded.refreshTokenFingerprint)
    }

    @Test func invalidCredentialRejected() {
        #expect(throws: AntigravityError.self) {
            _ = try AntigravityCredentialPayload.decode(raw: "go-keyring-base64:!!!not-base64!!!")
        }
        let missingEmail = #"{"token":{"access_token":"a","token_type":"Bearer","refresh_token":"r"}}"#
        #expect(throws: AntigravityError.self) {
            _ = try AntigravityCredentialPayload.decode(raw: missingEmail)
        }
        #expect(throws: AntigravityError.self) {
            _ = try AntigravityCredentialPayload.decode(raw: "plain garbage")
        }
    }

    @Test func decodesVerifiedUsageFixture() throws {
        let data = try antigravityFixture("antigravity-usage.json")
        // Fixed reference time: 3 days before 2026-12-21T11:45:43Z -> 4 days elapsed (~57.1% expected).
        let now = try #require(AntigravityISO8601.parse("2026-12-18T11:45:43Z"))
        let usage = try AntigravityCLI.parseUsageJSON(data, now: now)

        let gWeekly = try #require(usage.gemini.weekly)
        let g5h = try #require(usage.gemini.fiveHour)
        let tpWeekly = try #require(usage.thirdParty.weekly)
        let tp5h = try #require(usage.thirdParty.fiveHour)

        #expect(gWeekly.id == "gemini-weekly")
        #expect(gWeekly.window == "weekly")
        #expect(abs(gWeekly.usedPct - (1.0 - 0.778339147567749) * 100.0) < 0.0001)
        #expect(gWeekly.resetAt == AntigravityISO8601.parse("2026-12-21T11:45:43Z"))
        #expect(gWeekly.expectedPct != nil)
        #expect(gWeekly.aheadOfPace == false)
        #expect(gWeekly.willLastToReset == true)

        #expect(g5h.id == "gemini-5h")
        #expect(g5h.window == "5h")
        #expect(abs(g5h.usedPct - (1.0 - 0.7574902772903442) * 100.0) < 0.0001)
        #expect(g5h.resetAt == AntigravityISO8601.parse("2026-12-14T21:45:43Z"))

        #expect(tpWeekly.usedPct == 0.0)
        #expect(tpWeekly.resetAt == nil)
        #expect(tp5h.usedPct == 0.0)
        #expect(tp5h.resetAt == nil)
    }

    @Test func preservesExhaustedQuotaWhenAnotherWindowIsUnknown() throws {
        let data = Data("""
        {"command":{"data":{"groups":[{"name":"Gemini","buckets":[
          {"id":"gemini-weekly","window":"weekly"},
          {"id":"gemini-5h","window":"5h","remaining_fraction":0}
        ]}]}}}
        """.utf8)
        let usage = try AntigravityCLI.parseUsageJSON(data)
        #expect(usage.gemini.weekly == nil)
        #expect(usage.gemini.fiveHour?.usedPct == 100)
    }

    @Test func rejectsMalformedUsageJSON() {
        #expect(throws: AntigravityError.self) {
            _ = try AntigravityCLI.parseUsageJSON(Data("{bad json".utf8))
        }
        let errStatus = Data(#"{"status":"ERROR","error":"token expired","command":{"name":"usage"}}"#.utf8)
        #expect(throws: AntigravityError.self) {
            _ = try AntigravityCLI.parseUsageJSON(errStatus)
        }
    }

    @Test func parsesLoginStatusOutput() {
        #expect(AntigravityCLI.parseLoginStatus("Signed in as dev@example.com (Google OAuth).\n") == "dev@example.com")
        #expect(AntigravityCLI.parseLoginStatus("Not signed in.\n") == nil)
    }

    @Test func weeklyPaceComputesAheadAndSuppressesEarlyCycle() throws {
        let resetAt = try #require(AntigravityISO8601.parse("2026-12-21T00:00:00Z"))
        // 3.5 days elapsed (50% of week), 75% used -> +25% ahead of pace -> will not last to reset.
        let midWeek = resetAt.addingTimeInterval(-3.5 * 86400)
        let pace = try #require(WeeklyPaceCalculator.compute(usedPct: 75.0, resetAt: resetAt, fetchedAt: midWeek))
        #expect(abs(pace.expectedPct - 50.0) < 0.1)
        #expect(pace.aheadOfPace == true)
        #expect(pace.willLastToReset == false)
        #expect(pace.projectedExhaustionAt != nil)

        // Only 6 hours elapsed (< 24h suppression window) -> returns nil.
        let earlyWeek = resetAt.addingTimeInterval(-(7 * 86400 - 6 * 3600))
        #expect(WeeklyPaceCalculator.compute(usedPct: 40.0, resetAt: resetAt, fetchedAt: earlyWeek) == nil)
    }

    @Test func verificationURLDetectionAndHealth() throws {
        let expectedURL = try #require(URL(string: "https://accounts.google.com/v3/signin/continue?plt=abc429&continue=https://developers.google.com/gemini-code-assist/auth/auth_success_gemini"))
        let wrappedError = "Please verify your account at (\(expectedURL.absoluteString))."
        let jsonEmbeddedError = #"{"error":"\#(expectedURL.absoluteString)"}"#

        #expect(AntigravityHealth.extractVerificationURL(from: wrappedError) == expectedURL)
        #expect(AntigravityHealth.extractVerificationURL(from: jsonEmbeddedError) == expectedURL)
        #expect(AntigravityHealth.extractVerificationURL(from: "Error: https://accounts.google.com/o/oauth2/token") == nil)
        #expect(AntigravityHealth.extractVerificationURL(from: "Error: https://accounts.google.com") == nil)
        #expect(AntigravityHealth.extractVerificationURL(from: "Error: https://www.google.com/url?q=https://evil.com&x=gemini-code-assist/auth") == nil)

        // Returns .verificationRequired when usage == nil.
        let accountNoUsage = AntigravityAccount(number: 1, email: "user@example.com", usageError: wrappedError)
        let healthNoUsage = accountNoUsage.health(for: .gemini)
        #expect(healthNoUsage == .verificationRequired(expectedURL))
        #expect(healthNoUsage.verificationURL == expectedURL)
        #expect(healthNoUsage.tone == .warn)

        // Still returns .verificationRequired even when cached usage is present.
        let now = Date()
        let cachedUsage = AntigravityUsage(
            gemini: AntigravityPoolUsage(fiveHour: AntigravityQuotaBucket(id: "gemini-5h", window: "5h", remainingFraction: 0.8)),
            fetchedAt: now.addingTimeInterval(-30)
        )
        let accountWithUsage = AntigravityAccount(number: 1, email: "user@example.com", usage: cachedUsage, usageError: wrappedError)
        #expect(accountWithUsage.health(for: .gemini) == .verificationRequired(expectedURL))

        // decisionUsage returns nil for verification errors even within staleOKSeconds,
        // while still serving recent cached usage for ordinary transient fetch errors.
        let verifyEntry = AntigravityUsageStore.Entry(
            lastGood: cachedUsage,
            lastGoodFetchedAt: cachedUsage.fetchedAt,
            lastError: wrappedError
        )
        #expect(verifyEntry.decisionUsage(now: now) == nil)
        let transientEntry = AntigravityUsageStore.Entry(
            lastGood: cachedUsage,
            lastGoodFetchedAt: cachedUsage.fetchedAt,
            lastError: "network timeout"
        )
        #expect(transientEntry.decisionUsage(now: now) == cachedUsage)

        // Ordinary fetch error stays .fetchError.
        let ordinaryError = AntigravityAccount(number: 2, email: "other@example.com", usageError: "network timeout")
        #expect(ordinaryError.health(for: .gemini) == .fetchError("network timeout"))
        #expect(ordinaryError.health(for: .gemini).verificationURL == nil)
    }

    @Test func cliExtractErrorMessagePreservesVerificationURL() {
        let verifyURL = "https://accounts.google.com/v3/signin/continue?plt=xyz&continue=https://developers.google.com/gemini-code-assist/auth/auth_success_gemini"
        let multiLineStderr = """
        Account verification required before continuing.
        Open \(verifyURL).
        After verifying, retry the command.
        """
        let stderrResult = ProcessResult(status: 1, stdout: Data(), stderr: Data(multiLineStderr.utf8))
        #expect(AntigravityCLI.extractErrorMessage(stderrResult) == verifyURL)

        let ordinaryStderr = "Warning: retrying\nconnection reset by peer\n"
        let ordinaryResult = ProcessResult(status: 1, stdout: Data(), stderr: Data(ordinaryStderr.utf8))
        #expect(AntigravityCLI.extractErrorMessage(ordinaryResult) == "connection reset by peer")
    }

    @Test func processScannerExcludesProbesAndServerButKeepsInteractiveAndLogin() {
        let ps = """
          101 /Users/x/.local/bin/agy agy --conversation=abc --mode auto
          102 /Users/x/.local/bin/agy agy --log-file /tmp/a.log usage --json
          103 /Users/x/.local/bin/agy agy usage --output-format json
          104 /Users/x/.local/bin/agy agy -p hello
          105 /Users/x/.local/bin/agy agy server run
          106 /Users/x/.local/bin/agy agy help usage
          107 /Users/x/.local/bin/agy agy login
          108 /Users/x/.local/bin/agy agy login --status
          109 /Applications/Antigravity.app/Contents/MacOS/Antigravity Antigravity
          110 /Users/x/.local/bin/agy agy usage
          111 /Users/x/.local/bin/agy agy --model --print
          112 /Users/x/.local/bin/agy agy -- --print
          113 /Users/x/.local/bin/agy agy -i --print
          114 /Users/x/.local/bin/agy agy --prompt-interactive usage
          115 /Users/x/.local/bin/agy agy logout
          116 /Users/x/.local/bin/agy agy -p=hello
          117 /Users/x/.local/bin/agy agy -i fix usage
          118 /Users/x/.local/bin/agy agy --prompt-interactive=check server
          119 /Users/x/.local/bin/agy agy -i debug --print
          120 /Users/x/.local/bin/agy agy -i=check server
          121 /Users/x/.local/bin/agy agy --model -i usage
        """
        #expect(AntigravityProcessScanner.parsePSOutput(ps) == [101, 107, 112, 113, 114, 117, 118, 119, 120])
        #expect(AntigravityProcessScanner.parsePSOutput(ps, promptRuns: true)
            == [101, 104, 107, 111, 112, 113, 114, 116, 117, 118, 119, 120])
    }

    @Test func processScannerFindsARunningAgy() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // A link: macOS kills a copy of its own programs at their start.
        let agy = folder.appendingPathComponent("agy")
        try FileManager.default.createSymbolicLink(atPath: agy.path, withDestinationPath: "/bin/sleep")
        let process = Process()
        process.executableURL = agy
        process.arguments = ["60"]
        try process.run()
        defer {
            process.terminate()
            process.waitUntilExit()
        }
        #expect(AntigravityProcessScanner.runningAgyPIDs().contains(process.processIdentifier))
    }

    @Test func processScannerFindsAShellThatBecameAgy() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let agy = folder.appendingPathComponent("agy")
        try FileManager.default.createSymbolicLink(atPath: agy.path, withDestinationPath: "/bin/sleep")
        let process = Process()
        let input = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "read line; exec \"$0\" 60", agy.path]
        process.standardInput = input
        try process.run()
        defer {
            process.terminate()
            process.waitUntilExit()
        }
        #expect(!AntigravityProcessScanner.runningAgyPIDs().contains(process.processIdentifier))
        try input.fileHandleForWriting.write(contentsOf: Data("\n".utf8))
        var found = false
        for _ in 0..<100 where !found {
            try await Task.sleep(for: .milliseconds(50))
            found = AntigravityProcessScanner.runningAgyPIDs().contains(process.processIdentifier)
        }
        #expect(found)
    }

    @Test func httpStatusMatcherAnchors429And401() {
        #expect(AntigravityUsageService.matchesHTTPStatus(429, in: "http 429 too many requests"))
        #expect(AntigravityUsageService.matchesHTTPStatus(429, in: #"{"code":429}"#))
        #expect(AntigravityUsageService.matchesHTTPStatus(429, in: "429 resource_exhausted"))
        #expect(AntigravityUsageService.matchesHTTPStatus(401, in: "unauthorized (401)"))
        #expect(AntigravityUsageService.matchesHTTPStatus(401, in: "status: 401"))
        #expect(AntigravityUsageService.matchesHTTPStatus(401, in: "request failed: 401 unauthorized"))
        #expect(AntigravityUsageService.matchesHTTPStatus(401, in: "api returned 401"))
        #expect(AntigravityUsageService.matchesHTTPStatus(429, in: "got 429"))
        #expect(AntigravityUsageService.matchesHTTPStatus(429, in: #"{"code": "429"}"#))

        #expect(!AntigravityUsageService.matchesHTTPStatus(429, in: "dial tcp 127.0.0.1:4290 refused"))
        #expect(!AntigravityUsageService.matchesHTTPStatus(429, in: "port 429 unreachable"))
        #expect(!AntigravityUsageService.matchesHTTPStatus(429, in: "task-124290 failed"))
        #expect(!AntigravityUsageService.matchesHTTPStatus(429, in: "item (429)"))
        #expect(!AntigravityUsageService.matchesHTTPStatus(429, in: "got 429ms"))
        #expect(!AntigravityUsageService.matchesHTTPStatus(401, in: "request id=401 timed out"))
        #expect(!AntigravityUsageService.matchesHTTPStatus(401, in: "pid 401 exited"))
        #expect(!AntigravityUsageService.matchesHTTPStatus(401, in: "build (401)"))
    }
}
