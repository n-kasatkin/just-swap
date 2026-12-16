import Foundation

// MARK: - Coordinator Result & Outcome

public struct AntigravityCoordinatedSwitchResult: Sendable, Equatable {
    public var switchResult: AntigravitySwitchResult
    public var source: AntigravitySwitchSource
    public var warnings: [String]
    public var fullyVerified: Bool
    public var restartedCount: Int
    public var failedPaneIDs: [String]

    public init(
        switchResult: AntigravitySwitchResult,
        source: AntigravitySwitchSource = .manual,
        warnings: [String] = [],
        fullyVerified: Bool = true,
        restartedCount: Int = 0,
        failedPaneIDs: [String] = []
    ) {
        self.switchResult = switchResult
        self.source = source
        self.warnings = warnings
        self.fullyVerified = fullyVerified
        self.restartedCount = restartedCount
        self.failedPaneIDs = failedPaneIDs
    }
}

public enum AntigravitySwitchOutcome: Sendable, Equatable {
    case switched(AntigravityCoordinatedSwitchResult)
    case deferred(reason: String, runningPIDs: [Int32], pending: AntigravityPendingSwitch?)
    case supersededByManual
    case noChange(reason: String)
    case failed(String)
}

// MARK: - Serialized Switch Coordinator

/// Serializes all Antigravity account switches (both automatic and manual) and all Herdr
/// session restarts through one actor so manual choices supersede pending automatic ones,
/// disabling autoswitch cancels pending automatic changes, and every commit revalidates
/// the target slot, policy, and live sessions first.
public actor AntigravitySwitchCoordinator {
    private struct RetainedFailure: Sendable, Equatable {
        var pane: AntigravityHerdrPane
        var targetSlot: Int
        var targetEmail: String
        var reason: String
    }

    private struct VerifiedBinding: Sendable, Equatable {
        var slot: Int?
        var email: String
    }

    public nonisolated let vault: AntigravityVault
    public nonisolated let cli: any AntigravityCLIProtocol
    public nonisolated let herdrRestarter: any AntigravityHerdrRestarting
    private let usageStore: AntigravityUsageStore?
    private let inFlightSubagentsProvider: @Sendable (String) -> [AntigravityInFlightSubagent]
    private let exitGraceAttempts: Int
    private let exitGraceInterval: Duration
    private let now: @Sendable () -> Date

    private var pendingReselect: (@Sendable () async throws -> Int?)?
    private var pendingSwitch: AntigravityPendingSwitch? {
        didSet { if pendingSwitch == nil { pendingReselect = nil } }
    }
    private var isEvaluatingPending = false
    private var failedResumeByPaneID: [String: RetainedFailure] = [:]
    private var verifiedBySessionID: [String: VerifiedBinding] = [:]
    private var lastPublishedState = AntigravitySwitchCoordinatorState()
    private var subscribers: [UUID: AsyncStream<AntigravitySwitchCoordinatorState>.Continuation] = [:]
    private var onStateChange: (@Sendable (AntigravitySwitchCoordinatorState) async -> Void)?

    public init(
        vault: AntigravityVault,
        cli: any AntigravityCLIProtocol = AntigravityCLI(),
        herdrRestarter: any AntigravityHerdrRestarting = AntigravityHerdrRestarter(),
        usageStore: AntigravityUsageStore? = nil,
        subagentTracker: AntigravitySubagentTracker = AntigravitySubagentTracker(),
        inFlightSubagents: (@Sendable (String) -> [AntigravityInFlightSubagent])? = nil,
        exitGraceAttempts: Int = 10,
        exitGraceInterval: Duration = .milliseconds(200),
        now: @escaping @Sendable () -> Date = { Date() },
        onStateChange: (@Sendable (AntigravitySwitchCoordinatorState) async -> Void)? = nil
    ) {
        self.vault = vault
        self.cli = cli
        self.herdrRestarter = herdrRestarter
        self.usageStore = usageStore
        if let inFlightSubagents {
            self.inFlightSubagentsProvider = inFlightSubagents
        } else {
            self.inFlightSubagentsProvider = { convID in
                subagentTracker.inFlightSubagents(parentConversationID: convID, now: now())
            }
        }
        self.exitGraceAttempts = max(1, exitGraceAttempts)
        self.exitGraceInterval = exitGraceInterval
        self.now = now
        self.onStateChange = onStateChange
    }

    public func currentState() -> AntigravitySwitchCoordinatorState {
        lastPublishedState
    }

    public func stateStream() -> AsyncStream<AntigravitySwitchCoordinatorState> {
        let id = UUID()
        let current = lastPublishedState
        return AsyncStream { continuation in
            subscribers[id] = continuation
            continuation.yield(current)
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeSubscriber(id) }
            }
        }
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers.removeValue(forKey: id)
    }

    /// Reconciles actual vault + live session state after app restart before any new action.
    @discardableResult
    public func reconcileOnStartup() async -> AntigravitySwitchCoordinatorState {
        pendingSwitch = nil
        failedResumeByPaneID = [:]
        verifiedBySessionID = [:]
        return await refreshSessionState()
    }

    /// Inspects current launch default and running sessions without mutating Keychain.
    @discardableResult
    public func refreshSessionState() async -> AntigravitySwitchCoordinatorState {
        let vaultState = (try? await vault.loadState()) ?? AntigravityVault.VaultState()
        let settings = (try? await vault.loadSettings()) ?? .defaults
        let runningPIDs = cli.runningAgyPIDs()
        let herdr = await herdrRestarter.inspectAgyPanes()
        let snapshot = buildState(
            vaultState: vaultState,
            settings: settings,
            runningPIDs: runningPIDs,
            herdr: herdr,
            switchingPaneIDs: [],
            delayReason: pendingSwitch?.reason
        )
        await publish(snapshot)
        return snapshot
    }

    /// Requests a switch to `targetSlot` from either `.automatic(trigger:)` or `.manual`.
    @discardableResult
    public func requestSwitch(
        toSlot targetSlot: Int,
        source: AntigravitySwitchSource,
        emergencyQuotaInterrupt: Bool = false,
        reselect: (@Sendable () async throws -> Int?)? = nil
    ) async -> AntigravitySwitchOutcome {
        if isEvaluatingPending && source.isAutomatic { return .noChange(reason: "commit-in-progress") }
        // A manual selection supersedes any pending automatic switch;
        // an automatic decision never overrides a pending manual selection.
        if source.isAutomatic, let pending = pendingSwitch, !pending.source.isAutomatic {
            _ = await refreshSessionState()
            return .supersededByManual
        }

        if !source.isAutomatic {
            if let old = pendingSwitch, old.source.isAutomatic {
                await vault.appendLog(
                    level: "INFO",
                    message: "Manual switch to slot \(targetSlot) superseded pending automatic switch to slot \(old.targetSlot)"
                )
            }
            // User explicitly initiated a manual switch: clear prior auto-retry pause.
            failedResumeByPaneID.removeAll()
        }

        guard let target = await validateTarget(slot: targetSlot, source: source) else {
            if pendingSwitch?.targetSlot == targetSlot {
                pendingSwitch = nil
            }
            _ = await refreshSessionState()
            return .failed("Target slot \(targetSlot) is unavailable or missing credentials")
        }

        let candidate = AntigravityPendingSwitch(
            targetSlot: target.number,
            targetEmail: target.email,
            source: source,
            reason: "Preparing switch to slot \(target.number)",
            queuedAt: pendingSwitch?.targetSlot == target.number && pendingSwitch?.source == source
                ? (pendingSwitch?.queuedAt ?? now())
                : now(),
            emergencyQuotaInterrupt: emergencyQuotaInterrupt
        )
        pendingReselect = reselect
        pendingSwitch = candidate

        return await evaluateAndCommitPending()
    }

    /// Revalidates and advances any pending switch (automatic or manual) if sessions are now safe.
    @discardableResult
    public func reconcileAndProcessPending() async -> AntigravitySwitchOutcome? {
        guard !isEvaluatingPending else {
            return .noChange(reason: "commit-in-progress")
        }
        guard pendingSwitch != nil else {
            _ = await refreshSessionState()
            return nil
        }
        return await evaluateAndCommitPending()
    }

    /// Cancels a pending automatic switch (for example when autoswitch is disabled).
    /// Leaves a pending manual switch intact.
    public func cancelPendingAutomaticSwitch(reason: String = "Autoswitch disabled") async {
        guard let pending = pendingSwitch, pending.source.isAutomatic else {
            _ = await refreshSessionState()
            return
        }
        pendingSwitch = nil
        await vault.appendLog(
            level: "INFO",
            message: "Cancelled pending automatic switch to slot \(pending.targetSlot) (\(reason))"
        )
        _ = await refreshSessionState()
    }

    /// User-initiated cancellation of any pending switch (manual or automatic).
    public func cancelPendingSwitch(reason: String = "Cancelled by user") async {
        guard let pending = pendingSwitch else {
            _ = await refreshSessionState()
            return
        }
        pendingSwitch = nil
        let kind = pending.source.isAutomatic ? "automatic" : "manual"
        await vault.appendLog(
            level: "INFO",
            message: "Cancelled pending \(kind) switch to slot \(pending.targetSlot) (\(reason))"
        )
        _ = await refreshSessionState()
    }

    private func checkConversations(
        _ launch: AntigravityHerdrRestartResult, requested: [AntigravityHerdrPane]
    ) async -> (AntigravityHerdrRestartResult, [String: AntigravityHerdrPane]) {
        let inspection = await herdrRestarter.inspectAgyPanes()
        let live = Dictionary(uniqueKeysWithValues: inspection.panes.map { ($0.paneID, $0) })
        var checked = launch
        checked.restartedPanes = []
        var remainingRequested = requested

        for launchedPane in launch.restartedPanes {
            let reqIndex = remainingRequested.firstIndex(where: { $0.paneID == launchedPane.paneID })
                ?? remainingRequested.firstIndex(where: {
                    guard let conv = launchedPane.conversationID, !conv.isEmpty else { return false }
                    return $0.conversationID == conv
                })
            guard let idx = reqIndex else { continue }
            let reqPane = remainingRequested.remove(at: idx)
            var resolvedPane = reqPane
            resolvedPane.paneID = launchedPane.paneID

            if let observed = live[resolvedPane.paneID]?.conversationID, observed != reqPane.conversationID {
                let reason = "Herdr pane \(resolvedPane.paneID) opened another conversation. Close it before recovery."
                checked.failedPanes.append(AntigravityHerdrPaneFailure(pane: resolvedPane, reason: reason))
                checked.warnings.append(reason)
            } else {
                checked.restartedPanes.append(resolvedPane)
            }
        }
        return (checked, live)
    }

    /// User-initiated resume for a Herdr session that previously failed or needs recovery.
    @discardableResult
    public func resumeSession(id: String) async -> AntigravityHerdrRestartResult {
        guard !isEvaluatingPending else {
            return AntigravityHerdrRestartResult(warnings: ["Switch already in progress"])
        }
        isEvaluatingPending = true
        defer { isEvaluatingPending = false }

        let vaultState = (try? await vault.loadState()) ?? AntigravityVault.VaultState()
        let settings = (try? await vault.loadSettings()) ?? .defaults
        let activeAccount = vaultState.activeAccountNumber.flatMap { num in
            vaultState.accounts.first(where: { $0.number == num })
        }

        let paneID: String
        if id.hasPrefix("herdr:") {
            paneID = String(id.dropFirst("herdr:".count))
        } else {
            paneID = id
        }

        let inspection = await herdrRestarter.inspectAgyPanes()
        let livePane = inspection.panes.first(where: { $0.paneID == paneID })
        let retained = failedResumeByPaneID[paneID]

        if let retained, let livePane, livePane.conversationID != retained.pane.conversationID {
            return AntigravityHerdrRestartResult(warnings: [retained.reason])
        }

        guard let paneToResume: AntigravityHerdrPane = {
            if let livePane {
                if livePane.hasExactConversationID {
                    return livePane
                }
                if let retainedConv = retained?.pane.conversationID {
                    var copy = livePane
                    copy.conversationID = retainedConv
                    return copy
                }
                return livePane
            }
            if let retained {
                // Pane exited after failed resume; force idle so user-initiated recovery can relaunch by exact ID.
                var copy = retained.pane
                copy.status = "idle"
                copy.hasPendingInput = false
                return copy
            }
            return nil
        }() else {
            let msg = "Herdr session \(paneID) is no longer available to resume"
            await vault.appendLog(level: "WARNING", message: msg)
            _ = await refreshSessionState()
            return AntigravityHerdrRestartResult(warnings: [msg])
        }

        guard paneToResume.hasExactConversationID else {
            let msg = "Cannot resume Herdr pane \(paneID): missing exact conversation ID"
            await vault.appendLog(level: "WARNING", message: msg)
            _ = await refreshSessionState()
            return AntigravityHerdrRestartResult(
                blockedPanes: [AntigravityHerdrPaneFailure(pane: paneToResume, reason: msg)],
                warnings: [msg]
            )
        }

        let runningPIDs = cli.runningAgyPIDs()
        await publish(buildState(
            vaultState: vaultState,
            settings: settings,
            runningPIDs: runningPIDs,
            herdr: inspection,
            switchingPaneIDs: [paneID],
            delayReason: nil
        ))

        let launch = livePane == nil
            ? await herdrRestarter.launchAgyPanes([paneToResume])
            : await herdrRestarter.resumeAgyPanes([paneToResume])
        let (result, postByID) = await checkConversations(launch, requested: [paneToResume])

        if let resumedPane = result.restartedPanes.first(where: {
            $0.paneID == paneID || ($0.conversationID != nil && $0.conversationID == paneToResume.conversationID)
        }) {
            let activePaneID = resumedPane.paneID
            failedResumeByPaneID.removeValue(forKey: paneID)
            failedResumeByPaneID.removeValue(forKey: activePaneID)
            let sessionID = "herdr:\(activePaneID)"
            if let activeAccount, postByID[activePaneID]?.conversationID == paneToResume.conversationID,
               paneMatchesTargetAccount(postByID[activePaneID], targetEmail: activeAccount.email, accounts: vaultState.accounts) {
                verifiedBySessionID[sessionID] = VerifiedBinding(slot: activeAccount.number, email: activeAccount.email)
                await vault.appendLog(
                    level: "INFO",
                    message: "User-initiated resume verified Herdr pane \(activePaneID) on slot \(activeAccount.number)"
                )
            } else {
                verifiedBySessionID.removeValue(forKey: sessionID)
                await vault.appendLog(
                    level: "WARNING",
                    message: "User-initiated resume relaunched Herdr pane \(activePaneID), but conversation or account identity is unverified"
                )
            }
        } else if let failure = result.failedPanes.first(where: {
            $0.pane.paneID == paneID || ($0.pane.conversationID != nil && $0.pane.conversationID == paneToResume.conversationID)
        }) {
            failedResumeByPaneID[paneID] = RetainedFailure(
                pane: paneToResume,
                targetSlot: activeAccount?.number ?? retained?.targetSlot ?? 0,
                targetEmail: activeAccount?.email ?? retained?.targetEmail ?? "",
                reason: failure.reason
            )
            await vault.appendLog(level: "WARNING", message: failure.reason)
        }

        _ = await refreshSessionState()
        return result
    }

    // MARK: - Core Revalidation & Commit

    private func evaluateAndCommitPending() async -> AntigravitySwitchOutcome {
        guard !isEvaluatingPending else {
            return .noChange(reason: "commit-in-progress")
        }
        isEvaluatingPending = true
        defer { isEvaluatingPending = false }

        guard var pending = pendingSwitch else {
            return .noChange(reason: "no-pending-switch")
        }

        let settings = (try? await vault.loadSettings()) ?? .defaults
        let vaultState: AntigravityVault.VaultState
        do {
            vaultState = try await vault.loadState()
        } catch {
            return .failed(error.localizedDescription)
        }

        // Revalidate target slot before committing.
        guard let target = await validateTarget(slot: pending.targetSlot, source: pending.source, state: vaultState) else {
            if pendingSwitch?.targetSlot == pending.targetSlot && pendingSwitch?.source == pending.source {
                pendingSwitch = nil
            }
            await vault.appendLog(
                level: "WARNING",
                message: "Cancelled pending switch to slot \(pending.targetSlot): target is no longer eligible"
            )
            await publish(buildState(
                vaultState: vaultState,
                settings: settings,
                runningPIDs: cli.runningAgyPIDs(),
                herdr: await herdrRestarter.inspectAgyPanes(),
                switchingPaneIDs: [],
                delayReason: nil
            ))
            return .failed("Pending target slot \(pending.targetSlot) is no longer available")
        }

        if pending.source.isAutomatic && target.number == vaultState.activeAccountNumber {
            if pendingSwitch?.targetSlot == pending.targetSlot && pendingSwitch?.source == pending.source {
                pendingSwitch = nil
            }
            await publish(buildState(
                vaultState: vaultState,
                settings: settings,
                runningPIDs: cli.runningAgyPIDs(),
                herdr: await herdrRestarter.inspectAgyPanes(),
                switchingPaneIDs: [],
                delayReason: nil
            ))
            return .noChange(reason: "already-active")
        }

        let runningPIDs = cli.runningAgyPIDs()
        let herdr = await herdrRestarter.inspectAgyPanes()
        guard pendingSwitch?.targetSlot == pending.targetSlot && pendingSwitch?.source == pending.source else {
            return .noChange(reason: "pending-superseded")
        }
        let unmanagedPIDs = Self.unmanagedPIDs(runningPIDs: runningPIDs, herdrPanes: herdr.panes)
        let hasAnyRunning = !runningPIDs.isEmpty || !herdr.panes.isEmpty

        // Evaluate policy.
        switch settings.liveProcessPolicy {
        case .unknown(let raw):
            let reason = "Unknown running-sessions policy '\(raw)' — deferring change safely"
            pending.reason = reason
            pendingSwitch = pending
            await publish(buildState(
                vaultState: vaultState,
                settings: settings,
                runningPIDs: runningPIDs,
                herdr: herdr,
                switchingPaneIDs: [],
                delayReason: reason
            ))
            return .deferred(reason: reason, runningPIDs: runningPIDs, pending: pending)

        case .waitUntilClosed:
            if hasAnyRunning {
                let count = max(runningPIDs.count, herdr.panes.count)
                let reason = "Waiting until \(count) running agy session(s) close"
                pending.reason = reason
                pendingSwitch = pending
                await publish(buildState(
                    vaultState: vaultState,
                    settings: settings,
                    runningPIDs: runningPIDs,
                    herdr: herdr,
                    switchingPaneIDs: [],
                    delayReason: reason
                ))
                return .deferred(reason: reason, runningPIDs: runningPIDs, pending: pending)
            }
            return await commitSwitch(
                target: target,
                pending: pending,
                settings: settings,
                vaultState: vaultState,
                herdrPanesToResume: []
            )

        case .newSessionsOnly:
            if hasAnyRunning {
                let count = max(runningPIDs.count, herdr.panes.count)
                let reason = "Shared Keychain isolation is unavailable while \(count) agy session(s) are running; waiting for closure"
                pending.reason = reason
                pendingSwitch = pending
                await publish(buildState(
                    vaultState: vaultState,
                    settings: settings,
                    runningPIDs: runningPIDs,
                    herdr: herdr,
                    switchingPaneIDs: [],
                    delayReason: reason
                ))
                return .deferred(reason: reason, runningPIDs: runningPIDs, pending: pending)
            }
            return await commitSwitch(
                target: target,
                pending: pending,
                settings: settings,
                vaultState: vaultState,
                herdrPanesToResume: []
            )

        case .smartSwitch:
            // Stop automatic retries if any pane previously failed resume.
            if !failedResumeByPaneID.isEmpty && pending.source.isAutomatic {
                let ids = failedResumeByPaneID.keys.sorted().joined(separator: ", ")
                let reason = "Automatic resume paused after failure in \(ids); resume manually or cancel"
                pending.reason = reason
                pendingSwitch = pending
                await publish(buildState(
                    vaultState: vaultState,
                    settings: settings,
                    runningPIDs: runningPIDs,
                    herdr: herdr,
                    switchingPaneIDs: [],
                    delayReason: reason
                ))
                return .deferred(reason: reason, runningPIDs: runningPIDs, pending: pending)
            }

            if !hasAnyRunning {
                return await commitSwitch(
                    target: target,
                    pending: pending,
                    settings: settings,
                    vaultState: vaultState,
                    herdrPanesToResume: []
                )
            }

            // Unmanaged terminals (outside Herdr) are treated as unknown and defer changes.
            if !unmanagedPIDs.isEmpty {
                let pidList = unmanagedPIDs.map(String.init).joined(separator: ", ")
                let reason = "Waiting for unmanaged agy terminal(s) (PID \(pidList)) to close"
                pending.reason = reason
                pendingSwitch = pending
                await publish(buildState(
                    vaultState: vaultState,
                    settings: settings,
                    runningPIDs: runningPIDs,
                    herdr: herdr,
                    switchingPaneIDs: [],
                    delayReason: reason
                ))
                return .deferred(reason: reason, runningPIDs: runningPIDs, pending: pending)
            }

            // All running sessions are Herdr panes.
            if !settings.restartHerdrSessions {
                let reason = "Waiting for \(herdr.panes.count) running Herdr agy session(s) to close (Herdr resume is off)"
                pending.reason = reason
                pendingSwitch = pending
                await publish(buildState(
                    vaultState: vaultState,
                    settings: settings,
                    runningPIDs: runningPIDs,
                    herdr: herdr,
                    switchingPaneIDs: [],
                    delayReason: reason
                ))
                return .deferred(reason: reason, runningPIDs: runningPIDs, pending: pending)
            }

            // For non-emergency switches, every pane must be verified idle (never interrupt busy turns).
            if !pending.emergencyQuotaInterrupt {
                let busyPanes = herdr.panes.filter { !$0.isVerifiedIdle }
                if !busyPanes.isEmpty {
                    let ids = busyPanes.map(\.paneID).joined(separator: ", ")
                    let reason = "Waiting for busy session(s) to finish turn (\(ids))"
                    pending.reason = reason
                    pendingSwitch = pending
                    await publish(buildState(
                        vaultState: vaultState,
                        settings: settings,
                        runningPIDs: runningPIDs,
                        herdr: herdr,
                        switchingPaneIDs: [],
                        delayReason: reason
                    ))
                    return .deferred(reason: reason, runningPIDs: runningPIDs, pending: pending)
                }
            }

            // Every pane must carry an exact conversation ID (missing ID blocks restart).
            let missingIDPanes = herdr.panes.filter { !$0.hasExactConversationID }
            if !missingIDPanes.isEmpty {
                let ids = missingIDPanes.map(\.paneID).joined(separator: ", ")
                let reason = "Blocked: Herdr pane(s) missing exact conversation ID (\(ids))"
                pending.reason = reason
                pendingSwitch = pending
                await publish(buildState(
                    vaultState: vaultState,
                    settings: settings,
                    runningPIDs: runningPIDs,
                    herdr: herdr,
                    switchingPaneIDs: [],
                    delayReason: reason
                ))
                return .deferred(reason: reason, runningPIDs: runningPIDs, pending: pending)
            }

            // For non-emergency switches, also wait while any pane has active in-flight subagents.
            if !pending.emergencyQuotaInterrupt {
                let panesWithSubagents = herdr.panes.filter { pane in
                    guard let convID = pane.conversationID else { return false }
                    return !inFlightSubagentsProvider(convID).isEmpty
                }
                if !panesWithSubagents.isEmpty {
                    let reason = "Waiting for active subagents to finish"
                    pending.reason = reason
                    pendingSwitch = pending
                    await publish(buildState(
                        vaultState: vaultState,
                        settings: settings,
                        runningPIDs: runningPIDs,
                        herdr: herdr,
                        switchingPaneIDs: [],
                        delayReason: reason
                    ))
                    return .deferred(reason: reason, runningPIDs: runningPIDs, pending: pending)
                }
            }

            // All panes are ready to switch and resume!
            return await commitSwitch(
                target: target,
                pending: pending,
                settings: settings,
                vaultState: vaultState,
                herdrPanesToResume: herdr.panes
            )
        }
    }

    private func commitSwitch(
        target initialTarget: AntigravityVault.StoredAccount,
        pending: AntigravityPendingSwitch,
        settings: AntigravitySettings,
        vaultState: AntigravityVault.VaultState,
        herdrPanesToResume: [AntigravityHerdrPane]
    ) async -> AntigravitySwitchOutcome {
        var target = initialTarget
        let reselect = pendingReselect
        var stopped: [AntigravityHerdrPane] = []
        func abort(_ reason: String) async -> AntigravitySwitchOutcome {
            if pendingSwitch == pending { pendingSwitch = nil }
            var warnings = [reason]
            if !stopped.isEmpty {
                let launch = await herdrRestarter.launchAgyPanes(stopped)
                let (restored, _) = await checkConversations(launch, requested: stopped)
                for failure in restored.failedPanes + restored.blockedPanes {
                    warnings.append(failure.reason)
                    if let original = vaultState.accounts.first(where: { $0.number == vaultState.activeAccountNumber }) {
                        failedResumeByPaneID[failure.pane.paneID] = RetainedFailure(
                            pane: failure.pane, targetSlot: original.number, targetEmail: original.email, reason: failure.reason
                        )
                    }
                }
            }
            let message = warnings.joined(separator: " · ")
            await vault.appendLog(level: "WARNING", message: message)
            _ = await refreshSessionState()
            return .failed(message)
        }

        struct InterruptedPaneSnapshot: Sendable {
            var wasWorking: Bool
            var inFlightSubagents: [AntigravityInFlightSubagent]
        }
        var interruptedByPaneID: [String: InterruptedPaneSnapshot] = [:]
        var interruptedByConversationID: [String: InterruptedPaneSnapshot] = [:]
        if pending.emergencyQuotaInterrupt {
            for pane in herdrPanesToResume {
                let subagents = pane.conversationID.map(inFlightSubagentsProvider) ?? []
                let snapshot = InterruptedPaneSnapshot(
                    wasWorking: !pane.isVerifiedIdle,
                    inFlightSubagents: subagents
                )
                interruptedByPaneID[pane.paneID] = snapshot
                if let convID = pane.conversationID, !convID.isEmpty {
                    interruptedByConversationID[convID] = snapshot
                }
            }
        }

        let switchingIDs = Set(herdrPanesToResume.map(\.paneID))
        if !switchingIDs.isEmpty {
            await publish(buildState(
                vaultState: vaultState,
                settings: settings,
                runningPIDs: cli.runningAgyPIDs(),
                herdr: AntigravityHerdrInspection(available: true, panes: herdrPanesToResume),
                switchingPaneIDs: switchingIDs,
                delayReason: nil
            ))
            guard pendingSwitch == pending else { return .noChange(reason: "pending-superseded") }
            let result = await herdrRestarter.stopAgyPanes(
                herdrPanesToResume,
                allowInterruptWorking: pending.emergencyQuotaInterrupt
            )
            stopped = result.restartedPanes
            guard stopped.count == herdrPanesToResume.count else {
                return await abort(result.warnings.first ?? "Could not stop every Herdr session")
            }

            // Allow a brief grace period for exiting agy processes to disappear from `ps`.
            if !cli.runningAgyPIDs().isEmpty {
                for _ in 0..<exitGraceAttempts {
                    if Task.isCancelled { break }
                    if exitGraceInterval > .zero {
                        try? await Task.sleep(for: exitGraceInterval)
                    }
                    if Task.isCancelled || cli.runningAgyPIDs().isEmpty {
                        break
                    }
                }
            }
        }

        guard pendingSwitch == pending, cli.runningAgyPIDs().isEmpty else {
            return await abort("Switch cancelled or agy still running")
        }
        if let reselect {
            do {
                guard let slot = try await reselect(),
                      let selected = await validateTarget(slot: slot, source: pending.source) else {
                    return await abort("No eligible account after quota refresh")
                }
                target = selected
            } catch {
                return await abort(error.localizedDescription)
            }
        }
        guard (try? await vault.loadSettings()) == settings,
              pendingSwitch == pending, !Task.isCancelled, cli.runningAgyPIDs().isEmpty else {
            return await abort("Switch cancelled because settings or sessions changed")
        }

        let switchResult: AntigravitySwitchResult
        do {
            switchResult = try await vault.switchTo(
                slot: target.number,
                force: false,
                trigger: pending.source.trigger,
                recordHistory: false
            )
        } catch {
            return await abort("Switch to slot \(target.number) failed: \(error.localizedDescription)")
        }

        // Clear this pending switch immediately after vault.switchTo succeeds so no
        // concurrent timer tick or reentrant caller can ever re-trigger the same switch
        // while Herdr panes are restarting.
        if pendingSwitch?.targetSlot == pending.targetSlot && pendingSwitch?.source == pending.source {
            pendingSwitch = nil
        }

        var combinedWarnings = switchResult.warnings
        var fullyVerified = true
        var restartedCount = 0
        var failedPaneIDs: [String] = []

        if !herdrPanesToResume.isEmpty {
            let launch = await herdrRestarter.launchAgyPanes(stopped)
            let (restart, postByID) = await checkConversations(launch, requested: stopped)
            restartedCount = restart.restartedCount
            for pane in restart.restartedPanes {
                failedResumeByPaneID.removeValue(forKey: pane.paneID)
                if let convID = pane.conversationID {
                    for (oldID, retained) in failedResumeByPaneID where retained.pane.conversationID == convID {
                        failedResumeByPaneID.removeValue(forKey: oldID)
                    }
                }
                let sessionID = "herdr:\(pane.paneID)"
                if postByID[pane.paneID]?.conversationID == pane.conversationID,
                   paneMatchesTargetAccount(postByID[pane.paneID], targetEmail: target.email, accounts: vaultState.accounts) {
                    verifiedBySessionID[sessionID] = VerifiedBinding(slot: target.number, email: target.email)
                    await vault.appendLog(
                        level: "INFO",
                        message: "Verified Herdr pane \(pane.paneID) on slot \(target.number)"
                    )
                } else {
                    verifiedBySessionID.removeValue(forKey: sessionID)
                    fullyVerified = false
                    let msg = "Resumed Herdr pane \(pane.paneID), but conversation or account identity is unverified"
                    combinedWarnings.append(msg)
                    await vault.appendLog(level: "WARNING", message: msg)
                }
            }

            for failure in restart.failedPanes + restart.blockedPanes {
                fullyVerified = false
                failedPaneIDs.append(failure.pane.paneID)
                failedResumeByPaneID[failure.pane.paneID] = RetainedFailure(
                    pane: failure.pane,
                    targetSlot: target.number,
                    targetEmail: target.email,
                    reason: failure.reason
                )
                verifiedBySessionID.removeValue(forKey: "herdr:\(failure.pane.paneID)")
                combinedWarnings.append(failure.reason)
                await vault.appendLog(level: "WARNING", message: failure.reason)
            }

            // Strictly single-shot auto-continue only for panes that were working or had
            // in-flight subagents when interrupted by an emergency quota switch.
            if pending.emergencyQuotaInterrupt && settings.autoContinueOnQuotaInterrupt {
                for pane in restart.restartedPanes {
                    let snapshot = interruptedByPaneID[pane.paneID]
                        ?? pane.conversationID.flatMap { interruptedByConversationID[$0] }
                    guard let snapshot,
                          snapshot.wasWorking || !snapshot.inFlightSubagents.isEmpty else {
                        continue
                    }
                    let ready = await herdrRestarter.waitForAgentReady(paneID: pane.paneID, timeoutMs: 15_000)
                    guard ready else {
                        let msg = "Resumed Herdr pane \(pane.paneID), but timed out waiting for readiness to auto-continue"
                        combinedWarnings.append(msg)
                        await vault.appendLog(level: "WARNING", message: msg)
                        continue
                    }
                    let prompt = AntigravitySubagentTracker.buildContinuationPrompt(
                        inFlightSubagents: snapshot.inFlightSubagents
                    )
                    do {
                        try await herdrRestarter.submitPrompt(paneID: pane.paneID, text: prompt)
                        let subagentNote = snapshot.inFlightSubagents.isEmpty
                            ? ""
                            : " with \(snapshot.inFlightSubagents.count) interrupted subagent(s)"
                        await vault.appendLog(
                            level: "INFO",
                            message: "Sent auto-continue prompt to Herdr pane \(pane.paneID)\(subagentNote)"
                        )
                    } catch {
                        let msg = "Resumed Herdr pane \(pane.paneID), but failed to send auto-continue prompt: \(error.localizedDescription)"
                        combinedWarnings.append(msg)
                        await vault.appendLog(level: "WARNING", message: msg)
                    }
                }
            }
        }

        let record = AntigravitySwitchRecord(
            date: now(),
            fromSlot: switchResult.fromSlot,
            fromEmail: switchResult.fromEmail,
            toSlot: switchResult.toSlot,
            toEmail: switchResult.toEmail,
            trigger: pending.source.trigger,
            warnings: combinedWarnings
        )
        await vault.appendSwitchRecord(record)

        _ = await refreshSessionState()

        return .switched(AntigravityCoordinatedSwitchResult(
            switchResult: switchResult,
            source: pending.source,
            warnings: combinedWarnings,
            fullyVerified: fullyVerified,
            restartedCount: restartedCount,
            failedPaneIDs: failedPaneIDs
        ))
    }

    // MARK: - Validation & Snapshot Assembly

    private func validateTarget(
        slot: Int,
        source: AntigravitySwitchSource,
        state: AntigravityVault.VaultState? = nil
    ) async -> AntigravityVault.StoredAccount? {
        let vaultState: AntigravityVault.VaultState
        if let state {
            vaultState = state
        } else {
            guard let loaded = try? await vault.loadState() else { return nil }
            vaultState = loaded
        }
        guard let acct = vaultState.accounts.first(where: { $0.number == slot }) else {
            return nil
        }
        guard await vault.hasBackup(slot: acct.number, email: acct.email) else {
            return nil
        }
        if source.isAutomatic {
            if acct.disabled { return nil }
            if let usageStore {
                let entry = await usageStore.entry(for: acct.email)
                if entry.quarantine != nil { return nil }
            }
        }
        return acct
    }

    private func buildState(
        vaultState: AntigravityVault.VaultState,
        settings: AntigravitySettings,
        runningPIDs: [Int32],
        herdr: AntigravityHerdrInspection,
        switchingPaneIDs: Set<String>,
        delayReason: String?
    ) -> AntigravitySwitchCoordinatorState {
        let activeAcct = vaultState.activeAccountNumber.flatMap { num in
            vaultState.accounts.first(where: { $0.number == num })
        }
        let accountsByEmail = Dictionary(
            uniqueKeysWithValues: vaultState.accounts.map { ($0.email.lowercased(), $0) }
        )
        let unmanagedPIDs = Self.unmanagedPIDs(runningPIDs: runningPIDs, herdrPanes: herdr.panes)

        var sessions: [AntigravitySessionSnapshot] = []
        var seenPaneIDs: Set<String> = []

        for pane in herdr.panes {
            seenPaneIDs.insert(pane.paneID)
            let sessionID = "herdr:\(pane.paneID)"
            let failure = failedResumeByPaneID[pane.paneID]
            let verifiedBinding = verifiedBindingFor(pane: pane, sessionID: sessionID, accountsByEmail: accountsByEmail)

            let state: AntigravitySessionState
            let reason: String?
            let canResume: Bool

            if switchingPaneIDs.contains(pane.paneID) {
                state = .switching
                reason = "Resuming pane \(pane.paneID) with exact conversation ID"
                canResume = false
            } else if let failure {
                state = .actionRequired
                reason = failure.reason
                canResume = failure.pane.hasExactConversationID && pane.conversationID == failure.pane.conversationID
            } else if !pane.isVerifiedIdle {
                state = .busy
                reason = pane.blockReason
                canResume = false
            } else if !pane.hasExactConversationID {
                state = .unverified
                reason = "Missing exact conversation ID"
                canResume = false
            } else if pendingSwitch != nil {
                state = .waiting
                reason = delayReason ?? "Waiting to switch"
                canResume = false
            } else if verifiedBinding != nil {
                state = .verified
                reason = nil
                canResume = false
            } else {
                state = .unverified
                reason = "Idle; session account identity not verified"
                canResume = settings.liveProcessPolicy == .smartSwitch && pane.hasExactConversationID
            }

            sessions.append(AntigravitySessionSnapshot(
                id: sessionID,
                label: "Herdr \(pane.paneID)",
                managedByHerdr: true,
                paneID: pane.paneID,
                pid: pane.pid,
                conversationID: failure?.pane.conversationID ?? pane.conversationID,
                verifiedSlot: verifiedBinding?.slot,
                verifiedEmail: verifiedBinding?.email,
                pendingTargetSlot: pendingSwitch?.targetSlot,
                pendingTargetEmail: pendingSwitch?.targetEmail,
                state: state,
                reason: reason,
                canResume: canResume
            ))
        }

        // Retain failed panes that exited so user can still see recovery / exact conversation reference.
        for (paneID, failure) in failedResumeByPaneID.sorted(by: { $0.key < $1.key }) where !seenPaneIDs.contains(paneID) {
            sessions.append(AntigravitySessionSnapshot(
                id: "herdr:\(paneID)",
                label: "Herdr \(paneID)",
                managedByHerdr: true,
                paneID: paneID,
                pid: failure.pane.pid,
                conversationID: failure.pane.conversationID,
                verifiedSlot: nil,
                verifiedEmail: nil,
                pendingTargetSlot: pendingSwitch?.targetSlot,
                pendingTargetEmail: pendingSwitch?.targetEmail,
                state: .actionRequired,
                reason: failure.reason,
                canResume: failure.pane.hasExactConversationID
            ))
        }

        // Unmanaged terminal PIDs running outside Herdr.
        for pid in unmanagedPIDs {
            let reason: String
            if let pending = pendingSwitch {
                reason = pending.reason
            } else {
                reason = "Unmanaged terminal; idle state and account identity cannot be verified"
            }
            sessions.append(AntigravitySessionSnapshot(
                id: "pid:\(pid)",
                label: "Terminal PID \(pid)",
                managedByHerdr: false,
                paneID: nil,
                pid: pid,
                conversationID: nil,
                verifiedSlot: nil,
                verifiedEmail: nil,
                pendingTargetSlot: pendingSwitch?.targetSlot,
                pendingTargetEmail: pendingSwitch?.targetEmail,
                state: pendingSwitch != nil ? .waiting : .unverified,
                reason: reason,
                canResume: false
            ))
        }

        let actionRequiredMsg = sessions.first(where: { $0.state == .actionRequired })?.reason

        return AntigravitySwitchCoordinatorState(
            launchDefaultSlot: activeAcct?.number,
            launchDefaultEmail: activeAcct?.email,
            pendingSwitch: pendingSwitch,
            sessions: sessions,
            delayReason: delayReason ?? pendingSwitch?.reason,
            actionRequiredMessage: actionRequiredMsg
        )
    }

    private static func matchesShortName(_ shortName: String, accountEmail: String) -> Bool {
        let normalizedShort = shortName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedEmail = accountEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedShort.isEmpty, !normalizedEmail.isEmpty else { return false }
        let local = normalizedEmail.split(separator: "@", maxSplits: 1).first.map(String.init) ?? normalizedEmail
        return local == normalizedShort || normalizedEmail == normalizedShort
    }

    private func paneMatchesTargetAccount(
        _ pane: AntigravityHerdrPane?,
        targetEmail: String,
        accounts: [AntigravityVault.StoredAccount]
    ) -> Bool {
        guard let pane else { return false }
        if let observedEmail = pane.accountEmail?.trimmingCharacters(in: .whitespacesAndNewlines),
           !observedEmail.isEmpty {
            return observedEmail.lowercased() == targetEmail.lowercased()
        }
        if let shortName = pane.accountShortName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !shortName.isEmpty {
            let matches = accounts.filter { Self.matchesShortName(shortName, accountEmail: $0.email) }
            return matches.count == 1 && matches[0].email.lowercased() == targetEmail.lowercased()
        }
        return false
    }

    private func verifiedBindingFor(
        pane: AntigravityHerdrPane,
        sessionID: String,
        accountsByEmail: [String: AntigravityVault.StoredAccount]
    ) -> VerifiedBinding? {
        if let email = pane.accountEmail?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty {
            let slot = accountsByEmail[email.lowercased()]?.number
            return VerifiedBinding(slot: slot, email: email)
        }
        if let shortName = pane.accountShortName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !shortName.isEmpty {
            let matches = accountsByEmail.values.filter { Self.matchesShortName(shortName, accountEmail: $0.email) }
            if matches.count == 1, let match = matches.first {
                return VerifiedBinding(slot: match.number, email: match.email)
            }
            if let cached = verifiedBySessionID[sessionID],
               Self.matchesShortName(shortName, accountEmail: cached.email) {
                return cached
            }
            return nil
        }
        return verifiedBySessionID[sessionID]
    }

    /// Identifies running `agy` PIDs that are not accounted for by managed Herdr panes.
    public static func unmanagedPIDs(runningPIDs: [Int32], herdrPanes: [AntigravityHerdrPane]) -> [Int32] {
        guard !runningPIDs.isEmpty else { return [] }
        guard !herdrPanes.isEmpty else { return runningPIDs }

        let knownManagedPIDs = Set(herdrPanes.compactMap(\.pid))
        let panesWithoutPID = herdrPanes.filter { $0.pid == nil }.count
        let unmatched = runningPIDs.filter { !knownManagedPIDs.contains($0) }

        if unmatched.count <= panesWithoutPID {
            return []
        }
        // More running agy processes than Herdr panes can account for.
        return Array(unmatched.dropFirst(panesWithoutPID))
    }

    private func publish(_ state: AntigravitySwitchCoordinatorState) async {
        lastPublishedState = state
        for cont in subscribers.values {
            cont.yield(state)
        }
        if let onStateChange {
            await onStateChange(state)
        }
    }
}
