import Foundation
import Testing
@testable import JustSwapCore

private final class StubCoordinatorCLI: AntigravityCLIProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var pids: [Int32] = []

    func setPIDs(_ newPIDs: [Int32]) {
        lock.lock()
        pids = newPIDs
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
        return pids
    }
}

actor MockHerdrRestarter: AntigravityHerdrRestarting {
    let onStop: @Sendable () -> Void
    init(onStop: @escaping @Sendable () -> Void) { self.onStop = onStop }
    private var inspection = AntigravityHerdrInspection(available: true, panes: [])
    private var postResumeConversation: String?

    func setPostResumeConversation(_ id: String) {
        postResumeConversation = id
    }

    private var postResumeEmail: String?
    private var postResumeShortName: String?
    private var failNextResume = false
    private var resumeCalls: [[String]] = []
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
        inspection.panes.removeAll()
        onStop()
        return AntigravityHerdrRestartResult(restartedPanes: panes)
    }

    func launchAgyPanes(_ panes: [AntigravityHerdrPane]) async -> AntigravityHerdrRestartResult {
        await resumeAgyPanes(panes)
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
        inspection.panes.append(contentsOf: restarted)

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

    init(accounts: [String] = ["a@ex.com", "b@ex.com", "c@ex.com"], settings: AntigravitySettings = .defaults) async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agy-coord-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let keychain = InMemoryAntigravityKeychain()
        let cli = StubCoordinatorCLI()
        let herdr = MockHerdrRestarter { cli.setPIDs([]) }
        let fixedNow = AntigravityISO8601.parse("2026-12-15T12:00:00Z")!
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
            now: { fixedNow }
        )
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: dir)
    }
}

@Suite("Antigravity switch coordinator & policy migration")
struct AntigravitySwitchCoordinatorTests {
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

        // Same for manual resumeSession when post-restart inspection has nil accountEmail.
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
        _ = await h.coordinator.resumeSession(id: "herdr:w1:p1")
        let afterResume = await h.coordinator.currentState()
        #expect(afterResume.sessions.first?.state == .unverified)
        #expect(afterResume.sessions.first?.verifiedSlot == nil)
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
}
