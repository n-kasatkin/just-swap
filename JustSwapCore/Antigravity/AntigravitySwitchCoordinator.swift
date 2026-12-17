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
    private struct RetainedFailure: Codable, Sendable, Equatable {
        var pane: AntigravityHerdrPane
        var targetSlot: Int
        var targetEmail: String
        var reason: String
        var waitForExitUntil: Date?
        var retry = Retry()
        var subagents: [AntigravityInFlightSubagent] = []
        var continueInterrupted = false
        var awaitingPrompt: Bool?
        var capturedAt: Date?

        func canRelaunch(in inspection: AntigravityHerdrInspection, runningPIDs: [Int32], unmanagedPIDs: [Int32]) -> Bool {
            inspection.available && inspection.error == nil && unmanagedPIDs.isEmpty
                && pane.hasExactConversationID && (pane.pid.map { !runningPIDs.contains($0) } ?? true)
                && !inspection.panes.contains { $0.paneID == pane.paneID || $0.conversationID == pane.conversationID }
        }
    }

    private struct Retry: Codable, Sendable, Equatable {
        var attempts = 0
        var next: Date?

        mutating func schedule(after date: Date) {
            let delay = min(300, 10 << min(attempts, 5))
            next = date.addingTimeInterval(TimeInterval(delay))
            attempts += 1
        }
    }

    private struct Account: Codable, Sendable, Equatable {
        var slot: Int
        var email: String
    }

    private struct RestoredTimer: Codable, Equatable, Sendable {
        let root: String
        let schedule: AntigravitySchedule
        var due: Date
        var remaining: Int?

        init?(root: String, schedule: AntigravitySchedule, capturedAt: Date) {
            self.root = root
            self.schedule = schedule
            if let seconds = schedule.durationSeconds {
                due = schedule.startedAt.addingTimeInterval(TimeInterval(seconds))
                remaining = 1
            } else {
                guard let expression = schedule.cron, let next = AntigravityCron(expression)?.next(after: capturedAt) else { return nil }
                due = next
                remaining = schedule.remainingIterations
            }
        }

        mutating func advance(after date: Date) -> Bool {
            if let remaining {
                guard remaining > 1 else { return false }
                self.remaining = remaining - 1
            }
            guard let expression = schedule.cron, let next = AntigravityCron(expression)?.next(after: date) else { return false }
            due = next
            return true
        }
    }

    private var timers: [RestoredTimer] = []
    // A killed CLI may leave a running step behind even after its last local tick.
    private var adoptedThrough: [String: Int] = [:]

    // Before a stop, sessions point to the rollback account. Before Keychain
    // mutation, committingFrom identifies a possibly interrupted transaction.
    private struct Journal: Codable, Sendable, Equatable {
        var intent: AntigravityPendingSwitch?
        var retry: Retry
        var sessions: [String: RetainedFailure]
        var committingFrom: Account?
        var timers: [RestoredTimer]?
        var adoptedThrough: [String: Int]?
    }

    private var switchRetry = Retry()
    private var committingFrom: Account?
    private var savedJournal: Journal?
    private var journalError: String?
    private var needsJournalLoad: Bool
    private var purging = false
    private var cancellationEpoch: UInt64 = 0
    private var automaticCancellationEpoch: UInt64 = 0
    private var automaticEnabledAtLoad = true
    private var revalidateOnRestart = false
    // A delayed 429 belongs only to the same live sessions. Never restore this authority from disk.
    private var quotaPanes: [AntigravityHerdrPane]?

    public var needsAutomaticRevalidation: Bool {
        (revalidateOnRestart || (pendingSwitch?.emergencyQuotaInterrupt == true && quotaPanes == nil)) && pendingSwitch != nil && failedResumeByPaneID.isEmpty
            && journalError == nil && (switchRetry.next ?? .distantPast) <= now()
    }

    public var hasDurableRecovery: Bool {
        needsJournalLoad || journalError != nil || committingFrom != nil || quotaPanes != nil || !failedResumeByPaneID.isEmpty
            || (switchRetry.next != nil && !needsAutomaticRevalidation)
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
        didSet {
            if pendingSwitch?.emergencyQuotaInterrupt != true { quotaPanes = nil }
            if pendingSwitch == nil {
                pendingReselect = nil
                switchRetry = Retry()
                revalidateOnRestart = false
            }
        }
    }
    private var isEvaluatingPending = false
    private var failedResumeByPaneID: [String: RetainedFailure] = [:]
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
        self.needsJournalLoad = FileManager.default.fileExists(atPath: vault.switchJournalURL.path)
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

    @discardableResult
    private func checkpoint() -> Bool {
        guard !needsJournalLoad else { return false }
        let journal = Journal(intent: pendingSwitch, retry: switchRetry,
                              sessions: failedResumeByPaneID, committingFrom: committingFrom,
                              timers: timers, adoptedThrough: adoptedThrough)
        do {
            if pendingSwitch == nil && journal.sessions.isEmpty && timers.isEmpty && adoptedThrough.isEmpty {
                if savedJournal != nil && FileManager.default.fileExists(atPath: vault.switchJournalURL.path) {
                    try FileManager.default.removeItem(at: vault.switchJournalURL)
                }
                savedJournal = nil
            } else if journal != savedJournal || journalError != nil {
                try AntigravityAtomicIO.writeJSON(journal, to: vault.switchJournalURL)
                savedJournal = journal
            }
            journalError = nil
            return true
        } catch {
            journalError = "Cannot save Antigravity recovery state: \(error.localizedDescription)"
            return false
        }
    }

    @discardableResult
    public func reconcileOnStartup(automaticEnabled: Bool = true) async -> AntigravitySwitchCoordinatorState {
        guard !isEvaluatingPending else { return lastPublishedState }
        automaticEnabledAtLoad = automaticEnabled
        if needsJournalLoad {
            isEvaluatingPending = true
            do {
                guard var journal = try AntigravityAtomicIO.readJSON(Journal.self, from: vault.switchJournalURL) else {
                    throw AntigravityError.ioFailed("Missing switch journal")
                }
                savedJournal = journal
                if let from = journal.committingFrom, let intent = journal.intent {
                    let applied = try await vault.reconcileInterruptedSwitch(
                        fromSlot: from.slot, fromEmail: from.email,
                        toSlot: intent.targetSlot, toEmail: intent.targetEmail
                    )
                    if applied {
                        for id in journal.sessions.keys {
                            journal.sessions[id]?.targetSlot = intent.targetSlot
                            journal.sessions[id]?.targetEmail = intent.targetEmail
                            journal.sessions[id]?.waitForExitUntil = nil
                        }
                        journal.intent = nil
                    }
                }
                if journal.intent != nil {
                    for id in journal.sessions.keys { journal.sessions[id]?.continueInterrupted = false }
                }
                if journal.intent?.source.isAutomatic == true {
                    // A previous 429 cannot authorize interrupting today's work.
                    journal.intent?.emergencyQuotaInterrupt = false
                    if !automaticEnabledAtLoad { journal.intent = nil }
                }
                pendingSwitch = journal.intent
                switchRetry = journal.intent == nil ? Retry() : journal.retry
                revalidateOnRestart = pendingSwitch?.source.isAutomatic == true
                timers = journal.timers ?? []
                adoptedThrough = journal.adoptedThrough ?? [:]
                failedResumeByPaneID = journal.sessions
                needsJournalLoad = false
                journalError = nil
                checkpoint()
            } catch {
                journalError = "Cannot reconcile Antigravity switch: \(error.localizedDescription)"
            }
            isEvaluatingPending = false
        }
        return await refreshSessionState()
    }

    /// Reconciles interrupted sessions and inspects the launch default without changing accounts.
    @discardableResult
    public func refreshSessionState() async -> AntigravitySwitchCoordinatorState {
        guard !purging else { return lastPublishedState }
        let epoch = cancellationEpoch
        let recovering = !isEvaluatingPending && !needsJournalLoad && !failedResumeByPaneID.isEmpty
        if recovering { isEvaluatingPending = true }
        defer { if recovering { isEvaluatingPending = false } }
        if recovering { _ = await recoverExitedPanes() }
        let vaultState = (try? await vault.loadState()) ?? AntigravityVault.VaultState()
        let settings = (try? await vault.loadSettings()) ?? .defaults
        let runningPIDs = cli.runningAgyPIDs()
        let herdr = await herdrRestarter.inspectAgyPanes()
        guard !purging, epoch == cancellationEpoch else { return lastPublishedState }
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

    public func purgeAll() async throws {
        guard !isEvaluatingPending else {
            throw AntigravityError.ioFailed("Wait for the current switch to finish before clearing accounts")
        }
        isEvaluatingPending = true
        purging = true
        cancellationEpoch &+= 1
        defer {
            purging = false
            isEvaluatingPending = false
        }
        try await vault.purgeAll()
        timers.removeAll()
        adoptedThrough.removeAll()
        pendingSwitch = nil
        failedResumeByPaneID.removeAll()
        savedJournal = nil
        needsJournalLoad = false
        journalError = nil
        await publish(.init())
    }

    /// Requests a switch to `targetSlot` from either `.automatic(trigger:)` or `.manual`.
    @discardableResult
    public func requestSwitch(
        toSlot targetSlot: Int,
        source: AntigravitySwitchSource,
        expectedEmail: String? = nil,
        emergencyQuotaInterrupt: Bool = false,
        reselect: (@Sendable () async throws -> Int?)? = nil
    ) async -> AntigravitySwitchOutcome {
        guard !purging, !needsJournalLoad, journalError == nil else {
            return .failed(journalError ?? "Waiting for Antigravity recovery")
        }
        if committingFrom != nil || (source.isAutomatic && hasDurableRecovery) { return .noChange(reason: "recovery-in-progress") }
        if isEvaluatingPending && source.isAutomatic { return .noChange(reason: "commit-in-progress") }
        // A manual selection supersedes any pending automatic switch;
        // an automatic decision never overrides a pending manual selection.
        if source.isAutomatic, let pending = pendingSwitch, !pending.source.isAutomatic {
            _ = await refreshSessionState()
            return .supersededByManual
        }

        let epoch = cancellationEpoch
        let automaticEpoch = automaticCancellationEpoch
        if !source.isAutomatic, let old = pendingSwitch, old.source.isAutomatic {
            await vault.appendLog(
                level: "INFO",
                message: "Manual switch to slot \(targetSlot) superseded pending automatic switch to slot \(old.targetSlot)"
            )
        }

        guard let target = await validateTarget(slot: targetSlot, source: source),
              expectedEmail == nil || target.email == expectedEmail else {
            _ = await refreshSessionState()
            return .failed("Target slot \(targetSlot) is unavailable or missing credentials")
        }

        if purging || epoch != cancellationEpoch || Task.isCancelled
            || (source.isAutomatic && automaticEpoch != automaticCancellationEpoch) {
            return .noChange(reason: "cancelled")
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
        if !source.isAutomatic, !isEvaluatingPending,
           failedResumeByPaneID.values.allSatisfy({ $0.awaitingPrompt == true }) {
            // A new selection supersedes pending prompts, never a missing conversation.
            failedResumeByPaneID.removeAll()
        }
        if !failedResumeByPaneID.isEmpty {
            // An external login may have changed Keychain while a launch was pending.
            // Keep the journal intact, including any queued switch after rollback.
            guard !source.isAutomatic, !isEvaluatingPending,
                  failedResumeByPaneID.values.allSatisfy({
                      $0.targetSlot == target.number && $0.targetEmail == target.email
                  }) else {
                return .failed(lastPublishedState.actionRequiredMessage ?? "Finish recovering sessions before switching")
            }
            isEvaluatingPending = true
            defer { isEvaluatingPending = false }
            let inspection = await herdrRestarter.inspectAgyPanes()
            guard inspection.available, inspection.error == nil, inspection.panes.isEmpty,
                  cli.runningAgyPIDs().isEmpty, !Task.isCancelled else {
                return .failed("Close agy sessions before restoring the recovery account")
            }
            do {
                let result = try await vault.switchTo(slot: target.number, expectedEmail: target.email)
                for id in failedResumeByPaneID.keys { failedResumeByPaneID[id]?.retry.next = nil }
                let recovered = await recoverExitedPanes()
                _ = await refreshSessionState()
                return .switched(.init(switchResult: result, warnings: result.warnings + recovered.warnings,
                                       fullyVerified: false, restartedCount: recovered.restartedCount,
                                       failedPaneIDs: Array(failedResumeByPaneID.keys)))
            } catch {
                return .failed(error.localizedDescription)
            }
        }
        if committingFrom != nil || needsJournalLoad || journalError != nil {
            return .noChange(reason: "commit-in-progress")
        }
        if source.isAutomatic && pendingSwitch?.source == .manual { return .supersededByManual }
        revalidateOnRestart = false
        if source.isAutomatic, pendingSwitch?.source.isAutomatic == true,
           pendingSwitch?.targetSlot == target.number, pendingSwitch?.targetEmail == target.email {
            switchRetry.next = nil
        } else {
            switchRetry = Retry()
        }
        pendingReselect = reselect
        pendingSwitch = candidate
        guard checkpoint() else { return .failed(journalError ?? "Cannot save switch request") }

        return await evaluateAndCommitPending()
    }

    /// Revalidates and advances any pending switch (automatic or manual) if sessions are now safe.
    @discardableResult
    public func reconcileAndProcessPending() async -> AntigravitySwitchOutcome? {
        guard !isEvaluatingPending else {
            return .noChange(reason: "commit-in-progress")
        }
        if needsJournalLoad {
            _ = await reconcileOnStartup(automaticEnabled: automaticEnabledAtLoad)
            return nil
        }
        if journalError != nil && !checkpoint() { return .failed(journalError ?? "Cannot save switch") }
        guard failedResumeByPaneID.isEmpty, pendingSwitch != nil else {
            _ = await refreshSessionState()
            return nil
        }
        guard !needsAutomaticRevalidation, (switchRetry.next ?? .distantPast) <= now() else { return nil }
        return await evaluateAndCommitPending()
    }

    /// Cancels a pending automatic switch (for example when autoswitch is disabled).
    /// Leaves a pending manual switch intact.
    public func cancelPendingAutomaticSwitch(reason: String = "Autoswitch disabled") async {
        automaticCancellationEpoch &+= 1
        if needsJournalLoad { automaticEnabledAtLoad = false }
        guard !purging, committingFrom == nil else { return }
        guard let pending = pendingSwitch, pending.source.isAutomatic else {
            _ = await refreshSessionState()
            return
        }
        pendingSwitch = nil
        checkpoint()
        await vault.appendLog(
            level: "INFO",
            message: "Cancelled pending automatic switch to slot \(pending.targetSlot) (\(reason))"
        )
        _ = await refreshSessionState()
    }

    /// User-initiated cancellation of any pending switch (manual or automatic).
    public func cancelPendingSwitch(reason: String = "Cancelled by user") async {
        cancellationEpoch &+= 1
        guard !purging, committingFrom == nil else { return }
        guard let pending = pendingSwitch else {
            _ = await refreshSessionState()
            return
        }
        pendingSwitch = nil
        checkpoint()
        let kind = pending.source.isAutomatic ? "automatic" : "manual"
        await vault.appendLog(
            level: "INFO",
            message: "Cancelled pending \(kind) switch to slot \(pending.targetSlot) (\(reason))"
        )
        _ = await refreshSessionState()
    }

    private func checkConversations(
        _ launch: AntigravityHerdrRestartResult, requested: [AntigravityHerdrPane], targetEmail: String
    ) async -> (AntigravityHerdrRestartResult, [String: AntigravityHerdrPane]) {
        guard !launch.restartedPanes.isEmpty else { return (launch, [:]) }
        var live: [String: AntigravityHerdrPane] = [:]
        // Herdr may report a successful start before agent list exposes the conversation.
        for attempt in 0..<exitGraceAttempts {
            if attempt > 0 {
                if Task.isCancelled { break }
                try? await Task.sleep(for: exitGraceInterval)
            }
            let inspection = await herdrRestarter.inspectAgyPanes()
            guard inspection.available, inspection.error == nil else {
                live = [:]
                continue
            }
            live = Dictionary(uniqueKeysWithValues: inspection.panes.map { ($0.paneID, $0) })
            if launch.restartedPanes.allSatisfy({ live[$0.paneID]?.hasExactConversationID == true }) { break }
        }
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

            let observed = live[resolvedPane.paneID]?.conversationID
            if observed != reqPane.conversationID {
                let reason = observed == nil
                    ? "Could not verify the conversation in Herdr pane \(resolvedPane.paneID)"
                    : "Herdr pane \(resolvedPane.paneID) opened another conversation. Close it before recovery."
                checked.failedPanes.append(AntigravityHerdrPaneFailure(pane: resolvedPane, reason: reason))
                checked.warnings.append(reason)
            } else if let pane = live[resolvedPane.paneID], reportsAnotherAccount(pane, expected: targetEmail) {
                let reason = "Herdr pane \(resolvedPane.paneID) opened on another account. Close it before recovery."
                checked.failedPanes.append(.init(pane: resolvedPane, reason: reason))
                checked.warnings.append(reason)
            } else {
                checked.restartedPanes.append(resolvedPane)
            }
        }
        return (checked, live)
    }

    private func reportsAnotherAccount(_ pane: AntigravityHerdrPane, expected: String) -> Bool {
        if let email = pane.accountEmail?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty {
            return email.lowercased() != expected.lowercased()
        }
        guard let name = pane.accountShortName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else { return false }
        return !Self.matchesShortName(name, accountEmail: expected)
    }

    private func liveAccountMatches(slot: Int, email: String) async -> Bool {
        guard let state = try? await vault.loadState(),
              state.activeAccountNumber == slot,
              state.accounts.contains(where: { $0.number == slot && $0.email == email }) else { return false }
        return (try? await vault.liveCredentialPayload())?.canonicalEmail == email.lowercased()
    }

    /// Only a fresh, successful inspection can establish that a previous launch has exited.
    private func recoverExitedPanes(only paneID: String? = nil) async -> AntigravityHerdrRestartResult {
        defer { checkpoint() }
        let inspection = await herdrRestarter.inspectAgyPanes()
        guard inspection.available, inspection.error == nil else {
            return .init(warnings: [inspection.error ?? "Cannot inspect Herdr sessions"])
        }
        let pids = cli.runningAgyPIDs()
        let unmanaged = Self.unmanagedPIDs(runningPIDs: pids, herdrPanes: inspection.panes)
        var candidates: [AntigravityHerdrPane] = []
        for (id, failure) in failedResumeByPaneID where paneID == nil || id == paneID {
            let waiting = failure.waitForExitUntil.map { now() < $0 } ?? false
            let pane = failure.pane
            if let visible = inspection.panes.first(where: { $0.conversationID == pane.conversationID }) {
                if reportsAnotherAccount(visible, expected: failure.targetEmail) {
                    failedResumeByPaneID[id]?.reason = "Close the conversation on the other account before recovery"
                    continue
                }
                // A slow launch became visible or the interrupted session stayed open.
                if !waiting {
                    if !failure.continueInterrupted {
                        failedResumeByPaneID.removeValue(forKey: id)
                    } else if visible.isVerifiedIdle, paneID != nil || (failure.retry.next ?? .distantPast) <= now() {
                        _ = await finishResume(visible, originalID: id)
                    }
                }
                continue
            }
            if failure.awaitingPrompt == true {
                // A successfully reopened conversation was closed or replaced. Do not resurrect it.
                if unmanaged.isEmpty && !inspection.panes.contains(where: { $0.paneID == id && !$0.hasExactConversationID }) {
                    failedResumeByPaneID.removeValue(forKey: id)
                }
                continue
            }
            if paneID == nil, let next = failure.retry.next, now() < next { continue }
            guard failure.canRelaunch(in: inspection, runningPIDs: pids, unmanagedPIDs: unmanaged),
                  !candidates.contains(where: { $0.conversationID == pane.conversationID }) else { continue }
            candidates.append(pane)
        }
        guard let first = candidates.first, let original = failedResumeByPaneID[first.paneID] else {
            let reason = paneID.flatMap { failedResumeByPaneID[$0]?.reason }
            return .init(warnings: reason.map { [$0] } ?? [])
        }
        guard await liveAccountMatches(slot: original.targetSlot, email: original.targetEmail) else {
            let reason = "Close agy sessions and select slot \(original.targetSlot) to restore the original account"
            for pane in candidates { failedResumeByPaneID[pane.paneID]?.reason = reason }
            return .init(warnings: [reason])
        }

        // A crash during launch must leave enough time for a new process to appear.
        for pane in candidates {
            failedResumeByPaneID[pane.paneID]?.waitForExitUntil = nil
            failedResumeByPaneID[pane.paneID]?.retry.schedule(after: now())
        }
        guard checkpoint() else { return .init(warnings: [journalError ?? "Cannot journal resume"]) }
        let launch = await herdrRestarter.launchAgyPanes(candidates)
        let (result, _) = await checkConversations(launch, requested: candidates, targetEmail: original.targetEmail)
        for pane in result.restartedPanes {
            guard let source = candidates.first(where: { $0.conversationID == pane.conversationID }) else { continue }
            _ = await finishResume(pane, originalID: source.paneID)
        }
        for failure in result.failedPanes + result.blockedPanes {
            guard let source = candidates.first(where: { $0.conversationID == failure.pane.conversationID }),
                  var entry = failedResumeByPaneID.removeValue(forKey: source.paneID) else { continue }
            entry.pane = failure.pane
            entry.reason = failure.reason
            failedResumeByPaneID[failure.pane.paneID] = entry
        }
        return result
    }

    /// User-initiated resume for a Herdr session that previously failed or needs recovery.
    @discardableResult
    public func resumeSession(id: String) async -> AntigravityHerdrRestartResult {
        guard !isEvaluatingPending, !needsJournalLoad, journalError == nil else {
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

        if failedResumeByPaneID[paneID] != nil {
            let result = await recoverExitedPanes(only: paneID)
            _ = await refreshSessionState()
            return result
        }
        let inspection = await herdrRestarter.inspectAgyPanes()
        guard inspection.available, inspection.error == nil,
              var paneToResume = inspection.panes.first(where: { $0.paneID == paneID }) else {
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

        let work = await herdrRestarter.backgroundWork(in: paneToResume)
        if !work.schedules.isEmpty { paneToResume.schedules = work.schedules }
        let subagents = paneToResume.conversationID.map(inFlightSubagentsProvider) ?? []
        if let reason = work.blockReason ?? (subagents.isEmpty ? nil : "Waiting for active subagents to finish") {
            return .init(blockedPanes: [.init(pane: paneToResume, reason: reason)], warnings: [reason])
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

        guard let activeAccount, await liveAccountMatches(slot: activeAccount.number, email: activeAccount.email) else {
            _ = await refreshSessionState()
            return .init(warnings: ["Verify the active agy account before restarting Herdr sessions"])
        }
        failedResumeByPaneID[paneID] = RetainedFailure(
            pane: paneToResume, targetSlot: activeAccount.number, targetEmail: activeAccount.email,
            reason: "Resuming Herdr pane \(paneID)", continueInterrupted: true, capturedAt: now()
        )
        guard checkpoint() else {
            failedResumeByPaneID.removeValue(forKey: paneID)
            return .init(warnings: [journalError ?? "Cannot journal resume"])
        }
        let launch = await herdrRestarter.resumeAgyPanes([paneToResume])
        let (result, postByID) = await checkConversations(launch, requested: [paneToResume], targetEmail: activeAccount.email)

        if let resumedPane = result.restartedPanes.first(where: {
            $0.paneID == paneID || ($0.conversationID != nil && $0.conversationID == paneToResume.conversationID)
        }) {
            let activePaneID = resumedPane.paneID
            _ = await finishResume(resumedPane, originalID: paneID)
            if postByID[activePaneID]?.conversationID == paneToResume.conversationID,
               paneMatchesTargetAccount(postByID[activePaneID], targetEmail: activeAccount.email, accounts: vaultState.accounts) {
                await vault.appendLog(
                    level: "INFO",
                    message: "User-initiated resume verified Herdr pane \(activePaneID) on slot \(activeAccount.number)"
                )
            } else {
                await vault.appendLog(
                    level: "WARNING",
                    message: "User-initiated resume relaunched Herdr pane \(activePaneID), but conversation or account identity is unverified"
                )
            }
        } else if let failure = result.failedPanes.first(where: {
            $0.pane.paneID == paneID || ($0.pane.conversationID != nil && $0.pane.conversationID == paneToResume.conversationID)
        }) {
            failedResumeByPaneID.removeValue(forKey: paneID)
            let recoveryID = failure.pane.paneID
            failedResumeByPaneID[recoveryID] = RetainedFailure(
                pane: failure.pane,
                targetSlot: activeAccount.number,
                targetEmail: activeAccount.email,
                reason: failure.reason, continueInterrupted: true, capturedAt: now()
            )
            failedResumeByPaneID[recoveryID]?.retry.schedule(after: now())
            await vault.appendLog(level: "WARNING", message: failure.reason)
        } else {
            failedResumeByPaneID.removeValue(forKey: paneID)
        }
        checkpoint()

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

        // A slot number can be reused after an account is removed.
        guard let target = await validateTarget(slot: pending.targetSlot, source: pending.source, state: vaultState),
              target.email == pending.targetEmail else {
            return await retrySwitch(pending, reason: "Waiting for the original target account in slot \(pending.targetSlot)")
        }
        if pending.source.isAutomatic && target.number == vaultState.activeAccountNumber {
            if pendingSwitch?.targetSlot == pending.targetSlot && pendingSwitch?.source == pending.source {
                pendingSwitch = nil
                checkpoint()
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
        if let quotaPanes, !herdr.panes.allSatisfy({ live in
            quotaPanes.contains { $0.paneID == live.paneID && $0.conversationID == live.conversationID && $0.pid == live.pid }
        }) {
            self.quotaPanes = nil
            return .noChange(reason: "quota-session-changed")
        }

        guard failedResumeByPaneID.isEmpty else { return .noChange(reason: "recovery-in-progress") }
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

            var panes = herdr.panes
            var workReason: String?
            for index in panes.indices {
                let work = await herdrRestarter.backgroundWork(in: panes[index])
                if let reason = work.blockReason {
                    workReason = reason
                    break
                }
                if !work.schedules.isEmpty { panes[index].schedules = work.schedules }
                if !pending.emergencyQuotaInterrupt, let id = panes[index].conversationID,
                   !inFlightSubagentsProvider(id).isEmpty {
                    workReason = "Waiting for active subagents to finish"
                    break
                }
            }
            guard pendingSwitch == pending else { return .noChange(reason: "pending-superseded") }
            if let reason = workReason {
                if pending.emergencyQuotaInterrupt { quotaPanes = herdr.panes }
                pending.reason = reason
                pendingSwitch = pending
                await publish(buildState(
                    vaultState: vaultState, settings: settings, runningPIDs: runningPIDs,
                    herdr: herdr, switchingPaneIDs: [], delayReason: reason
                ))
                return .deferred(reason: reason, runningPIDs: runningPIDs, pending: pending)
            }

            return await commitSwitch(
                target: target,
                pending: pending,
                settings: settings,
                vaultState: vaultState,
                herdrPanesToResume: panes
            )
        }
    }

    private func scheduleRetry(_ reason: String) {
        switchRetry.schedule(after: now())
        pendingSwitch?.reason = reason + ". Retry scheduled."
        if pendingSwitch?.source.isAutomatic == true {
            pendingSwitch?.emergencyQuotaInterrupt = false
            revalidateOnRestart = true
        }
    }

    private func retrySwitch(_ pending: AntigravityPendingSwitch, reason: String) async -> AntigravitySwitchOutcome {
        guard pendingSwitch == pending else { return .noChange(reason: "pending-superseded") }
        scheduleRetry(reason)
        checkpoint()
        _ = await refreshSessionState()
        return .failed(reason)
    }

    private func canEscalate(_ pending: AntigravityPendingSwitch, settings: AntigravitySettings,
                             original: Account) async -> Bool {
        guard !Task.isCancelled, journalError == nil,
              (try? await vault.loadSettings()) == settings,
              await liveAccountMatches(slot: original.slot, email: original.email),
              let target = await validateTarget(slot: pending.targetSlot, source: pending.source),
              target.email == pending.targetEmail else { return false }
        return pendingSwitch == pending && !Task.isCancelled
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
        let original = vaultState.accounts.first { $0.number == vaultState.activeAccountNumber }
        var stopped: [AntigravityHerdrPane] = []
        let source = original.map { Account(slot: $0.number, email: $0.email) }
        func abort(_ reason: String, uncertain: [AntigravityHerdrPane] = [], retry: Bool = true) async -> AntigravitySwitchOutcome {
            committingFrom = nil
            if pendingSwitch == pending {
                if retry {
                    scheduleRetry(reason)
                } else {
                    pendingSwitch = nil
                }
            }
            let interrupted = stopped + uncertain
            for pane in herdrPanesToResume {
                let id = pane.paneID
                guard let actual = interrupted.first(where: { $0.paneID == id }) else {
                    failedResumeByPaneID.removeValue(forKey: id)
                    continue
                }
                failedResumeByPaneID[id]?.pane = actual
                failedResumeByPaneID[id]?.continueInterrupted = false
            }
            checkpoint()
            var warnings = [reason]
            if !failedResumeByPaneID.isEmpty {
                let result = await recoverExitedPanes()
                warnings += result.warnings
            }
            let message = warnings.joined(separator: " · ")
            await vault.appendLog(level: "WARNING", message: message)
            _ = await refreshSessionState()
            return .failed(message)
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
            guard let source, await liveAccountMatches(slot: source.slot, email: source.email) else {
                return await abort("Verify the active agy account before restarting Herdr sessions")
            }
            guard pendingSwitch == pending else { return .noChange(reason: "pending-superseded") }
            guard Set(herdrPanesToResume.compactMap(\.conversationID)).count == herdrPanesToResume.count else {
                return await retrySwitch(pending, reason: "Cannot uniquely identify Herdr conversations")
            }
            // Persist recovery data before the very first keystroke.
            for pane in herdrPanesToResume {
                failedResumeByPaneID[pane.paneID] = RetainedFailure(
                    pane: pane, targetSlot: source.slot, targetEmail: source.email,
                    reason: "Waiting for agy to exit before restoring Herdr pane \(pane.paneID)",
                    waitForExitUntil: now().addingTimeInterval(90),
                    subagents: pending.emergencyQuotaInterrupt ? (pane.conversationID.map(inFlightSubagentsProvider) ?? []) : [],
                    continueInterrupted: true, capturedAt: now()
                )
            }
            guard checkpoint(), !Task.isCancelled else {
                return await abort(journalError ?? "Switch interrupted before shutdown")
            }
            let result = await herdrRestarter.stopAgyPanes(
                herdrPanesToResume,
                allowInterruptWorking: pending.emergencyQuotaInterrupt,
                shouldEscalate: { [weak self] in
                    await self?.canEscalate(pending, settings: settings, original: source) == true
                }
            )
            stopped = result.restartedPanes
            for pane in stopped { failedResumeByPaneID[pane.paneID]?.pane = pane }
            guard stopped.count == herdrPanesToResume.count else {
                return await abort(
                    result.warnings.first ?? "Could not stop every Herdr session",
                    uncertain: result.failedPanes.map(\.pane)
                )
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
                    return await abort("No eligible account after quota refresh", retry: false)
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

        var selected = pending
        selected.targetSlot = target.number
        selected.targetEmail = target.email
        pendingSwitch = selected
        committingFrom = source
        guard checkpoint() else {
            pendingSwitch = pending
            return await abort(journalError ?? "Cannot journal switch")
        }

        let switchResult: AntigravitySwitchResult
        do {
            switchResult = try await vault.switchTo(
                slot: target.number,
                force: false,
                trigger: pending.source.trigger,
                recordHistory: false,
                expectedEmail: target.email
            )
        } catch {
            pendingSwitch = pending
            return await abort("Switch to slot \(target.number) failed: \(error.localizedDescription)")
        }

        committingFrom = nil
        pendingSwitch = nil
        for pane in stopped {
            failedResumeByPaneID[pane.paneID]?.targetSlot = target.number
            failedResumeByPaneID[pane.paneID]?.targetEmail = target.email
            failedResumeByPaneID[pane.paneID]?.waitForExitUntil = nil
            failedResumeByPaneID[pane.paneID]?.retry.schedule(after: now())
        }
        let interrupted = failedResumeByPaneID
        checkpoint()
        var combinedWarnings = switchResult.warnings
        var fullyVerified = true
        var restartedCount = 0
        var failedPaneIDs: [String] = []

        if !herdrPanesToResume.isEmpty {
            let launch = await herdrRestarter.launchAgyPanes(stopped)
            let (restart, postByID) = await checkConversations(launch, requested: stopped, targetEmail: target.email)
            restartedCount = restart.restartedCount
            for pane in restart.restartedPanes {
                if postByID[pane.paneID]?.conversationID == pane.conversationID,
                   paneMatchesTargetAccount(postByID[pane.paneID], targetEmail: target.email, accounts: vaultState.accounts) {
                    await vault.appendLog(
                        level: "INFO",
                        message: "Verified Herdr pane \(pane.paneID) on slot \(target.number)"
                    )
                } else {
                    fullyVerified = false
                    let msg = "Resumed Herdr pane \(pane.paneID), but conversation or account identity is unverified"
                    combinedWarnings.append(msg)
                    await vault.appendLog(level: "WARNING", message: msg)
                }
            }

            for failure in restart.failedPanes + restart.blockedPanes {
                fullyVerified = false
                failedPaneIDs.append(failure.pane.paneID)
                if let source = interrupted.values.first(where: { $0.pane.conversationID == failure.pane.conversationID }) {
                    failedResumeByPaneID.removeValue(forKey: source.pane.paneID)
                    var entry = source
                    entry.pane = failure.pane
                    entry.reason = failure.reason
                    failedResumeByPaneID[failure.pane.paneID] = entry
                }
                combinedWarnings.append(failure.reason)
                await vault.appendLog(level: "WARNING", message: failure.reason)
            }

            for pane in restart.restartedPanes {
                guard let entry = interrupted.values.first(where: { $0.pane.conversationID == pane.conversationID }) else { continue }
                if let warning = await finishResume(pane, originalID: entry.pane.paneID) {
                    fullyVerified = false
                    combinedWarnings.append(warning)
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

    private func finishResume(_ pane: AntigravityHerdrPane, originalID: String) async -> String? {
        guard var recovery = failedResumeByPaneID[originalID] else { return nil }
        var prompt = AntigravitySubagentTracker.buildContinuationPrompt(inFlightSubagents: recovery.subagents)
        if let root = recovery.pane.conversationID, let schedules = recovery.pane.schedules {
            let previous = adoptedThrough
            for schedule in schedules {
                guard let timer = RestoredTimer(root: root, schedule: schedule, capturedAt: recovery.capturedAt ?? now()) else {
                    // Delegate cron dialects the local clock cannot evaluate to agy's own scheduler.
                    prompt += "\nUse manage_task to check for task \(schedule.conversationID)/task-\(schedule.step)."
                    prompt += " If absent, restore it with schedule using the original prompt, cron \(schedule.cron ?? "")"
                    if let count = schedule.remainingIterations { prompt += " and \(count) remaining iterations" }
                    prompt += ". Verify it is running."
                    continue
                }
                guard schedule.step > (previous[schedule.conversationID] ?? -1) else { continue }
                timers.append(timer)
                adoptedThrough[schedule.conversationID] = max(adoptedThrough[schedule.conversationID] ?? -1, schedule.step)
            }
        }
        guard recovery.continueInterrupted else {
            failedResumeByPaneID.removeValue(forKey: originalID)
            checkpoint()
            return nil
        }
        func retryWhenReady() -> String {
            recovery.reason = "Waiting to verify Herdr pane \(pane.paneID) before sending Continue"
            recovery.awaitingPrompt = true
            recovery.retry.schedule(after: now())
            recovery.pane.paneID = pane.paneID
            failedResumeByPaneID.removeValue(forKey: originalID)
            failedResumeByPaneID[pane.paneID] = recovery
            checkpoint()
            return recovery.reason
        }

        let ready = await herdrRestarter.waitForAgentReady(paneID: pane.paneID, timeoutMs: 15_000)
        let accounts = (try? await vault.loadState())?.accounts ?? []
        let matches = await liveAccountMatches(slot: recovery.targetSlot, email: recovery.targetEmail)
        let inspection = await herdrRestarter.inspectAgyPanes()
        guard ready, matches, !Task.isCancelled, inspection.available, inspection.error == nil,
              let live = inspection.panes.first(where: { $0.paneID == pane.paneID }),
              live.conversationID == pane.conversationID, live.isVerifiedIdle,
              paneMatchesTargetAccount(live, targetEmail: recovery.targetEmail, accounts: accounts) else {
            return retryWhenReady()
        }
        // Consume this launch durably before a non-idempotent submission.
        failedResumeByPaneID.removeValue(forKey: originalID)
        guard checkpoint() else {
            failedResumeByPaneID[originalID] = recovery
            return journalError
        }
        do {
            try await herdrRestarter.submitPrompt(paneID: pane.paneID, text: prompt)
            await vault.appendLog(level: "INFO", message: "Sent auto-continue to Herdr pane \(pane.paneID)")
            return nil
        } catch HerdrPromptError.blocked, AntigravityError.cliNotFound {
            return retryWhenReady()
        } catch {
            let warning = "Auto-continue failed in Herdr pane \(pane.paneID): \(error.localizedDescription)"
            await vault.appendLog(level: "WARNING", message: warning)
            return warning
        }
    }

    /// Deliver only in the original conversation, after Continue. A native replacement
    /// owns its future triggers, including when the user has already cancelled it.
    public func deliverDueTimers() async {
        guard !isEvaluatingPending, !needsJournalLoad, journalError == nil, !purging,
              timers.contains(where: { $0.due <= now() }) else { return }
        isEvaluatingPending = true
        defer { isEvaluatingPending = false }
        guard let state = try? await vault.loadState(),
              let active = state.accounts.first(where: { $0.number == state.activeAccountNumber }),
              await liveAccountMatches(slot: active.number, email: active.email) else { return }
        let inspection = await herdrRestarter.inspectAgyPanes()
        guard inspection.available, inspection.error == nil else { return }

        for index in timers.indices where timers[index].due <= now() {
            let timer = timers[index]
            guard !failedResumeByPaneID.values.contains(where: { $0.pane.conversationID == timer.root }) else { continue }
            let panes = inspection.panes.filter { $0.conversationID == timer.root }
            guard panes.count == 1, let pane = panes.first, pane.isVerifiedIdle,
                  paneMatchesTargetAccount(pane, targetEmail: active.email, accounts: state.accounts),
                  let replaced = try? await herdrRestarter.hasReplacement(for: timer.schedule),
                  !Task.isCancelled else { continue }
            // Persist first. A transport timeout cannot tell us whether Herdr accepted the prompt.
            let previous = timers
            // A long turn can outlast the interval. Give other due timers the next idle turn.
            var next = timers.remove(at: index)
            if !replaced && next.advance(after: now()) { timers.append(next) }
            guard checkpoint() else {
                timers = previous
                return
            }
            guard !replaced else { return }
            do {
                let destination = timer.schedule.conversationID
                let prefix = destination == timer.root ? "Scheduled task" :
                    "Forward the following scheduled task to subagent \(destination) via send_message. Do not execute it in this conversation."
                try await herdrRestarter.submitPrompt(paneID: pane.paneID, text: prefix + "\n" + timer.schedule.prompt)
            } catch HerdrPromptError.blocked, AntigravityError.cliNotFound {
                timers = previous
                timers.remove(at: index)
                timers.append(timer)
                checkpoint()
            } catch {
                await vault.appendLog(level: "WARNING", message: "Could not confirm scheduled delivery in Herdr pane \(pane.paneID)")
            }
            // Reinspect before the next delivery. The agent can be busy now.
            return
        }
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
            let verifiedBinding = verifiedBindingFor(pane: pane, accountsByEmail: accountsByEmail)

            let state: AntigravitySessionState
            let reason: String?
            let canResume: Bool

            if switchingPaneIDs.contains(pane.paneID) {
                state = .switching
                reason = "Resuming pane \(pane.paneID) with exact conversation ID"
                canResume = false
            } else if let failure {
                if failure.continueInterrupted, failure.pane.conversationID == pane.conversationID,
                   !reportsAnotherAccount(pane, expected: failure.targetEmail) {
                    state = verifiedBinding == nil ? .unverified : .waiting
                } else {
                    state = .actionRequired
                }
                reason = failure.reason
                canResume = false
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
                canResume: failure.targetSlot == activeAcct?.number && failure.targetEmail == activeAcct?.email
                    && failure.canRelaunch(in: herdr, runningPIDs: runningPIDs, unmanagedPIDs: unmanagedPIDs)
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

        let actionRequiredMsg = journalError ?? sessions.first(where: { $0.state == .actionRequired })?.reason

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
        }
        return nil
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
