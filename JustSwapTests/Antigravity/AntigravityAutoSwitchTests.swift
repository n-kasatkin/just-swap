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

    func usageJSON() async throws -> AntigravityUsage {
        if let probeUsage { return probeUsage }
        throw AntigravityError.cliFailed(status: 1, message: "unexpected live probe in unit test")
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

    @Test func cooldownQuarantineAndDeferLiveProcessWithClock() async throws {
        var settings = AntigravitySettings.defaults
        settings.strategy = "best"
        settings.threshold = 90
        settings.cooldownSeconds = 300
        settings.liveProcessPolicy = .waitUntilClosed
        let h = try await TestHarness(accounts: ["a@ex.com", "b@ex.com", "c@ex.com"], settings: settings)
        defer { h.cleanup() }
        let now = h.clock.now()

        // Seed usage, then quarantine slot 2 so only slot 3 is eligible.
        await h.seedUsage(email: "a@ex.com", usage: makeUsage(gemini5hUsed: 95, geminiWeeklyUsed: 20, geminiWeeklyReset: now.addingTimeInterval(86400 * 5), now: now))
        await h.seedUsage(email: "b@ex.com", usage: makeUsage(gemini5hUsed: 0, geminiWeeklyUsed: 0, geminiWeeklyReset: now.addingTimeInterval(86400 * 5), now: now))
        await h.seedUsage(email: "c@ex.com", usage: makeUsage(gemini5hUsed: 10, geminiWeeklyUsed: 10, geminiWeeklyReset: now.addingTimeInterval(86400 * 5), now: now))
        await h.store.setQuarantine(email: "b@ex.com", reason: "invalid_grant", fingerprint: nil, now: now)

        // While an interactive `agy` process is running under `.deferSwitch`, switch is deferred.
        h.cli.setRunningPIDs([4242])
        let deferredEvents = await h.engine.runTickOnce(skipRefresh: true)
        #expect(deferredEvents.contains { if case .deferred(_, _, let pids) = $0 { return pids == [4242] }; return false })

        // Once agy exits, switches to slot 3 (skipping quarantined slot 2).
        h.cli.setRunningPIDs([])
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

    @Test func deferredAutomaticSwitchReconciledViaEngineUpdatesCooldownAndEmitsEvent() async throws {
        var settings = AntigravitySettings.defaults
        settings.strategy = "best"
        settings.threshold = 90
        settings.cooldownSeconds = 300
        settings.liveProcessPolicy = .waitUntilClosed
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

        // Defer while agy is running.
        h.cli.setRunningPIDs([5151])
        _ = await h.engine.runTickOnce(skipRefresh: true)
        #expect(await h.engine.currentState().lastSwitchAt == nil)

        // agy exits; reconcilePendingSwitch commits the deferred automatic switch.
        h.cli.setRunningPIDs([])
        h.clock.advance(by: 10)
        let outcome = await h.engine.reconcilePendingSwitch()
        if case .switched(let res) = outcome {
            #expect(res.switchResult.toSlot == 2)
            #expect(res.source == .automatic(trigger: "proactive"))
        } else {
            Issue.record("Expected deferred automatic switch to commit, got \(String(describing: outcome))")
        }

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

    @Test func deferredProbeOnDriftedActiveSlotDoesNotRecordFailure() async throws {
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

        do {
            _ = try await h.usageService.refreshSlot(1, force: true)
            Issue.record("Expected liveProcessDeferred")
        } catch AntigravityError.liveProcessDeferred(let pids) {
            #expect(pids == [7777])
        }

        let entry = await h.store.entry(for: "a@ex.com")
        #expect(entry.lastError == nil)
        #expect(entry.retryAt == nil)
        #expect(entry.leaseOwner == nil)
        #expect(entry.quarantine == nil)
    }
}
