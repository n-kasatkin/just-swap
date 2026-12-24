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
    private var commandDuringStop: String?
    private var hideLaunch = false

    private var backgroundWork = false

    func setBackgroundWork(_ running: Bool) {
        backgroundWork = running
    }

    private var schedules: [AntigravitySchedule] = []

    func setSchedules(_ tasks: [AntigravitySchedule]) {
        schedules = tasks
    }

    func backgroundWork(in pane: AntigravityHerdrPane) -> AntigravityBackgroundWork {
        .init(schedules: schedules, commands: backgroundWork ? ["child/task-304"] : [])
    }

    func hasReplacement(for schedule: AntigravitySchedule) -> Bool {
        schedules.contains { $0.step > schedule.step && $0.prompt == schedule.prompt }
    }

    func setUncertainExit(_ paneID: String?, commandDuringStop: String? = nil) {
        uncertainExit = paneID
        self.commandDuringStop = commandDuringStop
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
        let stopped = panes.filter { $0.paneID != uncertainExit }
        inspection.panes.removeAll { live in stopped.contains { $0.paneID == live.paneID } }
        onStop()
        return AntigravityHerdrRestartResult(
            restartedPanes: stopped,
            failedPanes: panes.filter { $0.paneID == uncertainExit }.map {
                var pane = $0
                if let commandDuringStop { pane.interruptedCommands = [commandDuringStop] }
                return .init(pane: pane, reason: "Exit unconfirmed")
            }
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
            updated.interruptedCommands = nil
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
            verificationPollAttempts: 5,
            exitGraceInterval: .milliseconds(1),
            now: { clock.withLock { $0 } }
        )
    }

    /// Gives up the sessions' lock soon, so a test doesn't wait the app's 20 s.
    func freshCoordinator(herdr: MockHerdrRestarter? = nil) -> AntigravitySwitchCoordinator {
        AntigravitySwitchCoordinator(
            vault: vault, cli: cli, herdrRestarter: herdr ?? self.herdr,
            exitGraceInterval: .zero, sessionsLock: .init(url: lockURL, timeout: .milliseconds(300)), now: { [clock] in clock.withLock { $0 } }
        )
    }

    var lockURL: URL { dir.appendingPathComponent("sessions.lock") }

    func cleanup() {
        try? FileManager.default.removeItem(at: dir)
    }
}

/// Another process that works with the sessions.
private final class SessionsHolder {
    private let process = Process()
    /// `waitUntilExit` needs the thread that started the process, which an async test may have left.
    private let exited = DispatchSemaphore(value: 0)

    init(_ url: URL) throws {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = ["-MFcntl=:flock", "-e", """
            $| = 1; open(my $f, '>>', $ARGV[0]) or die; flock($f, LOCK_SH) or die; print 'held'; sleep 60
            """, url.path]
        let out = Pipe()
        process.standardOutput = out
        process.terminationHandler = { [exited] _ in exited.signal() }
        try process.run()
        try #require(out.fileHandleForReading.readData(ofLength: 4) == Data("held".utf8))
    }

    func die() {
        guard process.isRunning else { return }
        kill(process.processIdentifier, SIGKILL)
        exited.wait()
    }

    deinit { die() }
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
        await h.coordinator.requestSwitch(toSlot: 2, source: .automatic(trigger: "at-limit"))
        #expect(try await h.vault.liveCredentialPayload()?.canonicalEmail == "b@ex.com")
        let restored = h.freshCoordinator()
        await restored.reconcileOnStartup()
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
        #expect(prompts.count == 4)
        #expect(prompts.suffix(2).allSatisfy { $0.paneID == "p1" && $0.text.hasSuffix("Check build") })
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
        #expect(await h.herdr.recordedSubmittedPrompts().isEmpty)
    }

    @Test func addedAccountRestoresBackgroundCommandOnIdlePaneImmediately() async throws {
        let h = try await CoordinatorHarness(accounts: ["a@ex.com"])
        defer { h.cleanup() }
        let pane = AntigravityHerdrPane(paneID: "p1", conversationID: "work", status: "idle", accountEmail: "a@ex.com")
        await h.herdr.setInspection(.init(available: true, panes: [pane]))
        await h.herdr.setBackgroundWork(true)
        await h.herdr.setPostResumeEmail("b@ex.com")
        let next = AntigravityCredentialPayload(
            token: .init(accessToken: "new", refreshToken: "new"), idTokenEmail: "b@ex.com"
        )
        let captured = try await h.vault.captureLoggedInAccount(restorePrevious: true) {
            try await h.keychain.write(
                service: h.vault.liveKeychainService, account: h.vault.liveKeychainAccount, value: next.encodedForKeychain()
            )
        }
        await h.coordinator.requestSwitch(toSlot: captured.number, source: .manual, expectedEmail: captured.email)
        #expect(try await h.vault.liveCredentialPayload()?.canonicalEmail == "b@ex.com")
        let session = try #require(await h.coordinator.currentState().sessions.first)
        #expect(session.conversationID == "work")
        #expect(session.verifiedSlot == captured.number)
        let prompts = await h.herdr.recordedSubmittedPrompts()
        #expect(prompts.map(\.paneID) == ["p1"])
        #expect(prompts.first?.text.contains("child/task-304") == true)
    }

    @Test func startupSplitRetriesOnlyMismatchedConversationAfterDelay() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        _ = try await h.vault.switchTo(slot: 2, recordHistory: false)
        let stale = AntigravityHerdrPane(paneID: "p1", conversationID: "old", status: "running", accountEmail: "a@ex.com")
        let current = AntigravityHerdrPane(paneID: "p2", conversationID: "new", status: "running", accountEmail: "b@ex.com")
        await h.herdr.setInspection(.init(available: true, panes: [stale, current]))
        await h.herdr.setPostResumeEmail("b@ex.com")
        let restarted = h.freshCoordinator()
        await restarted.reconcileOnStartup()
        await restarted.reconcileAndProcessPending()
        h.clock.withLock { $0.addTimeInterval(29) }
        await restarted.reconcileAndProcessPending()
        #expect(await h.herdr.inspectAgyPanes().panes == [stale, current])

        h.clock.withLock { $0.addTimeInterval(1) }
        await restarted.reconcileAndProcessPending()
        let recovered = await restarted.currentState()
        #expect(recovered.sessions.first { $0.conversationID == "old" }?.verifiedSlot == 2)
        #expect(await h.herdr.inspectAgyPanes().panes.contains(current))

        await h.herdr.setFailNextResume(true)
        h.clock.withLock { $0.addTimeInterval(60) }
        await restarted.reconcileAndProcessPending()
        #expect(await restarted.currentState().sessions.compactMap(\.verifiedSlot) == [2, 2])
        #expect(await h.herdr.recordedSubmittedPrompts().map(\.paneID) == ["p1"])
    }

    @Test func manualSwitchResumesRunningConversationImmediately() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        let pane = AntigravityHerdrPane(paneID: "p1", conversationID: "original", status: "running")
        await h.herdr.setInspection(.init(available: true, panes: [pane]))
        await h.herdr.setPostResumeEmail("c@ex.com")
        await h.coordinator.requestSwitch(toSlot: 3, source: .manual)
        #expect(try await h.vault.liveCredentialPayload()?.canonicalEmail == "c@ex.com")
        #expect(await h.herdr.recordedSubmittedPrompts().map(\.text) == ["Continue"])
        let restarted = h.freshCoordinator()
        let settled = await restarted.reconcileOnStartup()
        #expect(settled.sessions.first?.conversationID == "original")
        #expect(settled.pendingSwitch == nil)
        #expect(settled.sessions.first?.verifiedSlot == 3)
    }

    @Test func purgeClearsSessionRecoveryWithoutRecreatingJournal() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        let journal = h.vault.switchJournalURL.path
        await h.herdr.setInspection(.init(available: true, panes: [
            .init(paneID: "p1", conversationID: "work", status: "running")
        ]))
        await h.herdr.setFailNextResume(true)
        await h.coordinator.requestSwitch(toSlot: 2, source: .manual)
        try #require(FileManager.default.fileExists(atPath: journal))

        try await h.coordinator.purgeAll()
        h.cli.setPIDs([])
        await h.coordinator.reconcileAndProcessPending()
        #expect(await h.coordinator.currentState().pendingSwitch == nil)
        #expect(!FileManager.default.fileExists(atPath: journal))
    }

    @Test func interruptedStopRestoresConversationWithoutReplayingStaleManualSwitch() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        let url = h.vault.switchJournalURL
        let snapshot = OSAllocatedUnfairLock<Data?>(initialState: nil)
        let interrupted = MockHerdrRestarter {
            snapshot.withLock { $0 = try? Data(contentsOf: url) }
        }
        let pane = AntigravityHerdrPane(paneID: "p1", conversationID: "original", pid: 42, status: "idle")
        await interrupted.setInspection(.init(available: true, panes: [pane]))
        await interrupted.setBackgroundWork(true)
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
        #expect(restored.pendingSwitch == nil)

        #expect(await h.herdr.recordedSubmittedPrompts().first?.text.contains("child/task-304") == true)

        // User switches and opens a fresh session before the next maintenance tick.
        try await h.vault.switchTo(slot: 3, recordHistory: false)
        let fresh = AntigravityHerdrPane(paneID: "p1", conversationID: "fresh", pid: 43, status: "running", accountEmail: "c@ex.com")
        await h.herdr.setInspection(.init(available: true, panes: [fresh]))
        h.cli.setPIDs([43])
        await restarted.reconcileAndProcessPending()
        #expect(await h.herdr.inspectAgyPanes().panes == [fresh])
        #expect(try await h.vault.liveCredentialPayload()?.canonicalEmail == "c@ex.com")
        #expect(h.vault.readSwitchHistory().isEmpty)
    }

    @Test func failedLaunchAfterCommitRecoversOnceOnTargetAfterRestart() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        var pane = AntigravityHerdrPane(
            paneID: "p1", conversationID: "original", cwd: "/tmp/work", status: "idle",
            executionMode: "auto", extraArgs: ["--add-dir", "/tmp/work"], workspaceID: "w1", tabLabel: "Work"
        )
        pane.modeExplicitlyManual = false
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
            toSlot: 2, source: .automatic(trigger: "quota-exhausted")
        )

        #expect((try await h.vault.liveCredentialPayload())?.canonicalEmail == "b@ex.com")
        var moved = try #require(await h.herdr.inspectAgyPanes().panes.first)
        moved.paneID = "replacement"
        await h.herdr.setInspection(.init(available: true, panes: [moved]))
        let restarted = h.freshCoordinator()
        let restored = await restarted.reconcileOnStartup()
        #expect(restored.sessions.first?.conversationID == "original")
        #expect(restored.sessions.first?.state == .actionRequired)
        #expect(await h.herdr.recordedSubmittedPrompts().isEmpty)

        h.clock.withLock { $0.addTimeInterval(30) }
        await h.herdr.setPostResumeEmail("b@ex.com")
        await restarted.reconcileAndProcessPending(allowSessionSync: false)
        #expect(await restarted.currentState().sessions.first?.verifiedSlot == 3)
        await restarted.reconcileAndProcessPending()
        #expect(await restarted.currentState().sessions.first?.verifiedSlot == 2)
        #expect(await h.herdr.recordedSubmittedPrompts().map(\.paneID) == ["replacement"])
        #expect(await restarted.hasDurableRecovery == false)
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
        #expect(await h.coordinator.currentState().pendingSwitch == nil)
    }

    @Test func lateExitRestoresOriginalConversationWithoutSwitching() async throws {
        let h = try await CoordinatorHarness(onStop: { $0.setPIDs([42]) })
        defer { h.cleanup() }
        let early = AntigravityHerdrPane(paneID: "early", conversationID: "first", pid: 41, status: "working")
        let late = AntigravityHerdrPane(paneID: "late", conversationID: "second", pid: 42, status: "idle")
        await h.herdr.setInspection(.init(available: true, panes: [early, late]))
        await h.herdr.setUncertainExit("late", commandDuringStop: "second/task-305")
        await h.herdr.setPostResumeEmail("a@ex.com")
        let outcome = await h.coordinator.requestSwitch(toSlot: 2, source: .manual)
        guard case .failed = outcome else {
            Issue.record("Expected an aborted switch")
            return
        }
        let aborted = await h.coordinator.currentState()
        #expect(aborted.sessions.first { $0.paneID == "early" }?.verifiedSlot == 1)
        #expect(aborted.sessions.first { $0.paneID == "late" }?.state == .actionRequired)
        #expect(aborted.pendingSwitch == nil)
        #expect(await h.herdr.recordedSubmittedPrompts().map(\.paneID) == ["early"])

        await h.herdr.setInspection(.init(available: true, panes: [early]))
        _ = await h.coordinator.requestSwitch(toSlot: 3, source: .manual)
        let waiting = await h.coordinator.currentState()
        #expect(waiting.pendingSwitch == nil)
        #expect(waiting.sessions.first { $0.paneID == "late" }?.canResume == false)
        h.cli.setPIDs([])
        _ = await h.coordinator.reconcileAndProcessPending()
        let restored = await h.coordinator.currentState()
        let session = try #require(restored.sessions.first { $0.paneID == "late" })
        #expect(session.conversationID == "second")
        #expect(session.verifiedSlot == 1)
        #expect(session.state == .verified)
        let prompts = await h.herdr.recordedSubmittedPrompts()
        #expect(prompts.map(\.paneID) == ["early", "late"])
        #expect(prompts.last?.text.contains("second/task-305") == true)
        #expect(restored.pendingSwitch == nil)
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
        #expect(recovered.pendingSwitch == nil)
    }

    @Test func absentConversationAfterLaunchRemainsRecoverable() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        let pane = AntigravityHerdrPane(paneID: "p1", conversationID: "original", status: "working")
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
        visible.status = "idle"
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

    @Test func legacyWaitPolicySwitchesImmediatelyWithHerdrRestartOff() async throws {
        let settings = try AntigravityISO8601.makeDecoder().decode(
            AntigravitySettings.self,
            from: Data(#"{"liveProcessPolicy":"defer","restartHerdrSessions":false}"#.utf8)
        )
        let h = try await CoordinatorHarness(settings: settings)
        defer { h.cleanup() }
        let pane = AntigravityHerdrPane(paneID: "p1", conversationID: "work", pid: 42, status: "running")
        h.cli.setPIDs([42])
        await h.herdr.setInspection(.init(available: true, panes: [pane]))
        await h.coordinator.requestSwitch(toSlot: 2, source: .manual)
        #expect(try await h.vault.liveCredentialPayload()?.canonicalEmail == "b@ex.com")
        #expect(await h.herdr.inspectAgyPanes().panes == [pane])
        #expect(await h.coordinator.currentState().pendingSwitch == nil)
    }

    @Test func proactiveSwitchContinuesOnlyAfterVerifyingResumedAccount() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        h.cli.setPIDs([1001])
        await h.herdr.setInspection(.init(available: true, panes: [
            .init(paneID: "w1:p1", conversationID: "conv-123", pid: 1001, status: "running", executionMode: "auto")
        ]))
        let unverifiedOutcome = await h.coordinator.requestSwitch(toSlot: 2, source: .automatic(trigger: "proactive"))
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

    @Test func restartedProcessDuringPreflightIsNeverInterruptedByOldRequest() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        h.cli.setPIDs([41])
        await h.herdr.setPauseNextInspect(true)
        let request = Task {
            await h.coordinator.requestSwitch(toSlot: 2, source: .automatic(trigger: "proactive"))
        }
        await h.herdr.waitUntilInspectStarted()
        let fresh = AntigravityHerdrPane(paneID: "p1", conversationID: "work", pid: 42, status: "running")
        h.cli.setPIDs([42])
        await h.herdr.setInspection(.init(available: true, panes: [fresh]))
        await h.herdr.releaseInspect()
        _ = await request.value
        await h.coordinator.reconcileAndProcessPending()
        #expect(await h.herdr.inspectAgyPanes().panes == [fresh])
        #expect(try await h.vault.liveCredentialPayload()?.canonicalEmail == "a@ex.com")
        #expect(await h.coordinator.currentState().pendingSwitch == nil)
    }

    @Test func missingIDPreservesSessionAndSwitchesLaunchDefault() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        let pane = AntigravityHerdrPane(paneID: "p1", pid: 42, status: "idle")
        h.cli.setPIDs([42])
        await h.herdr.setInspection(.init(available: true, panes: [pane]))
        let result = await h.coordinator.requestSwitch(toSlot: 2, source: .manual)
        guard case .switched(let change) = result else {
            Issue.record("Expected an immediate partial switch")
            return
        }
        #expect(change.switchResult.toSlot == 2)
        #expect(!change.fullyVerified)
        #expect(await h.herdr.inspectAgyPanes().panes == [pane])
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

        // 2. Pre-restart pane has an account email but post-resume inspection returns nil:
        // must be treated as unverified rather than falling back to pre-restart pane.accountEmail.
        await h.herdr.setInspection(AntigravityHerdrInspection(available: true, panes: [
            AntigravityHerdrPane(
                paneID: "w1:p1",
                conversationID: "conv-1",
                pid: 4004,
                status: "idle",
                accountEmail: "a@ex.com",
                executionMode: "auto"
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
        #expect(await h.herdr.recordedSubmittedPrompts().isEmpty)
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
        await h.herdr.releaseInspect()
        #expect(await staleAutoTask.value == .noChange(reason: "pending-superseded"))
        guard case .switched(let result) = manualDuringInspect else {
            Issue.record("Manual selection should commit immediately")
            return
        }
        #expect(result.fullyVerified)
        #expect(try await h.vault.liveCredentialPayload()?.canonicalEmail == "c@ex.com")
        #expect(h.vault.readSwitchHistory().count == 2)
    }

    @Test func proactiveSwitchPreservesInFlightSubagents() async throws {
        let child = AntigravityInFlightSubagent(
            conversationID: "sub-1", role: "Researcher", transcriptPath: "/tmp/sub-1/transcript.jsonl"
        )
        let h = try await CoordinatorHarness(inFlightSubagents: { $0 == "conv-parent" ? [child] : [] })
        defer { h.cleanup() }
        h.cli.setPIDs([6006])
        await h.herdr.setInspection(.init(available: true, panes: [
            .init(paneID: "w1:p1", conversationID: "conv-parent", pid: 6006, status: "working")
        ]))
        await h.herdr.setPostResumeEmail("b@ex.com")
        await h.coordinator.requestSwitch(toSlot: 2, source: .automatic(trigger: "proactive"))
        #expect(try await h.vault.liveCredentialPayload()?.canonicalEmail == "b@ex.com")
        let prompts = await h.herdr.recordedSubmittedPrompts()
        #expect(prompts.count == 1)
        #expect(prompts.first?.text.contains(child.conversationID) == true)
        #expect(prompts.first?.text.contains(child.transcriptPath) == true)
    }

    @Test func idleSwitchWithInFlightSubagentsSendsContinuation() async throws {
        let child = AntigravityInFlightSubagent(
            conversationID: "sub-idle", role: "Researcher", transcriptPath: "/tmp/sub-idle/transcript.jsonl"
        )
        let h = try await CoordinatorHarness(inFlightSubagents: { $0 == "conv-parent" ? [child] : [] })
        defer { h.cleanup() }
        h.cli.setPIDs([6007])
        await h.herdr.setInspection(.init(available: true, panes: [
            .init(paneID: "w1:p1", conversationID: "conv-parent", pid: 6007, status: "idle")
        ]))
        await h.herdr.setPostResumeEmail("b@ex.com")
        await h.coordinator.requestSwitch(toSlot: 2, source: .manual)
        let prompts = await h.herdr.recordedSubmittedPrompts()
        #expect(prompts.count == 1)
        #expect(prompts.first?.text.contains(child.conversationID) == true)
        #expect(prompts.first?.text.contains(child.transcriptPath) == true)
    }

    @Test func idleSwitchWithUnsupportedCronRestoresScheduleWithoutContinue() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        let start = h.clock.withLock { $0 }
        await h.herdr.setInspection(.init(available: true, panes: [
            .init(paneID: "p1", conversationID: "conv-cron", status: "idle")
        ]))
        await h.herdr.setPostResumeEmail("b@ex.com")
        await h.herdr.setSchedules([
            .init(conversationID: "conv-cron", step: 7, startedAt: start,
                  cron: "@hourly", durationSeconds: nil, remainingIterations: 3, prompt: "Check status")
        ])
        await h.coordinator.requestSwitch(toSlot: 2, source: .manual)
        let prompts = await h.herdr.recordedSubmittedPrompts()
        #expect(prompts.count == 1)
        #expect(prompts.first?.text.contains("manage_task") == true)
        #expect(prompts.first?.text.contains("@hourly") == true)
        #expect(prompts.first?.text.hasPrefix("Continue") == false)
    }

    @Test func slowLaunchIdlePaneWithUnsupportedCronRestoresWithoutActionRequired() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        let start = h.clock.withLock { $0 }
        let pane = AntigravityHerdrPane(paneID: "p1", conversationID: "conv-cron", status: "idle")
        await h.herdr.setInspection(.init(available: true, panes: [pane]))
        await h.herdr.setSchedules([
            .init(conversationID: "conv-cron", step: 7, startedAt: start,
                  cron: "@hourly", durationSeconds: nil, remainingIterations: 3, prompt: "Check status")
        ])
        await h.herdr.hideLaunchedPanes()
        let outcome = await h.coordinator.requestSwitch(toSlot: 2, source: .manual)
        guard case .switched(let result) = outcome else {
            Issue.record("Expected a switch with an unverified launch")
            return
        }
        #expect(result.restartedCount == 0)
        #expect(result.failedPaneIDs == ["p1"])

        let restarted = h.freshCoordinator()
        var visible = pane
        visible.status = "idle"
        visible.accountEmail = nil
        visible.hasPendingInput = true
        await h.herdr.setInspection(.init(available: true, panes: [visible]))
        h.clock.withLock { $0.addTimeInterval(10) }
        await restarted.reconcileOnStartup()
        #expect(await h.herdr.recordedSubmittedPrompts().isEmpty)

        // Becoming idle without a verified account defers schedule restoration (awaitingPrompt == true).
        visible.hasPendingInput = false
        await h.herdr.setInspection(.init(available: true, panes: [visible]))
        let deferred = await restarted.refreshSessionState()
        #expect(deferred.sessions.first?.state == .unverified)
        #expect(deferred.actionRequiredMessage == nil)
        #expect(await h.herdr.recordedSubmittedPrompts().isEmpty)

        // Once the target account is verified and the 20s retry backoff elapses, restore without Continue.
        visible.accountEmail = "b@ex.com"
        await h.herdr.setInspection(.init(available: true, panes: [visible]))
        h.clock.withLock { $0.addTimeInterval(20) }
        let settled = await restarted.refreshSessionState()
        #expect(settled.actionRequiredMessage == nil)
        let prompts = await h.herdr.recordedSubmittedPrompts()
        #expect(prompts.count == 1)
        #expect(prompts.first?.text.contains("manage_task") == true)
        #expect(prompts.first?.text.contains("@hourly") == true)
        #expect(prompts.first?.text.hasPrefix("Continue") == false)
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
            source: .automatic(trigger: "quota-exhausted")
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

        // A normal proactive idle switch with no active subagents does not send Continue.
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
        #expect(await h.herdr.recordedSubmittedPrompts().map(\.text) == ["Continue"])
    }

    @Test("Quota-exhausted switch continues idle and quota-blocked panes")
    func quotaSwitchContinuesIdleAndQuotaBlockedPanes() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        h.cli.setPIDs([8001, 8002])
        await h.herdr.setInspection(AntigravityHerdrInspection(available: true, panes: [
            AntigravityHerdrPane(paneID: "p1", conversationID: "conv-idle-429", pid: 8001, status: "idle"),
            AntigravityHerdrPane(paneID: "p2", conversationID: "conv-menu-429", pid: 8002, status: "blocked", hasPendingInput: true, isQuotaBlocked: true),
        ]))
        await h.herdr.setPostResumeEmail("b@ex.com")

        let outcome = await h.coordinator.requestSwitch(toSlot: 2, source: .automatic(trigger: "quota-exhausted"))
        guard case .switched(let res) = outcome else {
            Issue.record("Expected switch to succeed, got \(outcome)")
            return
        }
        #expect(res.restartedCount == 2)
        let prompts = await h.herdr.recordedSubmittedPrompts()
        #expect(Set(prompts.map(\.paneID)) == ["p1", "p2"])
        #expect(prompts.allSatisfy { $0.text == "Continue" })
    }

    @Test("Uncertain stop of working pane keeps Continue after 90s deadline when pane turns idle")
    func uncertainWorkingStopContinuesAfterDeadline() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        let working = AntigravityHerdrPane(paneID: "p1", conversationID: "conv-stuck", status: "working")
        await h.herdr.setInspection(.init(available: true, panes: [working]))
        await h.herdr.setUncertainExit("p1")
        let outcome = await h.coordinator.requestSwitch(toSlot: 2, source: .manual)
        guard case .failed = outcome else {
            Issue.record("Expected aborted stop")
            return
        }

        h.clock.withLock { $0.addTimeInterval(120) }
        var idle = working
        idle.status = "idle"
        idle.accountEmail = "a@ex.com"
        await h.herdr.setInspection(.init(available: true, panes: [idle]))
        await h.coordinator.refreshSessionState()
        #expect(await h.herdr.recordedSubmittedPrompts().map(\.text) == ["Continue"])
    }

    @Test("Failed switch does not drop pending awaitingPrompt Continue")
    func failedSwitchPreservesPendingContinue() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        h.cli.setPIDs([8100])
        await h.herdr.setInspection(.init(available: true, panes: [
            AntigravityHerdrPane(paneID: "p1", conversationID: "conv-await", pid: 8100, status: "working")
        ]))
        // Leave post-resume email unverified so finishResume enters awaitingPrompt.
        await h.herdr.setPostResumeEmail(nil)
        _ = await h.coordinator.requestSwitch(toSlot: 2, source: .manual)
        #expect(await h.herdr.recordedSubmittedPrompts().isEmpty)

        // Switching to a nonexistent slot fails and must not wipe the awaitingPrompt entry.
        let failed = await h.coordinator.requestSwitch(toSlot: 99, source: .manual)
        guard case .failed = failed else {
            Issue.record("Expected failure for invalid slot")
            return
        }
        await h.herdr.setInspection(.init(available: true, panes: [
            AntigravityHerdrPane(paneID: "p1", conversationID: "conv-await", pid: 8100, status: "idle", accountEmail: "b@ex.com")
        ]))
        h.clock.withLock { $0.addTimeInterval(30) }
        await h.coordinator.reconcileAndProcessPending()
        #expect(await h.herdr.recordedSubmittedPrompts().map(\.text) == ["Continue"])
    }

    @Test("Retryable Herdr prompt error retains Continue until prompt succeeds")
    func finishResumeRetriesOnRetryablePromptError() async throws {
        actor RetryHerdr: AntigravityHerdrRestarting {
            private let inner: MockHerdrRestarter
            private var remainingRetryable = 1
            init(_ inner: MockHerdrRestarter) { self.inner = inner }
            func inspectAgyPanes() async -> AntigravityHerdrInspection { await inner.inspectAgyPanes() }
            func backgroundWork(in pane: AntigravityHerdrPane) async -> AntigravityBackgroundWork { await inner.backgroundWork(in: pane) }
            func hasReplacement(for schedule: AntigravitySchedule) async throws -> Bool { await inner.hasReplacement(for: schedule) }
            func resumeAgyPanes(_ panes: [AntigravityHerdrPane]) async -> AntigravityHerdrRestartResult { await inner.resumeAgyPanes(panes) }
            func stopAgyPanes(_ panes: [AntigravityHerdrPane]) async -> AntigravityHerdrRestartResult { await inner.stopAgyPanes(panes) }
            func stopAgyPanes(_ panes: [AntigravityHerdrPane], allowInterruptWorking: Bool) async -> AntigravityHerdrRestartResult {
                await inner.stopAgyPanes(panes, allowInterruptWorking: allowInterruptWorking)
            }
            func stopAgyPanes(_ panes: [AntigravityHerdrPane], allowInterruptWorking: Bool, shouldEscalate: @escaping @Sendable () async -> Bool) async -> AntigravityHerdrRestartResult {
                await inner.stopAgyPanes(panes, allowInterruptWorking: allowInterruptWorking, shouldEscalate: shouldEscalate)
            }
            func launchAgyPanes(_ panes: [AntigravityHerdrPane]) async -> AntigravityHerdrRestartResult { await inner.launchAgyPanes(panes) }
            func waitForAgentReady(paneID: String, timeoutMs: Int) async -> Bool { await inner.waitForAgentReady(paneID: paneID, timeoutMs: timeoutMs) }
            func submitPrompt(paneID: String, text: String) async throws {
                if remainingRetryable > 0 {
                    remainingRetryable -= 1
                    throw HerdrPromptError.retryable("agent_not_ready")
                }
                try await inner.submitPrompt(paneID: paneID, text: text)
            }
        }

        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        let retryHerdr = RetryHerdr(h.herdr)
        let coord = AntigravitySwitchCoordinator(
            vault: h.vault,
            cli: h.cli,
            herdrRestarter: retryHerdr,
            usageStore: nil,
            exitGraceAttempts: 2,
            verificationPollAttempts: 2,
            exitGraceInterval: .milliseconds(10),
            now: { h.clock.withLock { $0 } }
        )
        await h.herdr.setInspection(.init(available: true, panes: [
            AntigravityHerdrPane(paneID: "p1", conversationID: "conv-retry", status: "working")
        ]))
        await h.herdr.setPostResumeEmail("b@ex.com")

        _ = await coord.requestSwitch(toSlot: 2, source: .manual)
        #expect(await h.herdr.recordedSubmittedPrompts().isEmpty)

        h.clock.withLock { $0.addTimeInterval(30) }
        await coord.refreshSessionState()
        #expect(await h.herdr.recordedSubmittedPrompts().map(\.text) == ["Continue"])
    }

    @Test("Aborted stop stuck on quota menu unfreezes recovery after deadline so next switch succeeds")
    func stuckQuotaBlockedUncertainStopUnfreezesRecovery() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        h.cli.setPIDs([8200])
        let quotaPane = AntigravityHerdrPane(
            paneID: "p1", conversationID: "conv-qstuck", pid: 8200,
            status: "blocked", hasPendingInput: true, accountEmail: "a@ex.com", isQuotaBlocked: true
        )
        await h.herdr.setInspection(.init(available: true, panes: [quotaPane]))
        await h.herdr.setUncertainExit("p1")
        let failed = await h.coordinator.requestSwitch(toSlot: 2, source: .automatic(trigger: "quota-exhausted"))
        guard case .failed = failed else {
            Issue.record("Expected aborted stop, got \(failed)")
            return
        }
        #expect(await h.coordinator.hasDurableRecovery)

        h.clock.withLock { $0.addTimeInterval(120) }
        await h.coordinator.refreshSessionState()
        #expect(!(await h.coordinator.hasDurableRecovery))

        await h.herdr.setUncertainExit(nil)
        await h.herdr.setPostResumeEmail("b@ex.com")
        let switched = await h.coordinator.requestSwitch(toSlot: 2, source: .automatic(trigger: "quota-exhausted"))
        guard case .switched(let res) = switched else {
            Issue.record("Expected retry switch to succeed, got \(switched)")
            return
        }
        #expect(res.restartedCount == 1)
        #expect(await h.herdr.recordedSubmittedPrompts().map(\.text) == ["Continue"])
    }

    @Test("Aborted stop stuck working or non-quota blocked unfreezes recovery past deadline")
    func stuckWorkingOrApprovalUncertainStopUnfreezesRecovery() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        h.cli.setPIDs([8301, 8302])
        let working = AntigravityHerdrPane(paneID: "p1", conversationID: "conv-w", pid: 8301, status: "working", accountEmail: "a@ex.com")
        await h.herdr.setInspection(.init(available: true, panes: [working]))
        await h.herdr.setUncertainExit("p1")
        _ = await h.coordinator.requestSwitch(toSlot: 2, source: .manual)
        #expect(await h.coordinator.hasDurableRecovery)

        h.clock.withLock { $0.addTimeInterval(120) }
        await h.coordinator.refreshSessionState()
        #expect(!(await h.coordinator.hasDurableRecovery))
        #expect(await h.herdr.recordedSubmittedPrompts().isEmpty)
    }

    @Test("Aborted quota switch does not send Continue onto still-exhausted source account")
    func abortedQuotaSwitchSkipsContinueOnExhaustedSource() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        h.cli.setPIDs([8400])
        let pane = AntigravityHerdrPane(paneID: "p1", conversationID: "conv-qsrc", pid: 8400, status: "idle", accountEmail: "a@ex.com")
        await h.herdr.setInspection(.init(available: true, panes: [pane]))
        await h.herdr.setUncertainExit("p1")
        let failed = await h.coordinator.requestSwitch(toSlot: 2, source: .automatic(trigger: "quota-exhausted"))
        guard case .failed = failed else {
            Issue.record("Expected aborted stop, got \(failed)")
            return
        }

        h.clock.withLock { $0.addTimeInterval(120) }
        await h.coordinator.refreshSessionState()
        #expect(!(await h.coordinator.hasDurableRecovery))
        #expect(await h.herdr.recordedSubmittedPrompts().isEmpty)

        // Exited-pane relaunch path for an aborted quota switch also skips Continue on exhausted source.
        let h2 = try await CoordinatorHarness()
        defer { h2.cleanup() }
        h2.cli.setPIDs([8401])
        let pane2 = AntigravityHerdrPane(paneID: "p1", conversationID: "conv-qexit", pid: 8401, status: "idle", accountEmail: "a@ex.com")
        await h2.herdr.setInspection(.init(available: true, panes: [pane2]))
        await h2.herdr.setUncertainExit("p1")
        _ = await h2.coordinator.requestSwitch(toSlot: 2, source: .automatic(trigger: "quota-exhausted"))
        h2.cli.setPIDs([])
        await h2.herdr.setInspection(.init(available: true, panes: []))
        await h2.herdr.setPostResumeEmail("a@ex.com")
        h2.clock.withLock { $0.addTimeInterval(120) }
        await h2.coordinator.refreshSessionState()
        #expect(!(await h2.coordinator.hasDurableRecovery))
        #expect(await h2.herdr.recordedSubmittedPrompts().isEmpty)

        // Stale isQuotaBlocked on a done draft with pending input must not restart the pane.
        let h3 = try await CoordinatorHarness()
        defer { h3.cleanup() }
        h3.cli.setPIDs([8402])
        let staleDraft = AntigravityHerdrPane(paneID: "p1", conversationID: "conv-stale", pid: 8402, status: "done", hasPendingInput: true, accountEmail: "a@ex.com", isQuotaBlocked: true)
        await h3.herdr.setInspection(.init(available: true, panes: [staleDraft]))
        await h3.herdr.setPostResumeEmail("b@ex.com")
        let switched = await h3.coordinator.requestSwitch(toSlot: 2, source: .manual)
        guard case .switched(let res) = switched else {
            Issue.record("Expected switch leaving stale draft open, got \(switched)")
            return
        }
        #expect(res.restartedCount == 0)
        #expect((await h3.herdr.recordedStopCalls()).isEmpty)
    }

    @Test("Committed switch preserves awaitingPrompt record for panes skipped during switch")
    func committedSwitchKeepsSkippedAwaitingPrompt() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        h.cli.setPIDs([8501, 8502])
        await h.herdr.setInspection(.init(available: true, panes: [
            AntigravityHerdrPane(paneID: "p1", conversationID: "conv-skip-1", pid: 8501, status: "working")
        ]))
        await h.herdr.setPostResumeEmail(nil)
        _ = await h.coordinator.requestSwitch(toSlot: 2, source: .manual)

        // p1 now has a draft so the next switch skips it; p2 is idle on slot 2.
        await h.herdr.setInspection(.init(available: true, panes: [
            AntigravityHerdrPane(paneID: "p1", conversationID: "conv-skip-1", pid: 8501, status: "idle", hasPendingInput: true, accountEmail: "b@ex.com"),
            AntigravityHerdrPane(paneID: "p2", conversationID: "conv-skip-2", pid: 8502, status: "idle", accountEmail: "b@ex.com"),
        ]))
        await h.herdr.setPostResumeEmail("a@ex.com")
        _ = await h.coordinator.requestSwitch(toSlot: 1, source: .manual)

        // Restore slot 2 and clear p1's draft; p1's preserved Continue must still fire.
        _ = try await h.vault.switchTo(slot: 2)
        await h.herdr.setInspection(.init(available: true, panes: [
            AntigravityHerdrPane(paneID: "p1", conversationID: "conv-skip-1", pid: 8501, status: "idle", accountEmail: "b@ex.com")
        ]))
        h.clock.withLock { $0.addTimeInterval(30) }
        await h.coordinator.refreshSessionState()
        #expect(await h.herdr.recordedSubmittedPrompts().map(\.paneID) == ["p1"])
    }

    @Test("Aborted quota relaunch timeout unfreezes recovery without Continue on source account")
    func abortedQuotaRelaunchTimeoutUnfreezesRecovery() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        h.cli.setPIDs([8601])
        let pane = AntigravityHerdrPane(paneID: "p1", conversationID: "conv-qrelaunch", pid: 8601, status: "idle", accountEmail: "a@ex.com")
        await h.herdr.setInspection(.init(available: true, panes: [pane]))
        await h.herdr.setUncertainExit("p1")
        let failed = await h.coordinator.requestSwitch(toSlot: 2, source: .automatic(trigger: "quota-exhausted"))
        guard case .failed = failed else {
            Issue.record("Expected aborted stop, got \(failed)")
            return
        }

        // Pane exits and relaunches, but checkConversations times out leaving waitForExitUntil == nil and awaitingPrompt == nil.
        h.cli.setPIDs([])
        await h.herdr.setInspection(.init(available: true, panes: []))
        await h.herdr.hideLaunchedPanes()
        await h.coordinator.refreshSessionState()
        #expect(await h.coordinator.hasDurableRecovery)

        // Pane later reappears on the still-exhausted source account; recovery must unfreeze without sending Continue.
        await h.herdr.setInspection(.init(available: true, panes: [pane]))
        await h.coordinator.refreshSessionState()
        #expect(!(await h.coordinator.hasDurableRecovery))
        #expect(await h.herdr.recordedSubmittedPrompts().isEmpty)
    }

    @Test("Committed switch timeout with immediately non-idle pane unfreezes recovery and preserves Continue")
    func committedSwitchTimeoutNonIdleUnfreezesRecovery() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        h.cli.setPIDs([8602])
        await h.herdr.setInspection(.init(available: true, panes: [
            AntigravityHerdrPane(paneID: "p1", conversationID: "conv-post-nonidle", pid: 8602, status: "working", accountEmail: "a@ex.com")
        ]))
        await h.herdr.hideLaunchedPanes()
        await h.herdr.setPostResumeEmail("b@ex.com")
        let switched = await h.coordinator.requestSwitch(toSlot: 2, source: .manual)
        guard case .switched(let res) = switched else {
            Issue.record("Expected switch to succeed, got \(switched)")
            return
        }
        #expect(res.failedPaneIDs == ["p1"])
        #expect(await h.coordinator.hasDurableRecovery)

        // While the pane is idle before retry.next elapses, recovery must stay active (do not set awaitingPrompt).
        await h.herdr.setInspection(.init(available: true, panes: [
            AntigravityHerdrPane(paneID: "p1", conversationID: "conv-post-nonidle", pid: 8603, status: "idle", accountEmail: "b@ex.com")
        ]))
        await h.coordinator.refreshSessionState()
        #expect(await h.coordinator.hasDurableRecovery)
        #expect(await h.herdr.recordedSubmittedPrompts().isEmpty)

        // Pane becomes visible immediately in a non-idle state before retry.next elapses.
        await h.herdr.setInspection(.init(available: true, panes: [
            AntigravityHerdrPane(paneID: "p1", conversationID: "conv-post-nonidle", pid: 8603, status: "working", accountEmail: "b@ex.com")
        ]))
        await h.coordinator.refreshSessionState()
        #expect(!(await h.coordinator.hasDurableRecovery))
        #expect(await h.herdr.recordedSubmittedPrompts().isEmpty)

        // Once the pane turns idle and retry delay elapses, Continue still fires.
        await h.herdr.setInspection(.init(available: true, panes: [
            AntigravityHerdrPane(paneID: "p1", conversationID: "conv-post-nonidle", pid: 8603, status: "idle", accountEmail: "b@ex.com")
        ]))
        h.clock.withLock { $0.addTimeInterval(30) }
        await h.coordinator.refreshSessionState()
        #expect(await h.herdr.recordedSubmittedPrompts().map(\.text) == ["Continue"])
    }

    @Test func manualReviewWithSettingsFileStaysOpenWhileOthersSwitch() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        var kept = AntigravityHerdrPane(paneID: "p1", conversationID: "kept", status: "idle",
                                        extraArgs: ["--settings", "own.json"])
        kept.modeExplicitlyManual = true
        let moved = AntigravityHerdrPane(paneID: "p2", conversationID: "moved", status: "idle")
        await h.herdr.setInspection(.init(available: true, panes: [kept, moved]))
        await h.herdr.setPostResumeEmail("b@ex.com")
        guard case .switched(let result) = await h.coordinator.requestSwitch(toSlot: 2, source: .manual) else {
            Issue.record("The switch did not go through")
            return
        }
        #expect(result.warnings.contains { $0.contains("p1") })
        #expect(await h.herdr.recordedStopCalls().map(\.paneIDs) == [["p2"]])
        #expect(try await h.vault.liveCredentialPayload()?.canonicalEmail == "b@ex.com")
    }

    @Test func heldSessionsRefuseASwitchUntilTheirHolderDies() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        let pane = AntigravityHerdrPane(paneID: "p1", conversationID: "work", pid: 42, status: "working")
        h.cli.setPIDs([42])
        await h.herdr.setInspection(.init(available: true, panes: [pane]))
        await h.herdr.setPostResumeEmail("b@ex.com")
        let coordinator = h.freshCoordinator()

        let holder = try SessionsHolder(h.lockURL)
        #expect(await coordinator.requestSwitch(toSlot: 2, source: .manual).refusal == .busy)
        #expect(await h.herdr.recordedStopCalls().isEmpty)
        #expect(await h.herdr.recordedSubmittedPrompts().isEmpty)
        #expect(try await h.vault.liveCredentialPayload()?.canonicalEmail == "a@ex.com")

        holder.die()
        #expect(await coordinator.requestSwitch(toSlot: 2, source: .manual).refusal == nil)
        #expect(try await h.vault.liveCredentialPayload()?.canonicalEmail == "b@ex.com")
    }

    @Test func heldSessionsAreNotRecovered() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        let pane = AntigravityHerdrPane(paneID: "p1", conversationID: "work", status: "idle")
        await h.herdr.setInspection(.init(available: true, panes: [pane]))
        await h.herdr.setFailNextResume(true)
        let coordinator = h.freshCoordinator()
        await coordinator.requestSwitch(toSlot: 2, source: .manual)
        await h.herdr.setFailNextResume(false)
        await h.herdr.setPostResumeEmail("b@ex.com")
        h.clock.withLock { $0.addTimeInterval(30) }

        let holder = try SessionsHolder(h.lockURL)
        await coordinator.refreshSessionState()
        #expect(await h.herdr.recordedLaunchedPanes().count == 1)
        holder.die()
        await coordinator.refreshSessionState()
        #expect(await h.herdr.recordedLaunchedPanes().count == 2)
    }

    @Test func heldSessionsGetNoTimerLine() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        let pane = AntigravityHerdrPane(paneID: "p1", conversationID: "work", status: "idle")
        await h.herdr.setInspection(.init(available: true, panes: [pane]))
        await h.herdr.setPostResumeEmail("b@ex.com")
        await h.herdr.setSchedules([
            .init(conversationID: "work", step: 10, startedAt: h.clock.withLock { $0 }, cron: nil,
                  durationSeconds: 10, remainingIterations: nil, prompt: "Check download")
        ])
        let coordinator = h.freshCoordinator()
        await coordinator.requestSwitch(toSlot: 2, source: .manual)
        h.clock.withLock { $0.addTimeInterval(11) }

        let holder = try SessionsHolder(h.lockURL)
        await coordinator.deliverDueTimers()
        #expect(await h.herdr.recordedSubmittedPrompts().isEmpty)
        holder.die()
        await coordinator.deliverDueTimers()
        #expect(await h.herdr.recordedSubmittedPrompts().count == 1)
    }

    @Test func typedLinesAreKeptAcrossRestart() async throws {
        let h = try await CoordinatorHarness()
        defer { h.cleanup() }
        let pane = AntigravityHerdrPane(paneID: "p1", conversationID: "work", status: "working")
        await h.herdr.setInspection(.init(available: true, panes: [pane]))
        await h.herdr.setPostResumeEmail("b@ex.com")
        await h.coordinator.requestSwitch(toSlot: 2, source: .manual)

        let typed = await h.freshCoordinator().typed
        #expect(typed.map(\.conversation) == ["work"])
        // `printf Continue | shasum -a 256`
        #expect(typed.first?.sha256 == "31fbef162594de01bab0cd525c51f74de7bcb15063029fa1a54b2cf5944c80d8")
    }
}
