import Foundation
import os
import Testing
@testable import JustSwapCore

private final class StubCoordinatorCLI: AntigravityCLIProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var pids: [Int32] = []
    private var clearPIDsAfterCalls: Int?

    func setPIDs(_ newPIDs: [Int32]) {
        lock.lock()
        pids = newPIDs
        clearPIDsAfterCalls = nil
        lock.unlock()
    }

    func setPIDs(_ newPIDs: [Int32], clearAfterPolls polls: Int) {
        lock.lock()
        pids = newPIDs
        clearPIDsAfterCalls = polls
        lock.unlock()
    }

    func usageJSON() async throws -> AntigravityUsage {
        throw AntigravityError.cliFailed(status: 1, message: "unexpected live probe")
    }

    func loginStatus() async throws -> String? { nil }
    func loginInteractive() async throws {}
    func startLoginNoBrowser() async throws -> AntigravityNoBrowserSession {
        AntigravityNoBrowserSession(authURL: nil, initialOutput: "", submitCode: { _ in "" }, cancel: {})
    }

    func runningAgyPIDs() -> [Int32] {
        lock.lock()
        defer { lock.unlock() }
        let current = pids
        if let remaining = clearPIDsAfterCalls {
            if remaining <= 1 {
                pids = []
                clearPIDsAfterCalls = nil
            } else {
                clearPIDsAfterCalls = remaining - 1
            }
        }
        return current
    }
}

actor MockHerdrRestarter: AntigravityHerdrRestarting {
    let onStop: @Sendable () -> Void
    init(onStop: @escaping @Sendable () -> Void) { self.onStop = onStop }
    private var inspection = AntigravityHerdrInspection(available: true, panes: [])
    private var uncertainExit: String?
    private var hideLaunch = false

    private var backgroundWork = false

    func setBackgroundWork(_ running: Bool) {
        backgroundWork = running
    }

    private var schedules: [AntigravitySchedule] = []

    func setSchedules(_ tasks: [AntigravitySchedule]) {
        schedules = tasks
    }

    func backgroundWork(in pane: AntigravityHerdrPane) -> (schedules: [AntigravitySchedule], blockReason: String?) {
        (schedules, backgroundWork ? "Command running" : nil)
    }

    func hasReplacement(for schedule: AntigravitySchedule) -> Bool {
        schedules.contains { $0.step > schedule.step && $0.prompt == schedule.prompt }
    }

    func setUncertainExit(_ paneID: String) {
        uncertainExit = paneID
    }

    func hideLaunchedPanes() {
        hideLaunch = true
    }
    private var postResumeConversation: String?

    func setPostResumeConversation(_ id: String) {
        postResumeConversation = id
    }

    private var postResumeEmail: String?
    private var postResumeShortName: String?
    private var failNextResume = false
    private var resumeCalls: [[String]] = []
    private var stopCalls: [(paneIDs: [String], allowInterruptWorking: Bool)] = []
    private var launchedPanes: [[AntigravityHerdrPane]] = []
    private var waitCalls: [(paneID: String, timeoutMs: Int)] = []
    private var submittedPrompts: [(paneID: String, text: String)] = []
    private var pauseNextResume = false
    private var resumeStarted = false
    private var resumeStartedWaiter: CheckedContinuation<Void, Never>?
    private var resumeReleaseWaiter: CheckedContinuation<Void, Never>?
    private var pauseNextInspect = false
    private var inspectStarted = false
    private var inspectStartedWaiter: CheckedContinuation<Void, Never>?
    private var inspectReleaseWaiter: CheckedContinuation<Void, Never>?

    func setInspection(_ next: AntigravityHerdrInspection) {
        inspection = next
    }

    func setPostResumeEmail(_ email: String?) {
        postResumeEmail = email
    }

    func setPostResumeShortName(_ shortName: String?) {
        postResumeShortName = shortName
    }

    func setFailNextResume(_ fail: Bool) {
        failNextResume = fail
    }

    func setPauseNextResume(_ pause: Bool) {
        pauseNextResume = pause
        resumeStarted = false
    }

    func waitUntilResumeStarted() async {
        if resumeStarted { return }
        await withCheckedContinuation { cont in
            resumeStartedWaiter = cont
        }
    }

    func releaseResume() {
        resumeReleaseWaiter?.resume()
        resumeReleaseWaiter = nil
    }

    func setPauseNextInspect(_ pause: Bool) {
        pauseNextInspect = pause
        inspectStarted = false
    }

    func waitUntilInspectStarted() async {
        if inspectStarted { return }
        await withCheckedContinuation { cont in
            inspectStartedWaiter = cont
        }
    }

    func releaseInspect() {
        inspectReleaseWaiter?.resume()
        inspectReleaseWaiter = nil
    }

    func recordedResumePaneIDs() -> [[String]] {
        resumeCalls
    }

    func recordedStopCalls() -> [(paneIDs: [String], allowInterruptWorking: Bool)] {
        stopCalls
    }

    func recordedLaunchedPanes() -> [[AntigravityHerdrPane]] {
        launchedPanes
    }

    func recordedWaitCalls() -> [(paneID: String, timeoutMs: Int)] {
        waitCalls
    }

    func recordedSubmittedPrompts() -> [(paneID: String, text: String)] {
        submittedPrompts
    }

    func inspectAgyPanes() async -> AntigravityHerdrInspection {
        if pauseNextInspect {
            pauseNextInspect = false
            inspectStarted = true
            inspectStartedWaiter?.resume()
            inspectStartedWaiter = nil
            await withCheckedContinuation { cont in
                inspectReleaseWaiter = cont
            }
        }
        return inspection
    }

    func stopAgyPanes(_ panes: [AntigravityHerdrPane]) async -> AntigravityHerdrRestartResult {
        await stopAgyPanes(panes, allowInterruptWorking: false)
    }

    func stopAgyPanes(_ panes: [AntigravityHerdrPane], allowInterruptWorking: Bool) async -> AntigravityHerdrRestartResult {
        stopCalls.append((panes.map(\.paneID), allowInterruptWorking))
        inspection.panes.removeAll { $0.paneID != uncertainExit }
        onStop()
        return AntigravityHerdrRestartResult(
            restartedPanes: panes.filter { $0.paneID != uncertainExit },
            failedPanes: inspection.panes.map { .init(pane: $0, reason: "Exit unconfirmed") }
        )
    }

    func launchAgyPanes(_ panes: [AntigravityHerdrPane]) async -> AntigravityHerdrRestartResult {
        launchedPanes.append(panes)
        let normalized = panes.map { pane -> AntigravityHerdrPane in
            var copy = pane
            copy.status = "idle"
            copy.hasPendingInput = false
            return copy
        }
        return await resumeAgyPanes(normalized)
    }

    func waitForAgentReady(paneID: String, timeoutMs: Int) async -> Bool {
        waitCalls.append((paneID, timeoutMs))
        return true
    }

    func submitPrompt(paneID: String, text: String) async throws {
        submittedPrompts.append((paneID, text))
    }

    func resumeAgyPanes(_ panes: [AntigravityHerdrPane]) async -> AntigravityHerdrRestartResult {
        let shouldFail = failNextResume
        let verifiedEmail = postResumeEmail
        let verifiedShortName = postResumeShortName
        resumeCalls.append(panes.map(\.paneID))

        if pauseNextResume {
            pauseNextResume = false
            resumeStarted = true
            resumeStartedWaiter?.resume()
            resumeStartedWaiter = nil
            await withCheckedContinuation { cont in
                resumeReleaseWaiter = cont
            }
        }

        var restarted: [AntigravityHerdrPane] = []
        var failed: [AntigravityHerdrPaneFailure] = []
        var blocked: [AntigravityHerdrPaneFailure] = []
        var warnings: [String] = []

        for pane in panes {
            if let reason = pane.blockReason {
                blocked.append(AntigravityHerdrPaneFailure(pane: pane, reason: reason))
                warnings.append(reason)
                continue
            }
            if shouldFail {
                let msg = "Failed to resume \(pane.paneID)"
                failed.append(AntigravityHerdrPaneFailure(pane: pane, reason: msg))
                warnings.append(msg)
                continue
            }
            var updated = pane
            updated.conversationID = postResumeConversation ?? pane.conversationID
            updated.accountEmail = verifiedEmail
            updated.accountShortName = verifiedShortName
            restarted.append(updated)
        }

        inspection.panes.removeAll { existing in restarted.contains { $0.paneID == existing.paneID } }
        if !hideLaunch { inspection.panes.append(contentsOf: restarted) }

        return AntigravityHerdrRestartResult(
            restartedPanes: restarted,
            failedPanes: failed,
            blockedPanes: blocked,
            warnings: warnings
        )
    }
}

private struct CoordinatorHarness {
    let dir: URL
    let keychain: InMemoryAntigravityKeychain
    let cli: StubCoordinatorCLI
    let herdr: MockHerdrRestarter
    let vault: AntigravityVault
    let coordinator: AntigravitySwitchCoordinator
    let clock: OSAllocatedUnfairLock<Date>

    init(
        accounts: [String] = ["a@ex.com", "b@ex.com", "c@ex.com"],
        settings: AntigravitySettings = .defaults,
        inFlightSubagents: (@Sendable (String) -> [AntigravityInFlightSubagent])? = nil,
        onStop: (@Sendable (StubCoordinatorCLI) -> Void)? = nil
    ) async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agy-coord-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let keychain = InMemoryAntigravityKeychain()
        let cli = StubCoordinatorCLI()
        let herdr = MockHerdrRestarter {
            if let onStop {
                onStop(cli)
            } else {
                cli.setPIDs([])
            }
        }
        let fixedNow = AntigravityISO8601.parse("2026-12-15T12:00:00Z")!
        let clock = OSAllocatedUnfairLock(initialState: fixedNow)
        self.clock = clock
        let vault = AntigravityVault(directory: dir, keychain: keychain, homeDirectory: dir, now: { fixedNow })

        for (idx, email) in accounts.enumerated() {
            let cred = AntigravityCredentialPayload(
                token: .init(accessToken: "acc-\(idx)", refreshToken: "ref-\(idx)"),
                idTokenEmail: email
            )
            try await keychain.write(service: vault.liveKeychainService, account: vault.liveKeychainAccount, value: cred.encodedForKeychain())
            _ = try await vault.addCurrent()
        }
        if !accounts.isEmpty {
            _ = try await vault.switchTo(slot: 1, recordHistory: false)
        }
        try await vault.saveSettings(settings)

        self.dir = dir
        self.keychain = keychain
        self.cli = cli
        self.herdr = herdr
        self.vault = vault
        self.coordinator = AntigravitySwitchCoordinator(
            vault: vault,
            cli: cli,
            herdrRestarter: herdr,
            inFlightSubagents: inFlightSubagents,
            exitGraceAttempts: 5,
            exitGraceInterval: .milliseconds(1),
            now: { clock.withLock { $0 } }
        )
    }

    func freshCoordinator(herdr: MockHerdrRestarter? = nil) -> AntigravitySwitchCoordinator {
        AntigravitySwitchCoordinator(
            vault: vault, cli: cli, herdrRestarter: herdr ?? self.herdr,
            exitGraceInterval: .zero, now: { [clock] in clock.withLock { $0 } }
        )
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: dir)
    }
}

@Suite("Antigravity switch coordinator & policy migration")
struct AntigravitySwitchCoordinatorTests {
    @Test func quotaSwitchRestoresTimerAndRemainingCronTicksAcrossRestart() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        let start = h.clock.withLock { $0 }
        let pane = AntigravityHerdrPane(paneID: "p1", conversationID: "work", status: "working")
        await h.herdr.setInspection(.init(available: true, panes: [pane]))
        await h.herdr.setPostResumeEmail("b@ex.com")
        await h.herdr.setSchedules([
            .init(conversationID: "work", step: 10, startedAt: start.addingTimeInterval(-90),
                  cron: nil, durationSeconds: 100, remainingIterations: nil, prompt: "Check download"),
            .init(conversationID: "work", step: 20, startedAt: start,
                  cron: "* * * * *", durationSeconds: nil, remainingIterations: 2, prompt: "Check build")
        ])
        await h.coordinator.requestSwitch(toSlot: 2, source: .automatic(trigger: "at-limit"), emergencyQuotaInterrupt: true)
        #expect(try await h.vault.liveCredentialPayload()?.canonicalEmail == "b@ex.com")
        let restored = h.freshCoordinator()
        await restored.reconcileOnStartup(automaticEnabled: false)
        h.clock.withLock { $0.addTimeInterval(9) }
        await restored.deliverDueTimers()
        #expect(await h.herdr.recordedSubmittedPrompts().map(\.text) == ["Continue"])
        h.clock.withLock { $0.addTimeInterval(1) }
        await restored.deliverDueTimers()
        #expect(await h.herdr.recordedSubmittedPrompts().last?.text.hasSuffix("Check download") == true)
        for offset in [60, 120, 180] {
            h.clock.withLock { $0 = start.addingTimeInterval(Double(offset)) }
            await restored.deliverDueTimers()
        }
        await h.herdr.setPostResumeEmail("c@ex.com")
        await restored.requestSwitch(toSlot: 3, source: .manual)
        h.clock.withLock { $0.addTimeInterval(60) }
        await restored.deliverDueTimers()
        let prompts = await h.herdr.recordedSubmittedPrompts()
        #expect(prompts.count == 5)
        #expect(prompts.last?.text == "Continue")
        #expect(prompts.dropLast().suffix(2).allSatisfy { $0.paneID == "p1" && $0.text.hasSuffix("Check build") })
    }

    @Test func longTurnDoesNotStarveOtherDueTimers() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        let start = h.clock.withLock { $0 }
        let pane = AntigravityHerdrPane(paneID: "p1", conversationID: "work", status: "idle")
        await h.herdr.setInspection(.init(available: true, panes: [pane]))
        await h.herdr.setPostResumeEmail("b@ex.com")
        await h.herdr.setSchedules([
            .init(conversationID: "work", step: 10, startedAt: start, cron: "* * * * *",
                  durationSeconds: nil, remainingIterations: nil, prompt: "Check queue"),
            .init(conversationID: "work", step: 20, startedAt: start, cron: nil,
                  durationSeconds: 75, remainingIterations: nil, prompt: "Check download")
        ])
        await h.coordinator.requestSwitch(toSlot: 2, source: .manual)
        h.clock.withLock { $0.addTimeInterval(60) }
        await h.coordinator.deliverDueTimers()
        #expect(await h.herdr.recordedSubmittedPrompts().last?.text.hasSuffix("Check queue") == true)
        h.clock.withLock { $0.addTimeInterval(65) }
        await h.coordinator.deliverDueTimers()
        #expect(await h.herdr.recordedSubmittedPrompts().last?.text.hasSuffix("Check download") == true)
    }

    @Test func restoredTimerNeverTargetsReusedPaneOrDuplicatesNativeReplacement() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        var pane = AntigravityHerdrPane(paneID: "p1", conversationID: "work", status: "idle")
        let start = h.clock.withLock { $0 }
        func timer(_ step: Int) -> AntigravitySchedule {
            .init(conversationID: "work", step: step, startedAt: start, cron: nil,
                  durationSeconds: 60, remainingIterations: nil, prompt: "Check download")
        }
        await h.herdr.setSchedules([timer(10)])
        await h.herdr.setInspection(.init(available: true, panes: [pane]))
        await h.herdr.setPostResumeEmail("b@ex.com")
        await h.coordinator.requestSwitch(toSlot: 2, source: .manual)
        h.clock.withLock { $0.addTimeInterval(60) }
        pane.accountEmail = "b@ex.com"
        pane.conversationID = "another"
        await h.herdr.setInspection(.init(available: true, panes: [pane]))
        await h.coordinator.deliverDueTimers()
        pane.conversationID = "work"
        await h.herdr.setSchedules([timer(11)])
        await h.herdr.setInspection(.init(available: true, panes: [pane]))
        await h.coordinator.deliverDueTimers()
        #expect(await h.herdr.recordedSubmittedPrompts().map(\.text) == ["Continue"])
    }

    @Test func addedAccountWaitsForBackgroundWorkAndContinuesAfterSwitch() async throws {
        let h = try await CoordinatorHarness(accounts: ["a@ex.com"])
        defer { h.cleanup() }
        let pane = AntigravityHerdrPane(paneID: "p1", conversationID: "work", status: "idle", accountEmail: "a@ex.com")
        await h.herdr.setInspection(.init(available: true, panes: [pane]))
        await h.herdr.setBackgroundWork(true)
        let next = AntigravityCredentialPayload(
            token: .init(accessToken: "new", refreshToken: "new"), idTokenEmail: "b@ex.com"
        )
        let captured = try await h.vault.captureLoggedInAccount(restorePrevious: true) {
            try await h.keychain.write(
                service: h.vault.liveKeychainService, account: h.vault.liveKeychainAccount, value: next.encodedForKeychain()
            )
        }
        await h.coordinator.requestSwitch(toSlot: captured.number, source: .manual, expectedEmail: captured.email)
        #expect(try await h.vault.liveCredentialPayload()?.canonicalEmail == "a@ex.com")
        #expect(await h.herdr.inspectAgyPanes().panes == [pane])
        #expect(await h.coordinator.currentState().pendingSwitch?.targetEmail == "b@ex.com")

        await h.herdr.setBackgroundWork(false)
        await h.herdr.setPostResumeEmail("b@ex.com")
        await h.coordinator.reconcileAndProcessPending()
        #expect(try await h.vault.liveCredentialPayload()?.canonicalEmail == "b@ex.com")
        #expect(await h.coordinator.currentState().sessions.first?.verifiedSlot == captured.number)
        #expect(await h.herdr.recordedSubmittedPrompts().map(\.text) == ["Continue"])
    }

    @Test func pendingManualSwitchSurvivesRestartUntilIdle() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        var pane = AntigravityHerdrPane(paneID: "p1", conversationID: "original", status: "running")
        await h.herdr.setInspection(.init(available: true, panes: [pane]))
        await h.coordinator.requestSwitch(toSlot: 3, source: .manual)

        let restarted = h.freshCoordinator()
        let startup = await restarted.reconcileOnStartup(automaticEnabled: false)
        #expect(startup.pendingSwitch?.source == .manual)
        #expect(startup.pendingSwitch?.targetEmail == "c@ex.com")
        await restarted.reconcileAndProcessPending()
        #expect((try await h.vault.loadState()).activeAccountNumber == 1)

        pane.status = "idle"
        await h.herdr.setInspection(.init(available: true, panes: [pane]))
        await h.herdr.setPostResumeEmail("c@ex.com")
        await restarted.reconcileAndProcessPending()
        #expect((try await h.vault.liveCredentialPayload())?.canonicalEmail == "c@ex.com")
        let settled = await h.freshCoordinator().reconcileOnStartup()
        #expect(settled.pendingSwitch == nil)
        #expect(settled.sessions.first?.verifiedSlot == 3)
    }

    @Test func purgeClearsPendingSwitchWithoutRecreatingJournal() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        let journal = h.vault.switchJournalURL.path
        h.cli.setPIDs([42])
        await h.coordinator.requestSwitch(toSlot: 2, source: .manual)
        try #require(await h.coordinator.currentState().pendingSwitch?.targetSlot == 2)
        try #require(FileManager.default.fileExists(atPath: journal))

        try await h.coordinator.purgeAll()
        h.cli.setPIDs([])
        await h.coordinator.reconcileAndProcessPending()
        #expect(await h.coordinator.currentState().pendingSwitch == nil)
        #expect(!FileManager.default.fileExists(atPath: journal))
    }

    @Test func interruptedStopRestoresConversationBeforeRetryingManualSwitch() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        let url = h.vault.switchJournalURL
        let snapshot = OSAllocatedUnfairLock<Data?>(initialState: nil)
        let interrupted = MockHerdrRestarter {
            snapshot.withLock { $0 = try? Data(contentsOf: url) }
        }
        let pane = AntigravityHerdrPane(paneID: "p1", conversationID: "original", pid: 42, status: "idle")
        await interrupted.setInspection(.init(available: true, panes: [pane]))
        h.cli.setPIDs([42])
        await h.freshCoordinator(herdr: interrupted).requestSwitch(toSlot: 2, source: .manual)

        // Restart from the journal captured during stop, with the old process gone.
        let journal = try #require(snapshot.withLock { $0 })
        try AntigravityAtomicIO.writePrivate(journal, to: url)
        h.cli.setPIDs([])
        await h.herdr.setPostResumeEmail("a@ex.com")
        let restarted = h.freshCoordinator()
        let restored = await restarted.reconcileOnStartup()
        #expect(restored.sessions.first?.conversationID == "original")
        #expect(restored.sessions.first?.verifiedSlot == 1)
        #expect(restored.pendingSwitch?.targetSlot == 2)

        await h.herdr.setPostResumeEmail("b@ex.com")
        await restarted.reconcileAndProcessPending()
        let settled = await restarted.currentState()
        #expect(settled.pendingSwitch == nil)
        #expect(settled.sessions.first?.verifiedSlot == 2)
        #expect((try await h.vault.liveCredentialPayload())?.canonicalEmail == "b@ex.com")
        #expect(h.vault.readSwitchHistory().count == 1)
    }

    @Test func failedLaunchAfterCommitRecoversOnceOnTargetAfterRestart() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        var pane = AntigravityHerdrPane(
            paneID: "p1", conversationID: "original", cwd: "/tmp/work", status: "idle",
            executionMode: "auto", extraArgs: ["--add-dir", "/tmp/work"], workspaceID: "w1", tabLabel: "Work"
        )
        await h.herdr.setInspection(.init(available: true, panes: [pane]))
        await h.herdr.setFailNextResume(true)
        await h.coordinator.requestSwitch(toSlot: 2, source: .manual)
        #expect((try await h.vault.loadState()).activeAccountNumber == 2)
        #expect(await h.herdr.inspectAgyPanes().panes.isEmpty)

        await h.herdr.setFailNextResume(false)
        await h.herdr.setPostResumeEmail("b@ex.com")
        let restarted = h.freshCoordinator()
        let startup = await restarted.reconcileOnStartup()
        #expect(startup.pendingSwitch == nil)
        #expect(startup.sessions.first?.state == .actionRequired)
        #expect(await h.herdr.inspectAgyPanes().panes.isEmpty)

        h.clock.withLock { $0.addTimeInterval(10) }
        let recovered = await restarted.refreshSessionState()
        pane.accountEmail = "b@ex.com"
        #expect(await h.herdr.inspectAgyPanes().panes == [pane])
        #expect(recovered.sessions.first?.verifiedSlot == 2)
        #expect(h.vault.readSwitchHistory().count == 1)

        // Closing a recovered pane must not bring it back on the next startup.
        await h.herdr.setInspection(.init(available: true))
        h.clock.withLock { $0.addTimeInterval(600) }
        #expect(await h.freshCoordinator().reconcileOnStartup().sessions.isEmpty)
    }

    @Test func wrongAccountAfterEmergencyRestartKeepsRecoveryWithoutContinuing() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        let pane = AntigravityHerdrPane(paneID: "p1", conversationID: "original", pid: 42, status: "working")
        h.cli.setPIDs([42])
        await h.herdr.setInspection(.init(available: true, panes: [pane]))
        await h.herdr.setPostResumeEmail("c@ex.com")
        await h.coordinator.requestSwitch(
            toSlot: 2, source: .automatic(trigger: "quota-exhausted"), emergencyQuotaInterrupt: true
        )

        #expect((try await h.vault.liveCredentialPayload())?.canonicalEmail == "b@ex.com")
        let restored = await h.freshCoordinator().reconcileOnStartup()
        #expect(restored.sessions.first?.conversationID == "original")
        #expect(restored.sessions.first?.state == .actionRequired)
        #expect(await h.herdr.recordedSubmittedPrompts().isEmpty)
    }

    @Test func manualReselectionRestoresFailedLaunchAfterExternalSignIn() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        let pane = AntigravityHerdrPane(paneID: "p1", conversationID: "original", status: "idle")
        await h.herdr.setInspection(.init(available: true, panes: [pane]))
        await h.herdr.setFailNextResume(true)
        await h.coordinator.requestSwitch(toSlot: 2, source: .manual)
        let foreign = try #require(try await h.vault.backupPayload(for: 3))
        try await h.keychain.write(
            service: h.vault.liveKeychainService, account: h.vault.liveKeychainAccount,
            value: foreign.encodedForKeychain()
        )
        await h.herdr.setFailNextResume(false)
        await h.herdr.setPostResumeEmail("b@ex.com")
        h.clock.withLock { $0.addTimeInterval(10) }
        let restarted = h.freshCoordinator()
        #expect(await restarted.reconcileOnStartup().sessions.first?.state == .actionRequired)
        #expect(await h.herdr.inspectAgyPanes().panes.isEmpty)

        await restarted.requestSwitch(toSlot: 2, source: .manual)
        let restored = await restarted.refreshSessionState()
        #expect((try await h.vault.liveCredentialPayload())?.canonicalEmail == "b@ex.com")
        #expect(restored.sessions.first?.conversationID == "original")
        #expect(restored.sessions.first?.verifiedSlot == 2)
    }

    @Test func unwritableJournalLeavesSessionAndAccountUntouched() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        try FileManager.default.createDirectory(at: h.vault.switchJournalURL, withIntermediateDirectories: false)
        let pane = AntigravityHerdrPane(paneID: "p1", conversationID: "original", pid: 42, status: "idle")
        await h.herdr.setInspection(.init(available: true, panes: [pane]))
        h.cli.setPIDs([42])
        let outcome = await h.coordinator.requestSwitch(toSlot: 2, source: .manual)
        guard case .failed = outcome else {
            Issue.record("Expected an unwritable journal to prevent switching")
            return
        }
        #expect(h.cli.runningAgyPIDs() == [42])
        #expect(await h.herdr.inspectAgyPanes().panes == [pane])
        #expect((try await h.vault.liveCredentialPayload())?.canonicalEmail == "a@ex.com")
    }

    @Test func mismatchedLiveAccountLeavesHerdrSessionRunning() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        let foreign = try #require(try await h.vault.backupPayload(for: 3))
        try await h.keychain.write(
            service: h.vault.liveKeychainService,
            account: h.vault.liveKeychainAccount,
            value: foreign.encodedForKeychain()
        )
        let pane = AntigravityHerdrPane(paneID: "p1", conversationID: "original", pid: 42, status: "idle")
        h.cli.setPIDs([42])
        await h.herdr.setInspection(.init(available: true, panes: [pane]))

        let outcome = await h.coordinator.requestSwitch(toSlot: 2, source: .manual)
        guard case .failed = outcome else {
            Issue.record("Expected an account mismatch to block the switch")
            return
        }
        #expect(h.cli.runningAgyPIDs() == [42])
        #expect(await h.herdr.inspectAgyPanes().panes == [pane])
        #expect((try await h.vault.loadState()).activeAccountNumber == 1)
        #expect(await h.coordinator.currentState().pendingSwitch?.targetSlot == 2)
    }

    @Test func lateExitRestoresOriginalConversationWithoutSwitching() async throws {
        let h = try await CoordinatorHarness(onStop: { $0.setPIDs([42]) })
        defer { h.cleanup() }
        let early = AntigravityHerdrPane(paneID: "early", conversationID: "first", pid: 41, status: "idle")
        let late = AntigravityHerdrPane(paneID: "late", conversationID: "second", pid: 42, status: "idle")
        await h.herdr.setInspection(.init(available: true, panes: [early, late]))
        await h.herdr.setUncertainExit("late")
        await h.herdr.setPostResumeEmail("a@ex.com")
        let outcome = await h.coordinator.requestSwitch(toSlot: 2, source: .manual)
        guard case .failed = outcome else {
            Issue.record("Expected an aborted switch")
            return
        }
        let aborted = await h.coordinator.currentState()
        #expect(aborted.sessions.first { $0.paneID == "early" }?.verifiedSlot == 1)
        #expect(aborted.sessions.first { $0.paneID == "late" }?.state == .actionRequired)
        #expect(aborted.pendingSwitch?.targetSlot == 2)

        await h.herdr.setInspection(.init(available: true, panes: [early]))
        _ = await h.coordinator.requestSwitch(toSlot: 3, source: .manual)
        let waiting = await h.coordinator.currentState()
        #expect(waiting.pendingSwitch?.targetSlot == 2)
        #expect(waiting.sessions.first { $0.paneID == "late" }?.canResume == false)
        h.cli.setPIDs([])
        _ = await h.coordinator.reconcileAndProcessPending()
        let restored = await h.coordinator.currentState()
        let session = try #require(restored.sessions.first { $0.paneID == "late" })
        #expect(session.conversationID == "second")
        #expect(session.verifiedSlot == 1)
        #expect(session.state == .waiting)
        #expect(restored.pendingSwitch?.targetSlot == 2)
        await h.coordinator.cancelPendingSwitch()
        let restarted = h.freshCoordinator()
        #expect(await restarted.reconcileOnStartup().pendingSwitch == nil)
        h.clock.withLock { $0.addTimeInterval(120) }
        await restarted.reconcileAndProcessPending()
        #expect((try await h.vault.loadState()).activeAccountNumber == 1)
        #expect(h.vault.readSwitchHistory().isEmpty)
    }

    @Test func uncertainExitWaitsForReplacementToCloseAndRecoversAfterDeadline() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        let original = AntigravityHerdrPane(paneID: "p1", conversationID: "original", status: "idle")
        await h.herdr.setInspection(.init(available: true, panes: [original]))
        await h.herdr.setUncertainExit("p1")
        _ = await h.coordinator.requestSwitch(toSlot: 2, source: .manual)

        await h.herdr.setInspection(.init(available: false, error: "Unavailable"))
        let unavailable = await h.coordinator.resumeSession(id: "herdr:p1")
        #expect(unavailable.restartedCount == 0)
        let replacement = AntigravityHerdrPane(paneID: "p1", conversationID: "another", status: "idle")
        await h.herdr.setInspection(.init(available: true, panes: [replacement]))
        let blocked = await h.coordinator.resumeSession(id: "herdr:p1")
        #expect(blocked.restartedCount == 0)
        #expect(await h.herdr.inspectAgyPanes().panes == [replacement])

        h.clock.withLock { $0.addTimeInterval(120) }
        await h.coordinator.refreshSessionState()
        #expect(await h.herdr.inspectAgyPanes().panes == [replacement])
        await h.herdr.setInspection(.init(available: true))
        await h.herdr.setPostResumeEmail("a@ex.com")
        let recovered = await h.coordinator.refreshSessionState()
        #expect(recovered.sessions.first?.conversationID == "original")
        #expect(recovered.sessions.first?.verifiedSlot == 1)
        #expect(recovered.pendingSwitch?.targetSlot == 2)
    }

    @Test func absentConversationAfterLaunchRemainsRecoverable() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        let pane = AntigravityHerdrPane(paneID: "p1", conversationID: "original", status: "idle")
        await h.herdr.setInspection(.init(available: true, panes: [pane]))
        await h.herdr.hideLaunchedPanes()
        let outcome = await h.coordinator.requestSwitch(toSlot: 2, source: .manual)
        guard case .switched(let result) = outcome else {
            Issue.record("Expected a switch with an unverified launch")
            return
        }
        #expect(result.restartedCount == 0)
        #expect(result.failedPaneIDs == ["p1"])
        let session = try #require(await h.coordinator.currentState().sessions.first)
        #expect(session.conversationID == "original")
        #expect(session.state == .actionRequired)
        let restarted = h.freshCoordinator()
        var visible = pane
        visible.accountEmail = "b@ex.com"
        visible.hasPendingInput = true
        await h.herdr.setInspection(.init(available: true, panes: [visible]))
        h.clock.withLock { $0.addTimeInterval(10) }
        await restarted.reconcileOnStartup()
        #expect(await h.herdr.recordedSubmittedPrompts().isEmpty)
        visible.hasPendingInput = false
        await h.herdr.setInspection(.init(available: true, panes: [visible]))
        await restarted.refreshSessionState()
        #expect(await h.freshCoordinator().reconcileOnStartup().actionRequiredMessage == nil)
        #expect(await h.herdr.recordedSubmittedPrompts().map(\.text) == ["Continue"])
    }

    @Test func unexpectedConversationPreservesRecoveryID() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        await h.herdr.setInspection(AntigravityHerdrInspection(available: true, panes: [
            AntigravityHerdrPane(paneID: "p1", conversationID: "original", status: "idle")
        ]))
        await h.herdr.setPostResumeEmail("b@ex.com")
        await h.herdr.setPostResumeConversation("unexpected")
        _ = await h.coordinator.requestSwitch(toSlot: 2, source: .automatic(trigger: "proactive"))
        let session = try #require(await h.coordinator.currentState().sessions.first)
        #expect(session.state == .actionRequired)
        #expect(session.conversationID == "original")
        #expect(!session.canResume)
    }

    @Test("Decodes legacy defer, warn, missing, and unknown policies while preserving explicit Herdr off")
    func policyMigrationAndSettingsPersistence() async throws {
        let dec = AntigravityISO8601.makeDecoder()

        let deferSettings = try dec.decode(
            AntigravitySettings.self,
            from: Data(#"{"liveProcessPolicy":"defer","restartHerdrSessions":false}"#.utf8)
        )
        #expect(deferSettings.liveProcessPolicy == .waitUntilClosed)
        #expect(deferSettings.warnMigrationNoticePending == false)
        #expect(deferSettings.restartHerdrSessions == false)

        let warnSettings = try dec.decode(
            AntigravitySettings.self,
            from: Data(#"{"liveProcessPolicy":"warn"}"#.utf8)
        )
        #expect(warnSettings.liveProcessPolicy == .smartSwitch)
        #expect(warnSettings.warnMigrationNoticePending == true)
        #expect(warnSettings.restartHerdrSessions == true)

        let missingSettings = try dec.decode(AntigravitySettings.self, from: Data("{}".utf8))
        #expect(missingSettings.liveProcessPolicy == .smartSwitch)
        #expect(missingSettings.warnMigrationNoticePending == false)

        var unknownSettings = try dec.decode(
            AntigravitySettings.self,
            from: Data(#"{"liveProcessPolicy":"future-mode"}"#.utf8)
        )
        #expect(unknownSettings.liveProcessPolicy == .unknown("future-mode"))

        // Unknown policy must defer changes safely without crashing or losing the roster.
        let h = try await CoordinatorHarness(settings: unknownSettings)
        defer { h.cleanup() }
        let outcome = await h.coordinator.requestSwitch(toSlot: 2, source: .automatic(trigger: "proactive"))
        if case .deferred(let reason, _, _) = outcome {
            #expect(reason.contains("future-mode"))
        } else {
            Issue.record("Expected unknown policy to defer safely, got \(outcome)")
        }

        // Unset resets to Smart switch.
        try unknownSettings.unset(key: "antigravity.liveProcessPolicy")
        #expect(unknownSettings.liveProcessPolicy == .smartSwitch)
    }

    @Test("Smart switch queues while busy, switches once when verified idle, and never claims success when unverified")
    func smartSwitchBusyToIdleAndVerificationGuards() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }

        // 1. Busy Herdr pane queues without interrupting or switching Keychain.
        h.cli.setPIDs([1001])
        await h.herdr.setInspection(AntigravityHerdrInspection(available: true, panes: [
            AntigravityHerdrPane(paneID: "w1:p1", conversationID: "conv-123", pid: 1001, status: "running")
        ]))
        let busyOutcome = await h.coordinator.requestSwitch(toSlot: 2, source: .automatic(trigger: "proactive"))
        if case .deferred = busyOutcome {
            // expected
        } else {
            Issue.record("Expected busy session to defer, got \(busyOutcome)")
        }
        #expect(await h.herdr.recordedResumePaneIDs().isEmpty)
        #expect((try await h.vault.loadState()).activeAccountNumber == 1)

        // 2. Missing conversation ID blocks restart even when idle.
        await h.herdr.setInspection(AntigravityHerdrInspection(available: true, panes: [
            AntigravityHerdrPane(paneID: "w1:p1", conversationID: nil, pid: 1001, status: "idle")
        ]))
        let missingIDOutcome = await h.coordinator.reconcileAndProcessPending()
        if case .deferred(let reason, _, _) = missingIDOutcome {
            #expect(reason.contains("conversation ID"))
        } else {
            Issue.record("Expected missing conversation ID to block restart, got \(String(describing: missingIDOutcome))")
        }
        #expect(await h.herdr.recordedResumePaneIDs().isEmpty)

        // 3. Verified idle with exact ID, but post-resume account identity unverified -> never reports fullyVerified.
        await h.herdr.setInspection(AntigravityHerdrInspection(available: true, panes: [
            AntigravityHerdrPane(paneID: "w1:p1", conversationID: "conv-123", pid: 1001, status: "idle")
        ]))
        await h.herdr.setPostResumeEmail(nil)
        let unverifiedOutcome = await h.coordinator.reconcileAndProcessPending()
        if case .switched(let res) = unverifiedOutcome {
            #expect(res.switchResult.toSlot == 2)
            #expect(res.fullyVerified == false)
            #expect(!res.warnings.isEmpty)
        } else {
            Issue.record("Expected partial switch result when identity is unverified, got \(String(describing: unverifiedOutcome))")
        }
        #expect(await h.herdr.recordedResumePaneIDs() == [["w1:p1"]])
        #expect(h.vault.readSwitchHistory().first?.warnings.isEmpty == false)

        #expect(await h.herdr.recordedSubmittedPrompts().isEmpty)
        var verified = try #require(await h.herdr.inspectAgyPanes().panes.first)
        verified.accountEmail = "b@ex.com"
        await h.herdr.setInspection(.init(available: true, panes: [verified]))
        h.clock.withLock { $0.addTimeInterval(30) }
        await h.coordinator.reconcileAndProcessPending()
        #expect(await h.herdr.recordedSubmittedPrompts().map(\.text) == ["Continue"])

        // 4. Verified idle with verified post-resume account email -> reports fullyVerified and switches once.
        await h.herdr.setPostResumeEmail("c@ex.com")
        let verifiedOutcome = await h.coordinator.requestSwitch(toSlot: 3, source: .automatic(trigger: "proactive"))
        if case .switched(let res) = verifiedOutcome {
            #expect(res.switchResult.toSlot == 3)
            #expect(res.fullyVerified == true)
            #expect(res.warnings.isEmpty)
        } else {
            Issue.record("Expected verified switch, got \(verifiedOutcome)")
        }
        #expect(await h.herdr.recordedResumePaneIDs() == [["w1:p1"], ["w1:p1"]])
    }

    @Test("Manual choice supersedes pending automatic switch and disabling autoswitch cancels only automatic pending")
    func manualSupersedesAndDisableCancelsAuto() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }

        h.cli.setPIDs([2002])
        await h.herdr.setInspection(AntigravityHerdrInspection(available: true, panes: [
            AntigravityHerdrPane(paneID: "w1:p1", conversationID: "conv-1", pid: 2002, status: "running")
        ]))

        // Queue automatic switch to slot 2, then cancel when autoswitch is disabled.
        _ = await h.coordinator.requestSwitch(toSlot: 2, source: .automatic(trigger: "proactive"))
        #expect((await h.coordinator.currentState()).pendingSwitch?.targetSlot == 2)

        await h.coordinator.cancelPendingAutomaticSwitch(reason: "Autoswitch disabled")
        #expect((await h.coordinator.currentState()).pendingSwitch == nil)

        // Queue automatic switch to slot 2, then manual switch to slot 3 supersedes it.
        _ = await h.coordinator.requestSwitch(toSlot: 2, source: .automatic(trigger: "proactive"))
        _ = await h.coordinator.requestSwitch(toSlot: 3, source: .manual)
        #expect((await h.coordinator.currentState()).pendingSwitch?.targetSlot == 3)
        #expect((await h.coordinator.currentState()).pendingSwitch?.source == .manual)

        // Subsequent automatic tick cannot override the pending manual choice.
        let autoAttempt = await h.coordinator.requestSwitch(toSlot: 2, source: .automatic(trigger: "proactive"))
        #expect(autoAttempt == .supersededByManual)

        // Disabling autoswitch leaves the pending manual switch intact.
        await h.coordinator.cancelPendingAutomaticSwitch(reason: "Autoswitch disabled")
        #expect((await h.coordinator.currentState()).pendingSwitch?.targetSlot == 3)
    }

    @Test("New sessions only and Wait until closed never restart Herdr panes and defer until sessions exit")
    func newSessionsOnlyAndWaitUntilClosedDeferWithoutRestart() async throws {
        var settings = AntigravitySettings.defaults
        settings.liveProcessPolicy = .newSessionsOnly
        settings.restartHerdrSessions = true

        let h = try await CoordinatorHarness(settings: settings)
        defer { h.cleanup() }

        // Even an idle Herdr pane with exact ID must NOT be restarted under newSessionsOnly.
        h.cli.setPIDs([3003])
        await h.herdr.setInspection(AntigravityHerdrInspection(available: true, panes: [
            AntigravityHerdrPane(paneID: "w1:p1", conversationID: "conv-1", pid: 3003, status: "idle")
        ]))

        let newSessionsDeferred = await h.coordinator.requestSwitch(toSlot: 2, source: .manual)
        if case .deferred(let reason, _, _) = newSessionsDeferred {
            #expect(reason.lowercased().contains("keychain"))
        } else {
            Issue.record("Expected newSessionsOnly to defer while agy is running, got \(newSessionsDeferred)")
        }
        #expect(await h.herdr.recordedResumePaneIDs().isEmpty)

        // Same for waitUntilClosed: holds even for idle sessions.
        settings.liveProcessPolicy = .waitUntilClosed
        try await h.vault.saveSettings(settings)
        let waitDeferred = await h.coordinator.reconcileAndProcessPending()
        if case .deferred = waitDeferred {
            // expected
        } else {
            Issue.record("Expected waitUntilClosed to defer while idle agy is running, got \(String(describing: waitDeferred))")
        }
        #expect(await h.herdr.recordedResumePaneIDs().isEmpty)

        // Once the session exits, pending switch commits without any Herdr restart.
        h.cli.setPIDs([])
        await h.herdr.setInspection(AntigravityHerdrInspection(available: true, panes: []))
        let committed = await h.coordinator.reconcileAndProcessPending()
        if case .switched(let res) = committed {
            #expect(res.switchResult.toSlot == 2)
            #expect(res.restartedCount == 0)
        } else {
            Issue.record("Expected switch to commit once sessions closed, got \(String(describing: committed))")
        }
        #expect(await h.herdr.recordedResumePaneIDs().isEmpty)
    }

    @Test func reusedPaneWithoutIdentityLosesVerifiedAccountAfterSwitch() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        var pane = AntigravityHerdrPane(paneID: "p1", conversationID: "original", status: "idle")
        await h.herdr.setInspection(.init(available: true, panes: [pane]))
        await h.herdr.setPostResumeEmail("b@ex.com")
        await h.coordinator.requestSwitch(toSlot: 2, source: .manual)
        try #require(await h.coordinator.currentState().sessions.first?.verifiedSlot == 2)

        pane.conversationID = "replacement"
        await h.herdr.setInspection(.init(available: true, panes: [pane]))
        let refreshed = await h.coordinator.refreshSessionState()
        let session = try #require(refreshed.sessions.first)
        #expect(session.verifiedSlot == nil)
        #expect(session.verifiedEmail == nil)
        #expect(session.state == .unverified)
    }

    @Test("Post-resume verification never falls back to pre-restart email and unmapped email omits slot #0")
    func postResumeDoesNotFallbackAndUnmappedEmailOmitsZeroSlot() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }

        // 1. Unmapped verified email on a pane must have verifiedSlot == nil (never 0).
        h.cli.setPIDs([4004])
        await h.herdr.setInspection(AntigravityHerdrInspection(available: true, panes: [
            AntigravityHerdrPane(
                paneID: "w1:p1",
                conversationID: "conv-unmapped",
                pid: 4004,
                status: "idle",
                accountEmail: "external@other.com"
            )
        ]))
        let refreshed = await h.coordinator.refreshSessionState()
        let session = try #require(refreshed.sessions.first)
        #expect(session.verifiedEmail == "external@other.com")
        #expect(session.verifiedSlot == nil)

        // 2. Pre-restart pane has accountEmail == target ("b@ex.com"), but post-resume inspection returns nil:
        // must be treated as unverified rather than falling back to pre-restart pane.accountEmail.
        await h.herdr.setInspection(AntigravityHerdrInspection(available: true, panes: [
            AntigravityHerdrPane(
                paneID: "w1:p1",
                conversationID: "conv-1",
                pid: 4004,
                status: "idle",
                accountEmail: "b@ex.com"
            )
        ]))
        await h.herdr.setPostResumeEmail(nil)
        let outcome = await h.coordinator.requestSwitch(toSlot: 2, source: .manual)
        if case .switched(let res) = outcome {
            #expect(res.fullyVerified == false)
            #expect(!res.warnings.isEmpty)
        } else {
            Issue.record("Expected unverified switch result, got \(outcome)")
        }

        let afterResume = await h.coordinator.currentState()
        #expect(afterResume.sessions.first?.state == .unverified)
        #expect(afterResume.sessions.first?.verifiedSlot == nil)
        #expect(await h.herdr.recordedSubmittedPrompts().isEmpty)

        // A new selection supersedes the pending prompt, not the conversation.
        await h.herdr.setPostResumeEmail("c@ex.com")
        await h.coordinator.requestSwitch(toSlot: 3, source: .manual)
        #expect(await h.coordinator.currentState().sessions.first?.verifiedSlot == 3)
        #expect(await h.herdr.recordedSubmittedPrompts().map(\.text) == ["Continue"])
    }

    @Test("Concurrent reconcile and resume during in-flight commit never trigger a second switch or restart")
    func concurrentReconcileDoesNotDoubleCommitOrDoubleResume() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }

        h.cli.setPIDs([5005])
        await h.herdr.setInspection(AntigravityHerdrInspection(available: true, panes: [
            AntigravityHerdrPane(paneID: "w1:p1", conversationID: "conv-concurrent", pid: 5005, status: "done")
        ]))
        // Verify post-resume identity via unique statusline accountShortName when full email is absent.
        await h.herdr.setPostResumeEmail(nil)
        await h.herdr.setPostResumeShortName("b")
        await h.herdr.setPauseNextResume(true)

        let firstSwitchTask = Task {
            await h.coordinator.requestSwitch(toSlot: 2, source: .automatic(trigger: "proactive"))
        }

        // Wait until the first commit is suspended inside resumeAgyPanes (after vault.switchTo succeeded).
        await h.herdr.waitUntilResumeStarted()

        let reentrantReconcile = await h.coordinator.reconcileAndProcessPending()
        #expect(reentrantReconcile == .noChange(reason: "commit-in-progress"))

        let reentrantResume = await h.coordinator.resumeSession(id: "herdr:w1:p1")
        #expect(reentrantResume.restartedCount == 0)
        #expect(reentrantResume.warnings == ["Switch already in progress"])

        await h.herdr.releaseResume()
        let firstOutcome = await firstSwitchTask.value
        if case .switched(let res) = firstOutcome {
            #expect(res.switchResult.toSlot == 2)
            #expect(res.restartedCount == 1)
            #expect(res.fullyVerified == true)
        } else {
            Issue.record("Expected first switch to complete cleanly, got \(firstOutcome)")
        }

        #expect(await h.herdr.recordedResumePaneIDs() == [["w1:p1"]])
        #expect(h.vault.readSwitchHistory().count == 1)

        // Verify a manual switch arriving while evaluateAndCommitPending is suspended in inspectAgyPanes()
        // supersedes the stale automatic pending switch instead of being clobbered.
        await h.herdr.setPostResumeShortName("c")
        await h.herdr.setPauseNextInspect(true)
        let staleAutoTask = Task {
            await h.coordinator.requestSwitch(toSlot: 1, source: .automatic(trigger: "proactive"))
        }
        await h.herdr.waitUntilInspectStarted()

        let manualDuringInspect = await h.coordinator.requestSwitch(toSlot: 3, source: .manual)
        #expect(manualDuringInspect == .noChange(reason: "commit-in-progress"))

        await h.herdr.releaseInspect()
        let staleAutoOutcome = await staleAutoTask.value
        #expect(staleAutoOutcome == .noChange(reason: "pending-superseded"))
        #expect((try await h.vault.loadState()).activeAccountNumber == 2)
        #expect((await h.coordinator.currentState()).sessions.first?.verifiedSlot == 2)

        // Next reconcile cleanly commits the preserved manual switch to slot 3.
        let manualCommit = await h.coordinator.reconcileAndProcessPending()
        if case .switched(let res) = manualCommit {
            #expect(res.switchResult.toSlot == 3)
            #expect(res.fullyVerified == true)
        } else {
            Issue.record("Expected preserved manual switch to slot 3 to commit, got \(String(describing: manualCommit))")
        }
        #expect(await h.herdr.recordedResumePaneIDs() == [["w1:p1"], ["w1:p1"]])
        #expect(h.vault.readSwitchHistory().count == 2)
    }

    @Test("Proactive switch defers when an idle pane has active in-flight subagents without stopping it")
    func proactiveSwitchDefersWhileSubagentsInFlight() async throws {
        final class SubagentBox: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [AntigravityInFlightSubagent] = []
            func set(_ next: [AntigravityInFlightSubagent]) {
                lock.lock(); items = next; lock.unlock()
            }
            func get() -> [AntigravityInFlightSubagent] {
                lock.lock(); defer { lock.unlock() }; return items
            }
        }

        let box = SubagentBox()
        box.set([
            AntigravityInFlightSubagent(
                conversationID: "sub-1",
                role: "Researcher",
                transcriptPath: "/tmp/sub-1/transcript.jsonl"
            )
        ])

        let h = try await CoordinatorHarness(inFlightSubagents: { convID in
            convID == "conv-parent" ? box.get() : []
        })
        defer { h.cleanup() }

        h.cli.setPIDs([6006])
        await h.herdr.setInspection(AntigravityHerdrInspection(available: true, panes: [
            AntigravityHerdrPane(paneID: "w1:p1", conversationID: "conv-parent", pid: 6006, status: "idle")
        ]))
        await h.herdr.setPostResumeEmail("b@ex.com")

        let deferred = await h.coordinator.requestSwitch(toSlot: 2, source: .automatic(trigger: "proactive"))
        if case .deferred(let reason, _, _) = deferred {
            #expect(reason == "Waiting for active subagents to finish")
        } else {
            Issue.record("Expected proactive switch to defer while subagents are active, got \(deferred)")
        }
        #expect(await h.herdr.recordedStopCalls().isEmpty)
        #expect((try await h.vault.loadState()).activeAccountNumber == 1)

        // Once subagents finish, the original conversation continues.
        box.set([])
        let committed = await h.coordinator.reconcileAndProcessPending()
        if case .switched(let res) = committed {
            #expect(res.switchResult.toSlot == 2)
            #expect(res.restartedCount == 1)
        } else {
            Issue.record("Expected switch after subagents finished, got \(String(describing: committed))")
        }
        #expect(await h.herdr.recordedSubmittedPrompts().map(\.text) == ["Continue"])
    }

    @Test("Emergency quota interrupt stops working pane, grace-waits PID exit, preserves flags, and auto-continues once")
    func emergencyQuotaInterruptStopsWorkingPaneGraceWaitsAndAutoContinuesOnce() async throws {
        let h = try await CoordinatorHarness(
            onStop: { cli in
                // Simulate agy PID taking 2 grace polls to exit after stopAgyPanes returns.
                cli.setPIDs([7007], clearAfterPolls: 2)
            }
        )
        defer { h.cleanup() }

        let extraFlags = ["--model", "gemini-3-pro", "--add-dir", "/tmp/work"]
        h.cli.setPIDs([7007])
        await h.herdr.setInspection(AntigravityHerdrInspection(available: true, panes: [
            AntigravityHerdrPane(
                paneID: "w1:p2",
                conversationID: "conv-work",
                pid: 7007,
                status: "working",
                executionMode: "auto",
                extraArgs: extraFlags
            )
        ]))
        await h.herdr.setPostResumeEmail("b@ex.com")

        let outcome = await h.coordinator.requestSwitch(
            toSlot: 2,
            source: .automatic(trigger: "quota-exhausted"),
            emergencyQuotaInterrupt: true
        )
        if case .switched(let res) = outcome {
            #expect(res.switchResult.toSlot == 2)
            #expect(res.restartedCount == 1)
            #expect(res.fullyVerified == true)
        } else {
            Issue.record("Expected emergency quota switch to succeed, got \(outcome)")
        }

        let stops = await h.herdr.recordedStopCalls()
        #expect(stops.count == 1)
        #expect(stops[0].allowInterruptWorking == true)

        let launched = await h.herdr.recordedLaunchedPanes()
        #expect(launched.first?.first?.extraArgs == extraFlags)

        let waits = await h.herdr.recordedWaitCalls()
        #expect(waits.count == 1)
        #expect(waits[0].paneID == "w1:p2")
        #expect(waits[0].timeoutMs == 15_000)

        let prompts = await h.herdr.recordedSubmittedPrompts()
        #expect(prompts.count == 1)
        #expect(prompts[0].paneID == "w1:p2")
        #expect(prompts[0].text == "Continue")

        // A normal proactive idle switch also sends a single continuation.
        await h.herdr.setPostResumeEmail("c@ex.com")
        await h.herdr.setInspection(AntigravityHerdrInspection(available: true, panes: [
            AntigravityHerdrPane(paneID: "w1:p2", conversationID: "conv-idle", pid: 7008, status: "idle")
        ]))
        h.cli.setPIDs([7008])
        let normalOutcome = await h.coordinator.requestSwitch(toSlot: 3, source: .automatic(trigger: "proactive"))
        if case .switched(let res) = normalOutcome {
            #expect(res.switchResult.toSlot == 3)
        } else {
            Issue.record("Expected normal idle switch to succeed, got \(normalOutcome)")
        }
        #expect(await h.herdr.recordedSubmittedPrompts().map(\.text) == ["Continue", "Continue"])
    }
}
