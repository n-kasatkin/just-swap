import Foundation
import Testing
@testable import JustSwapCore

private final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) {
        self.current = start
    }

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }
}

private final class StubAntigravityCLI: AntigravityCLIProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var pids: [Int32] = []

    func setRunningPIDs(_ newPIDs: [Int32]) {
        lock.lock()
        pids = newPIDs
        lock.unlock()
    }

    var probeUsage: AntigravityUsage?
    var probeError: Error?
    var isolatedError: Error?
    var isolatedUsage: AntigravityUsage?
    var restartDuringProbe: Int32?
    private var isolatedCalls = 0
    private var liveCalls = 0

    func isolatedProbeCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return isolatedCalls
    }

    func liveProbeCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return liveCalls
    }

    func usageJSON() async throws -> AntigravityUsage {
        lock.withLock { liveCalls += 1 }
        if let restartDuringProbe { setRunningPIDs([restartDuringProbe]) }
        if let probeError { throw probeError }
        if let probeUsage { return probeUsage }
        throw AntigravityError.cliFailed(status: 1, message: "unexpected live probe in unit test")
    }

    func fetchUsageIsolated(credentialJSON: Data) async throws -> (usage: AntigravityUsage, updatedCredentialJSON: Data?) {
        lock.withLock { isolatedCalls += 1 }
        if let isolatedError { throw isolatedError }
        if let isolatedUsage { return (isolatedUsage, nil) }
        let usage = try await usageJSON()
        return (usage, nil)
    }

    func loginStatus() async throws -> String? { nil }
    func loginInteractive() async throws {}
    func startLoginNoBrowser() async throws -> AntigravityNoBrowserSession {
        AntigravityNoBrowserSession(authURL: nil, initialOutput: "", submitCode: { _ in "" }, cancel: {})
    }

    func runningAgyPIDs() -> [Int32] {
        lock.lock()
        defer { lock.unlock() }
        return pids
    }
}

private func makeUsage(
    gemini5hUsed: Double,
    geminiWeeklyUsed: Double,
    geminiWeeklyReset: Date?,
    tp5hUsed: Double = 0,
    tpWeeklyUsed: Double = 0,
    now: Date
) -> AntigravityUsage {
    AntigravityUsage(
        gemini: AntigravityPoolUsage(
            fiveHour: AntigravityQuotaBucket(
                id: "gemini-5h",
                window: "5h",
                remainingFraction: max(0, 1.0 - gemini5hUsed / 100.0),
                resetAt: now.addingTimeInterval(3600)
            ),
            weekly: AntigravityQuotaBucket(
                id: "gemini-weekly",
                window: "weekly",
                remainingFraction: max(0, 1.0 - geminiWeeklyUsed / 100.0),
                resetAt: geminiWeeklyReset
            )
        ),
        thirdParty: AntigravityPoolUsage(
            fiveHour: AntigravityQuotaBucket(
                id: "3p-5h",
                window: "5h",
                remainingFraction: max(0, 1.0 - tp5hUsed / 100.0),
                resetAt: tp5hUsed > 0 ? now.addingTimeInterval(3600) : nil
            ),
            weekly: AntigravityQuotaBucket(
                id: "3p-weekly",
                window: "weekly",
                remainingFraction: max(0, 1.0 - tpWeeklyUsed / 100.0),
                resetAt: tpWeeklyUsed > 0 ? now.addingTimeInterval(86400 * 3) : nil
            )
        ),
        fetchedAt: now,
        source: "test"
    )
}

private struct TestHarness {
    let dir: URL
    let clock: MutableClock
    let keychain: InMemoryAntigravityKeychain
    let cli: StubAntigravityCLI
    let vault: AntigravityVault
    let store: AntigravityUsageStore
    let usageService: AntigravityUsageService
    let herdr: MockHerdrRestarter
    let engine: AntigravityAutoSwitchEngine

    init(accounts: [String], settings: AntigravitySettings = .defaults) async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agy-auto-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let clock = MutableClock(AntigravityISO8601.parse("2026-12-15T12:00:00Z")!)
        let keychain = InMemoryAntigravityKeychain()
        let cli = StubAntigravityCLI()
        let vault = AntigravityVault(directory: dir, keychain: keychain, homeDirectory: dir, now: { clock.now() })
        let store = AntigravityUsageStore(url: vault.cacheDirectoryURL.appendingPathComponent("usage.json"))
        let usageService = AntigravityUsageService(vault: vault, cli: cli, store: store, now: { clock.now() })

        for (idx, email) in accounts.enumerated() {
            let cred = AntigravityCredentialPayload(
                token: .init(accessToken: "acc-\(idx)", refreshToken: "ref-\(idx)"),
                idTokenEmail: email
            )
            try await keychain.write(service: vault.liveKeychainService, account: vault.liveKeychainAccount, value: cred.encodedForKeychain())
            _ = try await vault.addCurrent()
        }
        // Make slot 1 active by default.
        if !accounts.isEmpty {
            _ = try await vault.switchTo(slot: 1)
        }
        try await vault.saveSettings(settings)

        let herdr = MockHerdrRestarter { cli.setRunningPIDs([]) }
        self.herdr = herdr
        let engine = AntigravityAutoSwitchEngine(
            vault: vault,
            usageService: usageService,
            cli: cli,
            herdrRestarter: herdr,
            logWatchdog: AntigravityLogWatchdog(homeDirectory: dir),
            now: { clock.now() }
        )

        self.dir = dir
        self.clock = clock
        self.keychain = keychain
        self.cli = cli
        self.vault = vault
        self.store = store
        self.usageService = usageService
        self.engine = engine
    }

    func seedUsage(email: String, usage: AntigravityUsage) async {
        let now = clock.now()
        await store.recordSuccess(
            email: email,
            usage: usage,
            nextPollAt: now.addingTimeInterval(300),
            pollIntervalSeconds: 300,
            fingerprint: nil,
            now: now
        )
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: dir)
    }
}

@Suite("Antigravity autoswitch engine")
struct AntigravityAutoSwitchTests {
    @Test("An idle conversation survives stale quota refresh and stays on the original slot if no room remains",
          arguments: [20.0, 100.0])
    func stalePeerHandoff(peerUsage: Double) async throws {
        let h = try await TestHarness(accounts: ["a@ex.com", "b@ex.com"])
        defer { h.cleanup() }
        func usage(_ used: Double) -> AntigravityUsage {
            makeUsage(gemini5hUsed: used, geminiWeeklyUsed: 0, geminiWeeklyReset: nil, now: h.clock.now())
        }
        await h.seedUsage(email: "b@ex.com", usage: usage(5))
        h.clock.advance(by: 3700)
        await h.seedUsage(email: "a@ex.com", usage: usage(100))
        h.cli.probeUsage = usage(peerUsage)
        h.cli.setRunningPIDs([42])
        await h.herdr.setInspection(AntigravityHerdrInspection(available: true, panes: [
            AntigravityHerdrPane(paneID: "w1:p1", conversationID: "conv-1", pid: 42, status: "idle")
        ]))
        await h.engine.runTickOnce()
        let expected = peerUsage == 100 ? 1 : 2
        #expect(try await h.vault.loadState().activeAccountNumber == expected)
        #expect(await h.herdr.inspectAgyPanes().panes.first?.conversationID == "conv-1")
        #expect(await h.store.entry(for: "b@ex.com").lastGoodFetchedAt == h.clock.now())
        if peerUsage == 100 { #expect(await h.herdr.recordedStopCalls().isEmpty) }
    }

    @Test func bestStrategySwitchesAtLineAndRespectsHysteresis() async throws {
        var settings = AntigravitySettings.defaults
        settings.strategy = "best"
        settings.threshold = 90
        settings.hysteresisPct = 10
        let h = try await TestHarness(accounts: ["a@ex.com", "b@ex.com", "c@ex.com"], settings: settings)
        defer { h.cleanup() }
        let now = h.clock.now()

        // Active slot 1 at 92% (headroom 8%), slot 2 at 85% (headroom 15% -> delta 7% < hysteresis 10%), slot 3 at 86% (delta 6%).
        await h.seedUsage(email: "a@ex.com", usage: makeUsage(gemini5hUsed: 92, geminiWeeklyUsed: 40, geminiWeeklyReset: now.addingTimeInterval(86400 * 5), now: now))
        await h.seedUsage(email: "b@ex.com", usage: makeUsage(gemini5hUsed: 85, geminiWeeklyUsed: 40, geminiWeeklyReset: now.addingTimeInterval(86400 * 5), now: now))
        await h.seedUsage(email: "c@ex.com", usage: makeUsage(gemini5hUsed: 86, geminiWeeklyUsed: 40, geminiWeeklyReset: now.addingTimeInterval(86400 * 5), now: now))

        let holdEvents = await h.engine.runTickOnce(skipRefresh: true)
        #expect(holdEvents.contains { if case .noSwitch(_, let r, _) = $0 { return r == "hysteresis" }; return false })

        // Give slot 3 plenty of room (30% used -> headroom 70%, beats 8% by 62% >= 10%).
        await h.seedUsage(email: "c@ex.com", usage: makeUsage(gemini5hUsed: 30, geminiWeeklyUsed: 20, geminiWeeklyReset: now.addingTimeInterval(86400 * 5), now: now))
        let switchEvents = await h.engine.runTickOnce(skipRefresh: true)
        #expect(switchEvents.contains { if case .switched(_, "proactive", 1, _, 3, "c@ex.com", _) = $0 { return true }; return false })
    }

    @Test func weeklyFirstStrategyPrefersSoonestWeeklyReset() async throws {
        var settings = AntigravitySettings.defaults
        settings.strategy = "weekly-first"
        settings.threshold = 90
        settings.hysteresisPct = 10
        let h = try await TestHarness(accounts: ["a@ex.com", "b@ex.com", "c@ex.com"], settings: settings)
        defer { h.cleanup() }
        let now = h.clock.now()

        // Slot 1 over line (92%). Slot 2 has less room (50%) but resets in 1 day; Slot 3 has more room (10%) but resets in 6 days.
        await h.seedUsage(email: "a@ex.com", usage: makeUsage(gemini5hUsed: 92, geminiWeeklyUsed: 50, geminiWeeklyReset: now.addingTimeInterval(86400 * 4), now: now))
        await h.seedUsage(email: "b@ex.com", usage: makeUsage(gemini5hUsed: 50, geminiWeeklyUsed: 50, geminiWeeklyReset: now.addingTimeInterval(86400 * 1), now: now))
        await h.seedUsage(email: "c@ex.com", usage: makeUsage(gemini5hUsed: 10, geminiWeeklyUsed: 10, geminiWeeklyReset: now.addingTimeInterval(86400 * 6), now: now))

        let events = await h.engine.runTickOnce(skipRefresh: true)
        #expect(events.contains { if case .switched(_, "proactive", 1, _, 2, "b@ex.com", _) = $0 { return true }; return false })
    }

    @Test func consumeFirstLeavesBeforeLineForEarlierReset() async throws {
        var settings = AntigravitySettings.defaults
        settings.strategy = "consume-first"
        settings.threshold = 90
        let h = try await TestHarness(accounts: ["a@ex.com", "b@ex.com"], settings: settings)
        defer { h.cleanup() }
        let now = h.clock.now()

        // Active slot 1 is well below line (20%), resets in 5 days; slot 2 is under line (40%), resets in 1 day -> switch early!
        await h.seedUsage(email: "a@ex.com", usage: makeUsage(gemini5hUsed: 20, geminiWeeklyUsed: 20, geminiWeeklyReset: now.addingTimeInterval(86400 * 5), now: now))
        await h.seedUsage(email: "b@ex.com", usage: makeUsage(gemini5hUsed: 40, geminiWeeklyUsed: 40, geminiWeeklyReset: now.addingTimeInterval(86400 * 1), now: now))

        let events = await h.engine.runTickOnce(skipRefresh: true)
        #expect(events.contains { if case .switched(_, "consume-first", 1, _, 2, "b@ex.com", _) = $0 { return true }; return false })
    }

    @Test func priorityConsumeFirstRespectsTiersAndStrictUnderLineLanding() async throws {
        var settings = AntigravitySettings.defaults
        settings.strategy = "priority-consume-first"
        settings.threshold = 90
        settings.cooldownSeconds = 0
        let h = try await TestHarness(accounts: ["a@ex.com", "b@ex.com"], settings: settings)
        defer { h.cleanup() }
        try await h.vault.setPriority(slot: 1, tier: 1)
        try await h.vault.setPriority(slot: 2, tier: 2)
        let now = h.clock.now()

        // Higher priority tier 2 is under line -> leaves tier 1 before threshold.
        await h.seedUsage(email: "a@ex.com", usage: makeUsage(gemini5hUsed: 10, geminiWeeklyUsed: 10, geminiWeeklyReset: now.addingTimeInterval(86400 * 1), now: now))
        await h.seedUsage(email: "b@ex.com", usage: makeUsage(gemini5hUsed: 30, geminiWeeklyUsed: 30, geminiWeeklyReset: now.addingTimeInterval(86400 * 5), now: now))

        let promoted = await h.engine.runTickOnce(skipRefresh: true)
        #expect(promoted.contains { if case .switched(_, "priority-consume-first", 1, _, 2, "b@ex.com", _) = $0 { return true }; return false })

        // Now active slot 2 hits 100%, and slot 1 is at 95% (over line 90%). Priority strategy MUST NOT land on an over-line slot!
        await h.seedUsage(email: "b@ex.com", usage: makeUsage(gemini5hUsed: 100, geminiWeeklyUsed: 100, geminiWeeklyReset: now.addingTimeInterval(86400 * 5), now: now))
        await h.seedUsage(email: "a@ex.com", usage: makeUsage(gemini5hUsed: 95, geminiWeeklyUsed: 50, geminiWeeklyReset: now.addingTimeInterval(86400 * 1), now: now))

        let stayed = await h.engine.runTickOnce(skipRefresh: true)
        #expect(stayed.contains { if case .noSwitch(_, "no-under-line-candidate", _) = $0 { return true }; return false })
        let state = try await h.vault.loadState()
        #expect(state.activeAccountNumber == 2)
    }

    @Test func poolTargetGeminiVsAllVsClaudeGpt() async throws {
        var settings = AntigravitySettings.defaults
        settings.strategy = "best"
        settings.threshold = 90
        settings.pool = .gemini
        let h = try await TestHarness(accounts: ["a@ex.com", "b@ex.com"], settings: settings)
        defer { h.cleanup() }
        let now = h.clock.now()

        // Active slot 1 has plenty of Gemini (20%), but Claude/GPT is at 95%.
        await h.seedUsage(email: "a@ex.com", usage: makeUsage(gemini5hUsed: 20, geminiWeeklyUsed: 10, geminiWeeklyReset: now.addingTimeInterval(86400 * 4), tp5hUsed: 95, now: now))
        await h.seedUsage(email: "b@ex.com", usage: makeUsage(gemini5hUsed: 20, geminiWeeklyUsed: 10, geminiWeeklyReset: now.addingTimeInterval(86400 * 4), tp5hUsed: 10, now: now))

        // Under `.gemini` (default), holds because Gemini is at 20%.
        let geminiEvents = await h.engine.runTickOnce(skipRefresh: true)
        #expect(geminiEvents.contains { if case .noSwitch(_, "below-threshold", _) = $0 { return true }; return false })

        // Under `.all`, switches because Claude/GPT bucket is at 95% >= 90%.
        settings.pool = .all
        try await h.vault.saveSettings(settings)
        let allEvents = await h.engine.runTickOnce(skipRefresh: true)
        #expect(allEvents.contains { if case .switched(_, "proactive", 1, _, 2, "b@ex.com", _) = $0 { return true }; return false })
    }

    @Test func cooldownAndQuarantineWithRunningTerminal() async throws {
        var settings = AntigravitySettings.defaults
        settings.strategy = "best"
        settings.threshold = 90
        settings.cooldownSeconds = 300
        let h = try await TestHarness(accounts: ["a@ex.com", "b@ex.com", "c@ex.com"], settings: settings)
        defer { h.cleanup() }
        let now = h.clock.now()

        // Seed usage, then quarantine slot 2 so only slot 3 is eligible.
        await h.seedUsage(email: "a@ex.com", usage: makeUsage(gemini5hUsed: 95, geminiWeeklyUsed: 20, geminiWeeklyReset: now.addingTimeInterval(86400 * 5), now: now))
        await h.seedUsage(email: "b@ex.com", usage: makeUsage(gemini5hUsed: 0, geminiWeeklyUsed: 0, geminiWeeklyReset: now.addingTimeInterval(86400 * 5), now: now))
        await h.seedUsage(email: "c@ex.com", usage: makeUsage(gemini5hUsed: 10, geminiWeeklyUsed: 10, geminiWeeklyReset: now.addingTimeInterval(86400 * 5), now: now))
        await h.store.setQuarantine(email: "b@ex.com", reason: "invalid_grant", fingerprint: nil, now: now)

        // An unmanaged terminal stays open while the launch default changes.
        h.cli.setRunningPIDs([4242])
        let switchedEvents = await h.engine.runTickOnce(skipRefresh: true)
        #expect(switchedEvents.contains { if case .switched(_, "proactive", 1, _, 3, "c@ex.com", _) = $0 { return true }; return false })

        // Slot 3 quickly reaches 92%, slot 1 dropped to 50% (recovered > 3%): cooldown still blocks at +60s!
        h.clock.advance(by: 60)
        await h.seedUsage(email: "c@ex.com", usage: makeUsage(gemini5hUsed: 92, geminiWeeklyUsed: 20, geminiWeeklyReset: h.clock.now().addingTimeInterval(86400 * 5), now: h.clock.now()))
        await h.seedUsage(email: "a@ex.com", usage: makeUsage(gemini5hUsed: 50, geminiWeeklyUsed: 20, geminiWeeklyReset: h.clock.now().addingTimeInterval(86400 * 5), now: h.clock.now()))
        let cooldownEvents = await h.engine.runTickOnce(skipRefresh: true)
        #expect(cooldownEvents.contains { if case .noSwitch(_, "cooldown", _) = $0 { return true }; return false })

        // Advance past 300s cooldown -> switch proceeds back to recovered slot 1.
        h.clock.advance(by: 250)
        let afterCooldownEvents = await h.engine.runTickOnce(skipRefresh: true)
        #expect(afterCooldownEvents.contains { if case .switched(_, "proactive", 3, _, 1, "a@ex.com", _) = $0 { return true }; return false })
    }

    @Test func immediateAutomaticSwitchUpdatesCooldownAndEmitsEvent() async throws {
        var settings = AntigravitySettings.defaults
        settings.strategy = "best"
        settings.threshold = 90
        settings.cooldownSeconds = 300
        let h = try await TestHarness(accounts: ["a@ex.com", "b@ex.com"], settings: settings)
        defer { h.cleanup() }
        let now = h.clock.now()

        await h.seedUsage(email: "a@ex.com", usage: makeUsage(gemini5hUsed: 95, geminiWeeklyUsed: 20, geminiWeeklyReset: now.addingTimeInterval(86400 * 5), now: now))
        await h.seedUsage(email: "b@ex.com", usage: makeUsage(gemini5hUsed: 10, geminiWeeklyUsed: 10, geminiWeeklyReset: now.addingTimeInterval(86400 * 5), now: now))

        // Capture emitted events from engine.
        final class EventCollector: @unchecked Sendable {
            private let lock = NSLock()
            var events: [AntigravityAutoEvent] = []
            func append(_ e: AntigravityAutoEvent) {
                lock.lock(); events.append(e); lock.unlock()
            }
            func all() -> [AntigravityAutoEvent] {
                lock.lock(); defer { lock.unlock() }; return events
            }
        }
        let collector = EventCollector()
        await h.engine.setOnEvent { event in collector.append(event) }

        h.cli.setRunningPIDs([5151])
        _ = await h.engine.runTickOnce(skipRefresh: true)
        #expect(try await h.vault.loadState().activeAccountNumber == 2)
        #expect(await h.engine.coordinator.currentState().pendingSwitch == nil)

        let persisted = await h.engine.currentState()
        #expect(persisted.lastSwitchAt == h.clock.now())
        #expect(persisted.lastLeftSlot == 1)
        #expect(persisted.lastLeftRawHeadroom == 5.0)
        #expect(persisted.consecutiveUnhealthyTicks == 0)
        #expect(collector.all().contains {
            if case .switched(_, "proactive", 1, _, 2, "b@ex.com", _) = $0 { return true }
            return false
        })
    }

    @Test func manualSwitchIgnoresQuotaErrorFromPreviousAccount() async throws {
        let h = try await TestHarness(accounts: ["a@ex.com", "b@ex.com"])
        defer { h.cleanup() }
        let logDir = h.dir.appendingPathComponent(".gemini/antigravity-cli/log", isDirectory: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let log = logDir.appendingPathComponent("cli-old.log")
        h.clock.advance(by: 1)
        let signalDate = h.clock.now()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MMdd HH:mm:ss"
        try Data("E\(formatter.string(from: signalDate)).000000 42 client.go:42] RESOURCE_EXHAUSTED: code 429\n".utf8).write(to: log)
        try FileManager.default.setAttributes([.modificationDate: signalDate], ofItemAtPath: log.path)
        await h.seedUsage(email: "a@ex.com", usage: makeUsage(gemini5hUsed: 5, geminiWeeklyUsed: 5, geminiWeeklyReset: nil, now: signalDate))
        h.clock.advance(by: 2)
        _ = await h.engine.switchManually(toSlot: 2, expectedEmail: "b@ex.com")
        h.cli.setRunningPIDs([43])
        h.cli.probeUsage = makeUsage(gemini5hUsed: 100, geminiWeeklyUsed: 10, geminiWeeklyReset: nil, now: h.clock.now())
        #expect(await h.engine.checkQuotaExhaustionWatchdog() == nil)
        h.clock.advance(by: 2)
        let late = h.clock.now()
        try Data("E\(formatter.string(from: late)).000000 42 client.go:42] RESOURCE_EXHAUSTED: code 429\n".utf8).write(to: log)
        try FileManager.default.setAttributes([.modificationDate: late], ofItemAtPath: log.path)
        h.cli.probeUsage = makeUsage(gemini5hUsed: 5, geminiWeeklyUsed: 5, geminiWeeklyReset: nil, now: late)
        #expect(await h.engine.checkQuotaExhaustionWatchdog() == nil)
        #expect(try await h.vault.loadState().activeAccountNumber == 2)
    }

    @Test func watchdogRejectsRestartDuringQuotaRefresh() async throws {
        let h = try await TestHarness(accounts: ["a@ex.com", "b@ex.com"])
        defer { h.cleanup() }
        let engine = AntigravityAutoSwitchEngine(
            vault: h.vault, usageService: h.usageService, cli: h.cli, herdrRestarter: h.herdr,
            detectExhaustion: { _, now in .init(logFile: "cli.log", reason: "429", detectedAt: now) },
            now: { h.clock.now() }
        )
        h.cli.setRunningPIDs([42])
        h.cli.restartDuringProbe = 43
        h.cli.probeUsage = makeUsage(gemini5hUsed: 100, geminiWeeklyUsed: 5, geminiWeeklyReset: nil, now: h.clock.now())
        await h.seedUsage(email: "b@ex.com", usage: makeUsage(gemini5hUsed: 5, geminiWeeklyUsed: 5, geminiWeeklyReset: nil, now: h.clock.now()))
        #expect(await engine.checkQuotaExhaustionWatchdog() == nil)
        #expect(try await h.vault.loadState().activeAccountNumber == 1)
    }

    @Test func driftedActiveSlotProbesViaIsolatedCLIWithoutDeferring() async throws {
        let h = try await TestHarness(accounts: ["a@ex.com", "b@ex.com"])
        defer { h.cleanup() }

        // Drift the live Keychain to slot 2's credential while slot 1 is active, and mark an agy PID running.
        let driftedCred = AntigravityCredentialPayload(
            token: .init(accessToken: "acc-drift", refreshToken: "ref-drift"),
            idTokenEmail: "b@ex.com"
        )
        try await h.keychain.write(
            service: h.vault.liveKeychainService,
            account: h.vault.liveKeychainAccount,
            value: driftedCred.encodedForKeychain()
        )
        h.cli.setRunningPIDs([7777])
        h.cli.probeUsage = makeUsage(gemini5hUsed: 25, geminiWeeklyUsed: 15, geminiWeeklyReset: nil, now: h.clock.now())

        let updated = try await h.usageService.refreshSlot(1, force: true)
        #expect(updated.usage?.gemini.fiveHour?.usedPct == 25)
        #expect(h.cli.isolatedProbeCount() == 1)

        // Live Keychain remains untouched (still holding the drifted credential).
        let liveRaw = try await h.keychain.read(service: h.vault.liveKeychainService, account: h.vault.liveKeychainAccount)
        let livePayload = try AntigravityCredentialPayload.decode(raw: try #require(liveRaw))
        #expect(livePayload.canonicalEmail == "b@ex.com")

        h.cli.setRunningPIDs([])
        await h.engine.runTickOnce(skipRefresh: true)
        #expect(try await h.vault.liveCredentialPayload()?.canonicalEmail == "b@ex.com")

        let entry = await h.store.entry(for: "a@ex.com")
        #expect(entry.lastError == nil)
        #expect(entry.retryAt == nil)
        #expect(entry.leaseOwner == nil)
        #expect(entry.quarantine == nil)
    }

    @Test("Quota exhaustion watchdog force-refreshes active slot, triggers once per signal, and blocks ping-pong to recently evicted slot")
    func quotaExhaustionWatchdogTriggersOnceAndSkipsWhenNoHealthyAlternative() async throws {
        let h = try await TestHarness(accounts: ["a@ex.com", "b@ex.com"])
        defer { h.cleanup() }

        let logDir = h.dir.appendingPathComponent(".gemini/antigravity-cli/log", isDirectory: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logURL = logDir.appendingPathComponent("cli-watchdog.log")

        let t0 = h.clock.now()
        await h.seedUsage(email: "a@ex.com", usage: makeUsage(gemini5hUsed: 50, geminiWeeklyUsed: 20, geminiWeeklyReset: nil, now: t0))
        await h.seedUsage(email: "b@ex.com", usage: makeUsage(gemini5hUsed: 10, geminiWeeklyUsed: 10, geminiWeeklyReset: nil, now: t0))
        h.cli.probeUsage = makeUsage(gemini5hUsed: 100, geminiWeeklyUsed: 20, geminiWeeklyReset: nil, now: t0)

        h.cli.setRunningPIDs([9001])
        await h.herdr.setInspection(AntigravityHerdrInspection(available: true, panes: [
            AntigravityHerdrPane(paneID: "w1:p1", conversationID: "conv-429", pid: 9001, status: "working")
        ]))
        await h.herdr.setPostResumeEmail("b@ex.com")

        // Write a recent RESOURCE_EXHAUSTED 429 line in local glog format.
        func glogStamp(_ date: Date) -> String {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = .current
            let c = cal.dateComponents([.month, .day, .hour, .minute, .second], from: date)
            return String(format: "E%02d%02d %02d:%02d:%02d.000000", c.month!, c.day!, c.hour!, c.minute!, c.second!)
        }

        h.clock.advance(by: 5)
        let firstSignalTime = h.clock.now()
        let firstLine = "\(glogStamp(firstSignalTime)) 9001 client.go:42] RESOURCE_EXHAUSTED: code 429\n"
        try Data(firstLine.utf8).write(to: logURL)
        try FileManager.default.setAttributes([.modificationDate: firstSignalTime], ofItemAtPath: logURL.path)

        let firstOutcome = await h.engine.checkQuotaExhaustionWatchdog(now: firstSignalTime)
        if case .switched(let res) = firstOutcome {
            #expect(res.switchResult.toSlot == 2)
            #expect(res.source == .automatic(trigger: "quota-exhausted"))
        } else {
            Issue.record("Expected emergency watchdog switch to slot 2, got \(String(describing: firstOutcome))")
        }
        #expect(h.cli.liveProbeCount() == 1)
        #expect((await h.herdr.recordedStopCalls()).first?.allowInterruptWorking == true)
        #expect((await h.herdr.recordedSubmittedPrompts()).count == 1)

        // Calling again with the same signal timestamp (even if file mtime advances) must NOT re-trigger.
        h.cli.setRunningPIDs([9002])
        h.clock.advance(by: 2)
        try FileManager.default.setAttributes([.modificationDate: h.clock.now()], ofItemAtPath: logURL.path)
        let duplicateOutcome = await h.engine.checkQuotaExhaustionWatchdog(now: h.clock.now())
        #expect(duplicateOutcome == nil)
        #expect((await h.herdr.recordedStopCalls()).count == 1)

        // Even if recently evicted slot 1 still shows healthy cached headroom (20% used),
        // watchdog must exclude it within the eviction window to prevent 1 -> 2 -> 1 -> 2 ping-pong.
        h.clock.advance(by: 10)
        let secondSignalTime = h.clock.now()
        await h.seedUsage(email: "a@ex.com", usage: makeUsage(gemini5hUsed: 20, geminiWeeklyUsed: 20, geminiWeeklyReset: nil, now: secondSignalTime))
        await h.herdr.setInspection(AntigravityHerdrInspection(available: true, panes: [
            AntigravityHerdrPane(paneID: "w1:p1", conversationID: "conv-429", pid: 9002, status: "working")
        ]))
        let secondLine = firstLine + "\(glogStamp(secondSignalTime)) 9002 client.go:42] RESOURCE_EXHAUSTED: quota exceeded\n"
        try Data(secondLine.utf8).write(to: logURL)
        try FileManager.default.setAttributes([.modificationDate: secondSignalTime], ofItemAtPath: logURL.path)

        let noCandidateOutcome = await h.engine.checkQuotaExhaustionWatchdog(now: secondSignalTime)
        #expect(noCandidateOutcome == .noChange(reason: "no-healthy-alternative"))
        #expect(h.cli.liveProbeCount() == 2)
        #expect((try await h.vault.loadState()).activeAccountNumber == 2)
        #expect((await h.herdr.recordedStopCalls()).count == 1)
    }

    @Test("Watchdog retries the same 429 signal after a transient active usage refresh failure")
    func watchdogRetriesAfterUsageRefreshFailure() async throws {
        let h = try await TestHarness(accounts: ["a@ex.com", "b@ex.com"])
        defer { h.cleanup() }
        let logDir = h.dir.appendingPathComponent(".gemini/antigravity-cli/log", isDirectory: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logURL = logDir.appendingPathComponent("cli-retry.log")

        let t0 = h.clock.now()
        await h.seedUsage(email: "a@ex.com", usage: makeUsage(gemini5hUsed: 50, geminiWeeklyUsed: 20, geminiWeeklyReset: nil, now: t0))
        await h.seedUsage(email: "b@ex.com", usage: makeUsage(gemini5hUsed: 10, geminiWeeklyUsed: 10, geminiWeeklyReset: nil, now: t0))
        h.cli.setRunningPIDs([9100])
        h.cli.probeError = AntigravityError.cliTimeout(seconds: 5)
        await h.herdr.setInspection(.init(available: true, panes: [
            AntigravityHerdrPane(paneID: "w1:p1", conversationID: "conv-retry", pid: 9100, status: "working")
        ]))
        await h.herdr.setPostResumeEmail("b@ex.com")

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        h.clock.advance(by: 5)
        let signalTime = h.clock.now()
        let c = cal.dateComponents([.month, .day, .hour, .minute, .second], from: signalTime)
        let line = String(format: "E%02d%02d %02d:%02d:%02d.000000 9100 client.go:1] RESOURCE_EXHAUSTED: code 429\n",
                          c.month!, c.day!, c.hour!, c.minute!, c.second!)
        try Data(line.utf8).write(to: logURL)
        try FileManager.default.setAttributes([.modificationDate: signalTime], ofItemAtPath: logURL.path)

        #expect(await h.engine.checkQuotaExhaustionWatchdog(now: signalTime) == nil)

        h.cli.probeError = nil
        h.cli.probeUsage = makeUsage(gemini5hUsed: 100, geminiWeeklyUsed: 20, geminiWeeklyReset: nil, now: signalTime)
        h.clock.advance(by: 12)
        let retryOutcome = await h.engine.checkQuotaExhaustionWatchdog(now: h.clock.now())
        guard case .switched(let res) = retryOutcome else {
            Issue.record("Expected retry switch to slot 2, got \(String(describing: retryOutcome))")
            return
        }
        #expect(res.switchResult.toSlot == 2)
    }

    @Test("Emits allExhausted even when a third slot is disabled")
    func allExhaustedIgnoresDisabledSlot() async throws {
        let h = try await TestHarness(accounts: ["a@ex.com", "b@ex.com", "c@ex.com"])
        defer { h.cleanup() }
        try await h.vault.setDisabled(slot: 3, disabled: true)
        let now = h.clock.now()
        await h.seedUsage(email: "a@ex.com", usage: makeUsage(gemini5hUsed: 100, geminiWeeklyUsed: 20, geminiWeeklyReset: nil, now: now))
        await h.seedUsage(email: "b@ex.com", usage: makeUsage(gemini5hUsed: 100, geminiWeeklyUsed: 20, geminiWeeklyReset: nil, now: now))
        await h.seedUsage(email: "c@ex.com", usage: makeUsage(gemini5hUsed: 10, geminiWeeklyUsed: 10, geminiWeeklyReset: nil, now: now))

        let events = await h.engine.runTickOnce(skipRefresh: true)
        #expect(events.contains {
            if case .allExhausted = $0 { return true }
            return false
        })
    }

    @Test("Watchdog preserves retry backoff when newer 429 entries arrive during defer window")
    func watchdogKeepsRetryBackoffAcrossNewer429Lines() async throws {
        let h = try await TestHarness(accounts: ["a@ex.com", "b@ex.com"])
        defer { h.cleanup() }
        let logDir = h.dir.appendingPathComponent(".gemini/antigravity-cli/log", isDirectory: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logURL = logDir.appendingPathComponent("cli-backoff.log")

        let t0 = h.clock.now()
        await h.seedUsage(email: "a@ex.com", usage: makeUsage(gemini5hUsed: 50, geminiWeeklyUsed: 20, geminiWeeklyReset: nil, now: t0))
        await h.seedUsage(email: "b@ex.com", usage: makeUsage(gemini5hUsed: 10, geminiWeeklyUsed: 10, geminiWeeklyReset: nil, now: t0))
        h.cli.setRunningPIDs([9200])
        h.cli.probeError = AntigravityError.cliTimeout(seconds: 5)

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        func write429(at date: Date) throws {
            let c = cal.dateComponents([.month, .day, .hour, .minute, .second], from: date)
            let line = String(format: "E%02d%02d %02d:%02d:%02d.000000 9200 client.go:1] RESOURCE_EXHAUSTED: code 429\n",
                              c.month!, c.day!, c.hour!, c.minute!, c.second!)
            try Data(line.utf8).write(to: logURL)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: logURL.path)
        }

        h.clock.advance(by: 5)
        try write429(at: h.clock.now())
        #expect(await h.engine.checkQuotaExhaustionWatchdog(now: h.clock.now()) == nil)
        #expect(h.cli.liveProbeCount() == 1)

        // A newer 429 log entry 2s later must not bypass the 10s defer window.
        h.clock.advance(by: 2)
        try write429(at: h.clock.now())
        #expect(await h.engine.checkQuotaExhaustionWatchdog(now: h.clock.now()) == nil)
        #expect(h.cli.liveProbeCount() == 1)

        // Exponential backoff after retry window expires: next retry must wait 20s, not 10s.
        h.clock.advance(by: 10)
        try write429(at: h.clock.now())
        #expect(await h.engine.checkQuotaExhaustionWatchdog(now: h.clock.now()) == nil)
        #expect(h.cli.liveProbeCount() == 2)

        h.clock.advance(by: 12)
        try write429(at: h.clock.now())
        #expect(await h.engine.checkQuotaExhaustionWatchdog(now: h.clock.now()) == nil)
        #expect(h.cli.liveProbeCount() == 2)
    }

    @Test("Newer 429 entries do not reset watchdog unconfirmed counter")
    func watchdogConsumesRepeatedUnconfirmedNewer429s() async throws {
        let h = try await TestHarness(accounts: ["a@ex.com", "b@ex.com"])
        defer { h.cleanup() }
        let logDir = h.dir.appendingPathComponent(".gemini/antigravity-cli/log", isDirectory: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logURL = logDir.appendingPathComponent("cli-unconf.log")

        let t0 = h.clock.now()
        await h.seedUsage(email: "a@ex.com", usage: makeUsage(gemini5hUsed: 20, geminiWeeklyUsed: 20, geminiWeeklyReset: nil, now: t0))
        await h.seedUsage(email: "b@ex.com", usage: makeUsage(gemini5hUsed: 10, geminiWeeklyUsed: 10, geminiWeeklyReset: nil, now: t0))
        h.cli.setRunningPIDs([9300])
        h.cli.probeUsage = makeUsage(gemini5hUsed: 20, geminiWeeklyUsed: 20, geminiWeeklyReset: nil, now: t0)

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        func write429(at date: Date) throws {
            let c = cal.dateComponents([.month, .day, .hour, .minute, .second], from: date)
            let line = String(format: "E%02d%02d %02d:%02d:%02d.000000 9300 client.go:1] RESOURCE_EXHAUSTED: code 429\n",
                              c.month!, c.day!, c.hour!, c.minute!, c.second!)
            try Data(line.utf8).write(to: logURL)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: logURL.path)
        }

        h.clock.advance(by: 5)
        try write429(at: h.clock.now())
        #expect(await h.engine.checkQuotaExhaustionWatchdog(now: h.clock.now()) == nil)
        #expect(h.cli.liveProbeCount() == 1)

        // Newer 429 after 15s defer still counts as the 2nd unconfirmed check and consumes the signal.
        h.clock.advance(by: 16)
        try write429(at: h.clock.now())
        #expect(await h.engine.checkQuotaExhaustionWatchdog(now: h.clock.now()) == nil)
        #expect(h.cli.liveProbeCount() == 2)

        // Same signal is now consumed; advancing time must not probe again.
        h.clock.advance(by: 60)
        #expect(await h.engine.checkQuotaExhaustionWatchdog(now: h.clock.now()) == nil)
        #expect(h.cli.liveProbeCount() == 2)
    }

    @Test func sessionASwitchLeftFollowsWithAutomaticSwitchingOff() async throws {
        let h = try await TestHarness(accounts: ["a@ex.com", "b@ex.com"])
        defer { h.cleanup() }
        try await h.vault.setDisabled(slot: 2, disabled: true)
        await h.engine.stop()
        var pane = AntigravityHerdrPane(paneID: "p1", conversationID: "work", status: "blocked",
                                        hasPendingInput: true, accountEmail: "a@ex.com")
        await h.herdr.setInspection(.init(available: true, panes: [pane]))
        await h.herdr.setPostResumeEmail("b@ex.com")
        _ = await h.engine.switchManually(toSlot: 2, expectedEmail: nil)
        pane.status = "idle"
        pane.hasPendingInput = false
        await h.herdr.setInspection(.init(available: true, panes: [pane]))
        h.clock.advance(by: 31)
        _ = await h.engine.reconcilePendingSwitch()
        #expect(await h.herdr.inspectAgyPanes().panes.first?.accountEmail == "b@ex.com")
    }

    @Test func otherSessionsStayWithAutomaticSwitchingOff() async throws {
        let h = try await TestHarness(accounts: ["a@ex.com", "b@ex.com"])
        defer { h.cleanup() }
        await h.herdr.setInspection(.init(available: true, panes: [
            AntigravityHerdrPane(paneID: "p1", conversationID: "work", status: "working", accountEmail: "b@ex.com")
        ]))
        await h.engine.stop()
        h.clock.advance(by: 31)
        _ = await h.engine.reconcilePendingSwitch()
        #expect(await h.herdr.recordedStopCalls().isEmpty)
    }

    /// Two accounts whose limits no longer move, an engine with no window open, and ten quiet minutes.
    private func restingHarness() async throws -> (TestHarness, AntigravityAutoSwitchEngine) {
        let h = try await TestHarness(accounts: ["a@ex.com", "b@ex.com"])
        let now = h.clock.now()
        let usage = makeUsage(gemini5hUsed: 20, geminiWeeklyUsed: 20, geminiWeeklyReset: nil, now: now.addingTimeInterval(7200))
        h.cli.probeUsage = usage
        for (email, pace) in [("a@ex.com", 300.0), ("b@ex.com", 600.0)] {
            await h.store.recordSuccess(email: email, usage: AntigravityUsage(gemini: usage.gemini, fetchedAt: now),
                                        nextPollAt: now.addingTimeInterval(pace), pollIntervalSeconds: pace, fingerprint: nil, now: now)
        }
        let engine = AntigravityAutoSwitchEngine(
            vault: h.vault, usageService: h.usageService, cli: h.cli, herdrRestarter: h.herdr,
            detectExhaustion: { _, _ in nil }, limitsShown: { false }, now: { h.clock.now() }
        )
        for _ in 0..<11 {
            h.clock.advance(by: 60)
            await engine.runTickOnce()
        }
        #expect(h.cli.liveProbeCount() == 0)
        return (h, engine)
    }

    @Test func atRestEachAccountIsReadEveryHalfHour() async throws {
        let (h, engine) = try await restingHarness()
        defer { h.cleanup() }
        for _ in 0..<54 {
            let read = h.cli.liveProbeCount()
            h.clock.advance(by: 60)
            await engine.runTickOnce()
            #expect(h.cli.liveProbeCount() - read <= 1, "Accounts at rest are read one at a time")
        }
        #expect(h.cli.liveProbeCount() == 4)
    }

    /// The target's reading waits for its turn at rest; a switch doesn't.
    @Test func atRestASpentTargetIsFoundBeforeTheSwitch() async throws {
        let (h, engine) = try await restingHarness()
        defer { h.cleanup() }
        h.cli.probeUsage = makeUsage(gemini5hUsed: 100, geminiWeeklyUsed: 20, geminiWeeklyReset: nil, now: h.clock.now())
        for _ in 0..<5 where h.cli.liveProbeCount() == 0 {
            h.clock.advance(by: 60)
            await engine.runTickOnce()
        }
        #expect(h.cli.liveProbeCount() == 2)
        #expect(try await h.vault.loadState().activeAccountNumber == 1)
    }

    @Test func aSessionEndsTheRest() async throws {
        let (h, engine) = try await restingHarness()
        defer { h.cleanup() }
        h.cli.setRunningPIDs([42])
        await engine.runTickOnce()
        #expect(h.cli.liveProbeCount() == 2)
    }

    @Test func aSpentTargetIsFoundBeforeTheSwitch() async throws {
        let h = try await TestHarness(accounts: ["a@ex.com", "b@ex.com"])
        defer { h.cleanup() }
        await h.seedUsage(email: "b@ex.com", usage: makeUsage(gemini5hUsed: 10, geminiWeeklyUsed: 10, geminiWeeklyReset: nil, now: h.clock.now()))
        h.clock.advance(by: 200)
        await h.seedUsage(email: "a@ex.com", usage: makeUsage(gemini5hUsed: 100, geminiWeeklyUsed: 10, geminiWeeklyReset: nil, now: h.clock.now()))
        h.cli.probeUsage = makeUsage(gemini5hUsed: 100, geminiWeeklyUsed: 10, geminiWeeklyReset: nil, now: h.clock.now())
        await h.engine.runTickOnce()
        #expect(h.cli.liveProbeCount() == 1)
        #expect(try await h.vault.loadState().activeAccountNumber == 1)
    }

    @Test func theWatchdogFindsASpentTargetBeforeTheSwitch() async throws {
        let h = try await TestHarness(accounts: ["a@ex.com", "b@ex.com"])
        defer { h.cleanup() }
        let engine = AntigravityAutoSwitchEngine(
            vault: h.vault, usageService: h.usageService, cli: h.cli, herdrRestarter: h.herdr,
            detectExhaustion: { _, now in .init(logFile: "cli.log", reason: "429", detectedAt: now) },
            now: { h.clock.now() }
        )
        await h.seedUsage(email: "b@ex.com", usage: makeUsage(gemini5hUsed: 10, geminiWeeklyUsed: 10, geminiWeeklyReset: nil, now: h.clock.now()))
        h.clock.advance(by: 200)
        h.cli.setRunningPIDs([42])
        h.cli.probeUsage = makeUsage(gemini5hUsed: 100, geminiWeeklyUsed: 10, geminiWeeklyReset: nil, now: h.clock.now())
        #expect(await engine.checkQuotaExhaustionWatchdog() == .noChange(reason: "no-healthy-alternative"))
        #expect(try await h.vault.loadState().activeAccountNumber == 1)
    }

    @Test func aTargetThatCannotBeReadIsTriedOncePerTick() async throws {
        let h = try await TestHarness(accounts: ["a@ex.com", "b@ex.com"])
        defer { h.cleanup() }
        await h.seedUsage(email: "b@ex.com", usage: makeUsage(gemini5hUsed: 10, geminiWeeklyUsed: 10, geminiWeeklyReset: nil, now: h.clock.now()))
        h.clock.advance(by: 200)
        await h.seedUsage(email: "a@ex.com", usage: makeUsage(gemini5hUsed: 95, geminiWeeklyUsed: 10, geminiWeeklyReset: nil, now: h.clock.now()))
        h.cli.probeError = AntigravityError.cliTimeout(seconds: 5)
        // The third look comes when the two minutes after a failed reading are over.
        for tries in [1, 1, 2] {
            await h.engine.runTickOnce()
            #expect(h.cli.liveProbeCount() == tries)
            h.clock.advance(by: 60)
        }
        #expect(try await h.vault.loadState().activeAccountNumber == 1)
    }

    @Test func oneFailedReadingAtRestIsNoFailover() async throws {
        let (h, engine) = try await restingHarness()
        defer { h.cleanup() }
        // The kept readings are too old to count, as after a sleep.
        h.clock.advance(by: 3600)
        h.cli.isolatedUsage = h.cli.probeUsage
        h.cli.probeError = AntigravityError.cliTimeout(seconds: 5)
        await engine.runTickOnce()
        h.cli.probeError = nil
        for _ in 0..<2 {
            h.clock.advance(by: 60)
            await engine.runTickOnce()
        }
        #expect(try await h.vault.loadState().activeAccountNumber == 1)
    }

    @Test func anActiveAccountThatCannotBeReadIsNotLeftOnItsOldReading() async throws {
        let h = try await TestHarness(accounts: ["a@ex.com", "b@ex.com"])
        defer { h.cleanup() }
        await h.seedUsage(email: "a@ex.com", usage: makeUsage(gemini5hUsed: 95, geminiWeeklyUsed: 10, geminiWeeklyReset: nil, now: h.clock.now()))
        h.clock.advance(by: 200)
        await h.seedUsage(email: "b@ex.com", usage: makeUsage(gemini5hUsed: 10, geminiWeeklyUsed: 10, geminiWeeklyReset: nil, now: h.clock.now()))
        h.cli.probeError = AntigravityError.cliTimeout(seconds: 5)
        for _ in 0..<2 {
            await h.engine.runTickOnce()
            h.clock.advance(by: 60)
        }
        #expect(try await h.vault.loadState().activeAccountNumber == 1)
    }

    @Test func aTargetThatFailedEarlierStillTakesOverFromASpentAccount() async throws {
        let h = try await TestHarness(accounts: ["a@ex.com", "b@ex.com"])
        defer { h.cleanup() }
        await h.seedUsage(email: "b@ex.com", usage: makeUsage(gemini5hUsed: 10, geminiWeeklyUsed: 10, geminiWeeklyReset: nil, now: h.clock.now()))
        h.clock.advance(by: 200)
        h.cli.probeError = AntigravityError.cliTimeout(seconds: 5)
        for used in [95.0, 100.0] {
            #expect(try await h.vault.loadState().activeAccountNumber == 1)
            h.clock.advance(by: 60)
            await h.seedUsage(email: "a@ex.com", usage: makeUsage(gemini5hUsed: used, geminiWeeklyUsed: 10, geminiWeeklyReset: nil, now: h.clock.now()))
            await h.engine.runTickOnce()
        }
        #expect(h.cli.liveProbeCount() == 1)
        #expect(try await h.vault.loadState().activeAccountNumber == 2)
    }

    @Test func anOutageMovesNoSession() async throws {
        let h = try await TestHarness(accounts: ["a@ex.com", "b@ex.com"])
        defer { h.cleanup() }
        for email in ["a@ex.com", "b@ex.com"] {
            await h.seedUsage(email: email, usage: makeUsage(gemini5hUsed: 10, geminiWeeklyUsed: 10, geminiWeeklyReset: nil, now: h.clock.now()))
            if email == "a@ex.com" { h.clock.advance(by: 310) }
        }
        h.cli.probeError = AntigravityError.cliTimeout(seconds: 5)
        for _ in 0..<4 {
            await h.engine.runTickOnce()
            h.clock.advance(by: 60)
        }
        #expect(try await h.vault.loadState().activeAccountNumber == 1)
    }

    @Test func aSpentAccountLeavesOnTheLastTrustedReading() async throws {
        let h = try await TestHarness(accounts: ["a@ex.com", "b@ex.com"])
        defer { h.cleanup() }
        await h.seedUsage(email: "b@ex.com", usage: makeUsage(gemini5hUsed: 10, geminiWeeklyUsed: 10, geminiWeeklyReset: nil, now: h.clock.now()))
        h.clock.advance(by: 200)
        await h.seedUsage(email: "a@ex.com", usage: makeUsage(gemini5hUsed: 100, geminiWeeklyUsed: 10, geminiWeeklyReset: nil, now: h.clock.now()))
        h.cli.probeError = AntigravityError.cliTimeout(seconds: 5)
        await h.engine.runTickOnce()
        #expect(h.cli.liveProbeCount() == 1)
        #expect(try await h.vault.loadState().activeAccountNumber == 2)
    }

    @Test func theWatchdogTriesEachTargetOnceAndThenLeaves() async throws {
        let h = try await TestHarness(accounts: ["a@ex.com", "b@ex.com", "c@ex.com"])
        defer { h.cleanup() }
        let engine = AntigravityAutoSwitchEngine(
            vault: h.vault, usageService: h.usageService, cli: h.cli, herdrRestarter: h.herdr,
            detectExhaustion: { _, now in .init(logFile: "cli.log", reason: "429", detectedAt: now) },
            now: { h.clock.now() }
        )
        for (email, used) in [("b@ex.com", 10.0), ("c@ex.com", 20.0)] {
            await h.seedUsage(email: email, usage: makeUsage(gemini5hUsed: used, geminiWeeklyUsed: 10, geminiWeeklyReset: nil, now: h.clock.now()))
        }
        h.clock.advance(by: 200)
        h.cli.setRunningPIDs([42])
        await h.herdr.setInspection(.init(available: true, panes: [
            AntigravityHerdrPane(paneID: "w1:p1", conversationID: "conv-1", pid: 42, status: "working")
        ]))
        await h.herdr.setPostResumeEmail("b@ex.com")
        h.cli.probeUsage = makeUsage(gemini5hUsed: 100, geminiWeeklyUsed: 10, geminiWeeklyReset: nil, now: h.clock.now())
        h.cli.isolatedError = AntigravityError.cliTimeout(seconds: 5)
        _ = await engine.checkQuotaExhaustionWatchdog()
        #expect(h.cli.isolatedProbeCount() == 2)
        #expect(try await h.vault.loadState().activeAccountNumber == 2)
    }
}
