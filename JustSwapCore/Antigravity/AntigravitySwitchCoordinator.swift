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

/// Why a change wasn't made, as a code that names no account.
public enum AntigravityRefusal: String, Codable, Sendable {
    case busy, recovering, noSuchAccount, noSignIn, needsVerification, sessionsChanged, sourceChanged
    case tooOldAgy, invalid, unknownOp
    /// Any other reason; just swap itself shows it.
    case failed
}

public enum AntigravitySwitchOutcome: Sendable, Equatable {
    case switched(AntigravityCoordinatedSwitchResult)
    case supersededByManual
    case noChange(reason: String)
    case failed(String, refusal: AntigravityRefusal = .failed)

    /// Nil when the chosen account is the active one.
    public var refusal: AntigravityRefusal? {
        switch self {
        case .switched, .noChange(reason: "already-active"): return nil
        case .supersededByManual, .noChange(reason: "commit-in-progress"), .noChange(reason: "pending-superseded"):
            return .busy
        case .noChange(reason: "recovery-in-progress"): return .recovering
        case .noChange(reason: "source-changed"): return .sourceChanged
        case .noChange: return .failed
        case .failed(_, let refusal): return refusal
        }
    }
}

/// The last switch of the active account, the user's or just swap's own.
public struct AntigravitySwitchProgress: Sendable, Equatable {
    public var id: UUID
    /// The control socket's client asked for it, under `id`.
    public var fromSocket: Bool
    public var toEmail: String
    public var startedAt: Date
    /// How many sessions it restarts now.
    public var moving = 0
    public var finished = false
    public var refusal: AntigravityRefusal?
}

/// A line just swap typed into a session itself, known by its hash.
public struct AntigravityTypedLine: Codable, Sendable, Equatable {
    public var conversation: String
    public var at: Date
    public var sha256: String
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
        var blockedOnQuotaSource: Bool?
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

    private struct Account: Codable, Sendable, Equatable, Hashable {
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
        var sessions: [String: RetainedFailure]
        var committingFrom: Account?
        var timers: [RestoredTimer]?
        var adoptedThrough: [String: Int]?
        var leftBehind: Set<String>?
    }

    private var committingFrom: Account?
    private var savedJournal: Journal?
    private var journalError: String?
    private var needsJournalLoad: Bool
    private var purging = false
    private var cancellationEpoch: UInt64 = 0
    private var automaticCancellationEpoch: UInt64 = 0
    public var hasDurableRecovery: Bool {
        needsJournalLoad || journalError != nil || committingFrom != nil
            || failedResumeByPaneID.values.contains { $0.awaitingPrompt != true }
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
    private let verificationPollAttempts: Int
    private let exitGraceInterval: Duration
    private let now: @Sendable () -> Date

    private struct Mismatch: Hashable {
        let paneID: String
        let conversationID: String
        let pid: Int32?
        let observed: String
        let target: String
    }

    private let sessionsLock: AntigravitySessionsLock
    private static let sessionsHeld = "Another app is working with an agy session. Try again in a moment."

    public private(set) var progress: AntigravitySwitchProgress?
    public private(set) var typed: [AntigravityTypedLine]
    private let typedURL: URL

    /// Conversations just swap still has to bring back or continue.
    public var recoveringConversations: [String] {
        Set(failedResumeByPaneID.values.compactMap(\.pane.conversationID)).sorted()
    }

    /// Conversations whose timers just swap carries.
    public var timedConversations: [String] {
        let waiting = failedResumeByPaneID.values.filter { !($0.pane.schedules ?? []).isEmpty }
        return Set(timers.map(\.root) + waiting.compactMap(\.pane.conversationID)).sorted()
    }

    private static let sessionSync = AntigravitySwitchSource.automatic(trigger: "session-sync")
    private var retryAt: [Mismatch: Date] = [:]
    /// Conversations a switch left open on another account.
    private var leftBehind: Set<String> = []

    /// `leftBehindOnly` leaves alone the sessions no switch had to do with.
    public func sessionSyncDue(leftBehindOnly: Bool) -> Bool { !dueSessions(leftBehindOnly: leftBehindOnly).isEmpty }

    private func dueSessions(leftBehindOnly: Bool) -> Set<Mismatch> {
        let followed = leftBehind.union(failedResumeByPaneID.values.compactMap(\.pane.conversationID))
        return Set(retryAt.compactMap { session, date in
            date <= now() && (!leftBehindOnly || followed.contains(session.conversationID)) ? session : nil
        })
    }

    private var pendingSwitch: AntigravityPendingSwitch?
    private var evaluationID: UUID?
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
        verificationPollAttempts: Int = 25,
        exitGraceInterval: Duration = .milliseconds(200),
        sessionsLock: AntigravitySessionsLock? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        onStateChange: (@Sendable (AntigravitySwitchCoordinatorState) async -> Void)? = nil
    ) {
        self.vault = vault
        self.sessionsLock = sessionsLock ?? .init(url: vault.directory.appendingPathComponent("sessions.lock"))
        self.typedURL = vault.directory.appendingPathComponent("typed-lines.json")
        self.typed = (try? AntigravityAtomicIO.readJSON([AntigravityTypedLine].self, from: typedURL)) ?? []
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
        self.verificationPollAttempts = max(1, verificationPollAttempts)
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
        // A session retry never changes credentials or retargets other recovery entries.
        let journal = Journal(intent: pendingSwitch?.source == Self.sessionSync ? nil : pendingSwitch,
                              sessions: failedResumeByPaneID, committingFrom: committingFrom,
                              timers: timers, adoptedThrough: adoptedThrough, leftBehind: leftBehind)
        do {
            if journal.intent == nil && journal.sessions.isEmpty && timers.isEmpty && adoptedThrough.isEmpty
                && leftBehind.isEmpty {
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
    public func reconcileOnStartup() async -> AntigravitySwitchCoordinatorState {
        guard !isEvaluatingPending else { return lastPublishedState }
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
                            journal.sessions[id]?.blockedOnQuotaSource = nil
                        }
                        journal.intent = nil
                    }
                }
                // Recovery may reopen interrupted conversations, never replay a stale request
                // against an account or process the user has since changed.
                pendingSwitch = nil
                timers = journal.timers ?? []
                adoptedThrough = journal.adoptedThrough ?? [:]
                leftBehind = journal.leftBehind ?? []
                // An entry without `modeExplicitlyManual` may name a mode no screen showed.
                failedResumeByPaneID = journal.sessions.mapValues { entry in
                    var entry = entry
                    if entry.pane.modeExplicitlyManual == nil { entry.pane.executionMode = nil }
                    return entry
                }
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
        // Observe drift even on startup. A new process or a changed default starts a fresh grace period.
        var deadlines: [Mismatch: Date] = [:]
        if settings.restartHerdrSessions, herdr.available, herdr.error == nil,
           let target = snapshot.launchDefaultEmail {
            for pane in herdr.panes {
                guard let conversation = pane.conversationID, pane.hasExactConversationID,
                      let email = snapshot.sessions.first(where: { $0.paneID == pane.paneID })?.verifiedEmail,
                      email.lowercased() != target.lowercased() else { continue }
                let key = Mismatch(paneID: pane.paneID, conversationID: conversation, pid: pane.pid,
                                   observed: email.lowercased(), target: target.lowercased())
                deadlines[key] = retryAt[key] ?? now().addingTimeInterval(30)
            }
        }
        retryAt = deadlines
        if herdr.available, herdr.error == nil {
            let away = snapshot.sessions.filter {
                $0.managedByHerdr && $0.verifiedEmail?.lowercased() != snapshot.launchDefaultEmail?.lowercased()
            }
            leftBehind.formIntersection(away.compactMap(\.conversationID))
        }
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
        retryAt.removeAll()
        leftBehind.removeAll()
        adoptedThrough.removeAll()
        typed.removeAll()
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
        expectedSourceEmail: String? = nil,
        requestID: UUID? = nil
    ) async -> AntigravitySwitchOutcome {
        guard !purging, !needsJournalLoad, journalError == nil else {
            return .failed(journalError ?? "Waiting for Antigravity recovery", refusal: .recovering)
        }
        if committingFrom != nil || (source.isAutomatic && hasDurableRecovery) { return .noChange(reason: "recovery-in-progress") }
        if isEvaluatingPending && source.isAutomatic { return .noChange(reason: "commit-in-progress") }
        // A manual selection supersedes any pending automatic switch;
        // an automatic decision never overrides a pending manual selection.
        if source.isAutomatic, let pending = pendingSwitch, !pending.source.isAutomatic {
            _ = await refreshSessionState()
            return .supersededByManual
        }

        let initialPIDs = Set(cli.runningAgyPIDs())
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
            return .failed("Target slot \(targetSlot) is unavailable or missing credentials", refusal: .noSignIn)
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
            queuedAt: now()
        )
        let activeRecovery = failedResumeByPaneID.filter { $0.value.awaitingPrompt != true }
        if !activeRecovery.isEmpty {
            // An external login may have changed Keychain while a launch was pending.
            guard !source.isAutomatic, !isEvaluatingPending,
                  activeRecovery.values.allSatisfy({
                      $0.targetSlot == target.number && $0.targetEmail == target.email
                  }) else {
                return .failed(lastPublishedState.actionRequiredMessage ?? "Finish recovering sessions before switching",
                               refusal: .recovering)
            }
            isEvaluatingPending = true
            defer { isEvaluatingPending = false }
            let id = beginProgress(candidate, requestID: requestID)
            let outcome = await restoreRecoveryAccount(target)
            finishProgress(id, outcome)
            return outcome
        }
        if committingFrom != nil || needsJournalLoad || journalError != nil {
            return .noChange(reason: "commit-in-progress")
        }
        if source.isAutomatic && pendingSwitch?.source == .manual { return .supersededByManual }
        // A manual selection may take over during automatic preflight, before
        // any session has been journaled or interrupted.
        if isEvaluatingPending && (source.isAutomatic || pendingSwitch?.source.isAutomatic != true) {
            return .noChange(reason: "commit-in-progress")
        }
        let id = beginProgress(candidate, requestID: requestID)
        let outcome = await performSwitch(candidate, initialPIDs: initialPIDs, expectedSourceEmail: expectedSourceEmail)
        finishProgress(id, outcome)
        return outcome
    }

    /// What would refuse a manual pick right now.
    public func refusal(toSwitchTo email: String) -> AntigravityRefusal? {
        if purging || needsJournalLoad || journalError != nil { return .recovering }
        let recovering = failedResumeByPaneID.values.filter { $0.awaitingPrompt != true }
        if committingFrom != nil || (isEvaluatingPending
            && (pendingSwitch?.source.isAutomatic != true || !recovering.isEmpty)) { return .busy }
        return recovering.contains { $0.targetEmail != email } ? .recovering : nil
    }

    private func beginProgress(_ candidate: AntigravityPendingSwitch, requestID: UUID?) -> UUID {
        let id = requestID ?? UUID()
        progress = .init(id: id, fromSocket: requestID != nil, toEmail: candidate.targetEmail, startedAt: candidate.queuedAt)
        return id
    }

    private func finishProgress(_ id: UUID, _ outcome: AntigravitySwitchOutcome) {
        guard progress?.id == id else { return }
        progress?.moving = 0
        progress?.finished = true
        progress?.refusal = outcome.refusal
    }

    private func restoreRecoveryAccount(_ target: AntigravityVault.StoredAccount) async -> AntigravitySwitchOutcome {
        guard let held = await sessionsLock.acquire() else { return .failed(Self.sessionsHeld, refusal: .busy) }
        defer { held.release() }
        let inspection = await herdrRestarter.inspectAgyPanes()
        guard inspection.available, inspection.error == nil, inspection.panes.isEmpty,
              cli.runningAgyPIDs().isEmpty, !Task.isCancelled else {
            return .failed("Close agy sessions before restoring the recovery account", refusal: .recovering)
        }
        do {
            let result = try await vault.switchTo(slot: target.number, expectedEmail: target.email)
            for id in failedResumeByPaneID.keys { failedResumeByPaneID[id]?.retry.next = nil }
            let recovered = await recoverExitedPanes(sessionsHeld: true)
            _ = await refreshSessionState()
            return .switched(.init(switchResult: result, warnings: result.warnings + recovered.warnings,
                                   fullyVerified: false, restartedCount: recovered.restartedCount,
                                   failedPaneIDs: Array(failedResumeByPaneID.keys)))
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private func performSwitch(
        _ candidate: AntigravityPendingSwitch, initialPIDs: Set<Int32>,
        expectedSourceEmail: String?, retrying: Set<Mismatch> = []
    ) async -> AntigravitySwitchOutcome {
        let id = UUID()
        evaluationID = id
        isEvaluatingPending = true
        pendingSwitch = candidate
        defer {
            if evaluationID == id {
                pendingSwitch = nil
                evaluationID = nil
                isEvaluatingPending = false
                checkpoint()
            }
        }
        guard checkpoint() else { return .failed(journalError ?? "Cannot save switch request") }
        let held = await sessionsLock.acquire()
        defer { held?.release() }
        let result: AntigravitySwitchOutcome
        if let held {
            result = await evaluateAndCommitPending(
                candidate, initialPIDs: held.waited ? Set(cli.runningAgyPIDs()) : initialPIDs,
                expectedSourceEmail: expectedSourceEmail, retrying: retrying
            )
        } else {
            result = candidate.source.isAutomatic
                ? .noChange(reason: "commit-in-progress") : .failed(Self.sessionsHeld, refusal: .busy)
        }
        if evaluationID == id, lastPublishedState.pendingSwitch != nil {
            pendingSwitch = nil
            _ = await refreshSessionState()
        }
        return result
    }

    /// Reinspect the current default and live sessions. Never replay a previous account choice.
    @discardableResult
    public func reconcileAndProcessPending(
        allowSessionSync: Bool = true, leftBehindOnly: Bool = false
    ) async -> AntigravitySwitchOutcome? {
        guard !isEvaluatingPending else { return .noChange(reason: "commit-in-progress") }
        if needsJournalLoad {
            _ = await reconcileOnStartup()
            return nil
        }
        if journalError != nil && !checkpoint() { return .failed(journalError ?? "Cannot save switch") }
        let epoch = automaticCancellationEpoch
        let state = await refreshSessionState()
        guard allowSessionSync, !isEvaluatingPending, !purging, !Task.isCancelled,
              epoch == automaticCancellationEpoch, state == lastPublishedState,
              pendingSwitch == nil, journalError == nil, let slot = state.launchDefaultSlot,
              let email = state.launchDefaultEmail else { return nil }
        let due = dueSessions(leftBehindOnly: leftBehindOnly)
        guard !due.isEmpty else { return nil }
        for key in due { retryAt[key] = now().addingTimeInterval(30) }
        let sync = AntigravityPendingSwitch(targetSlot: slot, targetEmail: email,
                                            source: Self.sessionSync,
                                            reason: "Syncing Herdr sessions to slot \(slot)", queuedAt: now())
        return await performSwitch(sync, initialPIDs: Set(cli.runningAgyPIDs()),
                                   expectedSourceEmail: email, retrying: due)
    }

    /// Cancels a pending automatic switch (for example when autoswitch is disabled).
    /// Leaves a pending manual switch intact.
    public func cancelPendingAutomaticSwitch(reason: String = "Autoswitch disabled") async {
        automaticCancellationEpoch &+= 1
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
        // Herdr can expose the conversation before agy's status line shows the account.
        let accounts = (try? await vault.loadState())?.accounts ?? []
        for attempt in 0..<verificationPollAttempts {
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
            if launch.restartedPanes.allSatisfy({ pane in
                live[pane.paneID]?.conversationID == pane.conversationID
                    && paneMatchesTargetAccount(live[pane.paneID], targetEmail: targetEmail, accounts: accounts)
            }) { break }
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
                let reason = "Herdr pane \(resolvedPane.paneID) opened on another account. Waiting to sync."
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
    /// It looks without the sessions' lock and takes it before the first key or start.
    private func recoverExitedPanes(only paneID: String? = nil,
                                    sessionsHeld: Bool = false) async -> AntigravityHerdrRestartResult {
        var held: AntigravitySessionsLock.Held?
        defer { held?.release() }
        defer { checkpoint() }
        let inspection = await herdrRestarter.inspectAgyPanes()
        guard inspection.available, inspection.error == nil else {
            return .init(warnings: [inspection.error ?? "Cannot inspect Herdr sessions"])
        }
        let pids = cli.runningAgyPIDs()
        let unmanaged = Self.unmanagedPIDs(runningPIDs: pids, herdrPanes: inspection.panes)
        var candidates: [AntigravityHerdrPane] = []
        for (id, var failure) in failedResumeByPaneID where paneID == nil || id == paneID {
            let waiting = failure.waitForExitUntil.map { now() < $0 } ?? false
            if let visible = inspection.panes.first(where: { $0.conversationID == failure.pane.conversationID }) {
                // Once closed, it comes back in the mode it has now.
                failure.pane.executionMode = visible.executionMode
                failure.pane.modeExplicitlyManual = visible.modeExplicitlyManual
                failedResumeByPaneID[id] = failure
            }
            let pane = failure.pane
            if let visible = inspection.panes.first(where: { $0.conversationID == pane.conversationID }) {
                if reportsAnotherAccount(visible, expected: failure.targetEmail) {
                    var saved = failure
                    saved.reason = "Conversation reopened on another account. Waiting to sync."
                    if visible.paneID != id, failedResumeByPaneID[visible.paneID] == nil,
                       inspection.panes.filter({ $0.conversationID == pane.conversationID }).count == 1 {
                        failedResumeByPaneID.removeValue(forKey: id)
                        saved.pane.paneID = visible.paneID
                    }
                    failedResumeByPaneID[saved.pane.paneID] = saved
                    continue
                }
                // A slow launch became visible or the interrupted session stayed open.
                if !waiting {
                    let needsFollowUp = failure.continueInterrupted || failure.awaitingPrompt == true
                        || !(failure.pane.schedules ?? []).isEmpty
                    if !needsFollowUp {
                        // A still-visible original idle session after an aborted stop needs no continuation.
                        failedResumeByPaneID.removeValue(forKey: id)
                    } else if failure.blockedOnQuotaSource == true {
                        // Quota switch aborted before committing; never send Continue onto the still-exhausted
                        // source account. Unfreeze recovery so the next switch can restart it cleanly.
                        if failure.waitForExitUntil != nil || failure.awaitingPrompt != true {
                            failedResumeByPaneID[id]?.waitForExitUntil = nil
                            failedResumeByPaneID[id]?.awaitingPrompt = true
                            failedResumeByPaneID[id]?.reason = "Waiting to switch accounts before continuing Herdr pane \(id)"
                        }
                    } else if visible.isVerifiedIdle, paneID != nil || (failure.retry.next ?? .distantPast) <= now() {
                        if !sessionsHeld && held == nil { held = await sessionsLock.acquire() }
                        guard sessionsHeld || held != nil else { return .init(warnings: [Self.sessionsHeld]) }
                        _ = await finishResume(visible, originalID: id)
                    } else if failure.waitForExitUntil != nil || (!visible.isVerifiedIdle && failure.awaitingPrompt != true) {
                        // An aborted stop left the pane working, blocked, or errored past the deadline;
                        // unfreeze recovery so autoswitching is not stuck forever.
                        failedResumeByPaneID[id]?.waitForExitUntil = nil
                        failedResumeByPaneID[id]?.awaitingPrompt = true
                        failedResumeByPaneID[id]?.reason = "Waiting to resume or continue Herdr pane \(id)"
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
        guard !candidates.isEmpty else {
            let reason = paneID.flatMap { failedResumeByPaneID[$0]?.reason }
            return .init(warnings: reason.map { [$0] } ?? [])
        }
        var launchable: [AntigravityHerdrPane] = []
        var mismatchedWarnings: [String] = []
        var liveCache: [Account: Bool] = [:]
        var resolvedAccount: Account?
        for pane in candidates {
            guard let entry = failedResumeByPaneID[pane.paneID] else { continue }
            let acct = Account(slot: entry.targetSlot, email: entry.targetEmail)
            let matches: Bool
            if let cached = liveCache[acct] {
                matches = cached
            } else {
                let checked = await liveAccountMatches(slot: acct.slot, email: acct.email)
                liveCache[acct] = checked
                matches = checked
            }
            if matches, resolvedAccount == nil || resolvedAccount == acct {
                resolvedAccount = acct
                launchable.append(pane)
            } else {
                let reason = "Close agy sessions and select slot \(entry.targetSlot) to restore the original account"
                failedResumeByPaneID[pane.paneID]?.reason = reason
                if !mismatchedWarnings.contains(reason) {
                    mismatchedWarnings.append(reason)
                }
            }
        }
        guard !launchable.isEmpty, let resolvedTargetEmail = resolvedAccount?.email else {
            return .init(warnings: mismatchedWarnings)
        }
        candidates = launchable
        if !sessionsHeld {
            if held == nil { held = await sessionsLock.acquire() }
            guard held != nil else { return .init(warnings: [Self.sessionsHeld]) }
            // Another app may have opened one of them before the lock was taken.
            let fresh = await herdrRestarter.inspectAgyPanes()
            let running = cli.runningAgyPIDs()
            let outside = Self.unmanagedPIDs(runningPIDs: running, herdrPanes: fresh.panes)
            candidates.removeAll {
                failedResumeByPaneID[$0.paneID]?.canRelaunch(in: fresh, runningPIDs: running, unmanagedPIDs: outside) != true
            }
            guard !candidates.isEmpty else { return .init(warnings: mismatchedWarnings) }
        }

        // A crash during launch must leave enough time for a new process to appear.
        for pane in candidates {
            failedResumeByPaneID[pane.paneID]?.waitForExitUntil = nil
            failedResumeByPaneID[pane.paneID]?.retry.schedule(after: now())
        }
        guard checkpoint() else { return .init(warnings: [journalError ?? "Cannot journal resume"]) }
        let launch = await herdrRestarter.launchAgyPanes(candidates)
        var (result, _) = await checkConversations(launch, requested: candidates, targetEmail: resolvedTargetEmail)
        if !mismatchedWarnings.isEmpty {
            result.warnings += mismatchedWarnings
        }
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
        guard let held = await sessionsLock.acquire() else { return .init(warnings: [Self.sessionsHeld]) }
        defer { held.release() }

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
            let result = await recoverExitedPanes(only: paneID, sessionsHeld: true)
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
        let continueInterrupted = !paneToResume.isVerifiedIdle
        failedResumeByPaneID[paneID] = RetainedFailure(
            pane: paneToResume, targetSlot: activeAccount.number, targetEmail: activeAccount.email,
            reason: "Resuming Herdr pane \(paneID)", waitForExitUntil: now().addingTimeInterval(90),
            continueInterrupted: continueInterrupted, capturedAt: now()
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
                reason: failure.reason,
                waitForExitUntil: now().addingTimeInterval(90),
                continueInterrupted: continueInterrupted, capturedAt: now()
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

    private func evaluateAndCommitPending(
        _ pending: AntigravityPendingSwitch,
        initialPIDs: Set<Int32>,
        expectedSourceEmail: String?, retrying: Set<Mismatch>
    ) async -> AntigravitySwitchOutcome {
        let settings = (try? await vault.loadSettings()) ?? .defaults
        let vaultState: AntigravityVault.VaultState
        do {
            vaultState = try await vault.loadState()
        } catch {
            return .failed(error.localizedDescription)
        }
        guard let target = await validateTarget(slot: pending.targetSlot, source: pending.source, state: vaultState),
              target.email == pending.targetEmail else {
            return .failed("Target account changed in slot \(pending.targetSlot)", refusal: .noSuchAccount)
        }
        let original = vaultState.accounts.first { $0.number == vaultState.activeAccountNumber }
        if let expectedSourceEmail, original?.email != expectedSourceEmail {
            return .noChange(reason: "source-changed")
        }
        let liveIsTarget = (try? await vault.liveCredentialPayload())?.canonicalEmail == target.email.lowercased()
        let alreadyActive = original?.number == target.number && liveIsTarget
        if !retrying.isEmpty {
            guard alreadyActive, settings.restartHerdrSessions else { return .noChange(reason: "source-changed") }
        } else if alreadyActive && pending.source.isAutomatic {
            return .noChange(reason: "already-active")
        }

        let herdr = await herdrRestarter.inspectAgyPanes()
        guard pendingSwitch == pending else { return .noChange(reason: "pending-superseded") }
        var panes: [AntigravityHerdrPane] = []
        var warnings: [String] = []
        var left: Set<String> = []
        func leave(_ pane: AntigravityHerdrPane, _ reason: String) {
            warnings.append("Left Herdr pane \(pane.paneID) open\(reason)")
            if let conversation = pane.conversationID { left.insert(conversation) }
        }
        let unmanaged = Self.unmanagedPIDs(runningPIDs: Array(initialPIDs), herdrPanes: herdr.panes)
        if !unmanaged.isEmpty {
            warnings.append("Left unmanaged agy terminals running. Restart them to use the new account.")
        }
        // A session without a safe recovery path stays open. It cannot hold
        // up the launch default or other independently resumable sessions.
        let canResume = herdr.panes.isEmpty ? false : await herdrRestarter.supportsExactResume()
        let groups = Dictionary(grouping: herdr.panes, by: \.conversationID)
        let accounts = Dictionary(uniqueKeysWithValues: vaultState.accounts.map { ($0.email.lowercased(), $0) })
        for var pane in herdr.panes {
            if !retrying.isEmpty {
                guard let conversation = pane.conversationID,
                      let observed = verifiedBindingFor(pane: pane, accountsByEmail: accounts)?.email,
                      retrying.contains(Mismatch(paneID: pane.paneID, conversationID: conversation, pid: pane.pid,
                                                 observed: observed.lowercased(), target: target.email.lowercased())) else { continue }
                // A reused pane must never replace the recovery record for a missing conversation.
                if let saved = failedResumeByPaneID[pane.paneID],
                   saved.pane.conversationID != conversation || saved.targetEmail != target.email { continue }
                if failedResumeByPaneID.values.contains(where: {
                    $0.pane.conversationID == conversation && $0.pane.paneID != pane.paneID
                }) { continue }
            }
            // The user signed in outside JustSwap. Adopt the live credential without interrupting agy.
            if liveIsTarget && !alreadyActive { continue }
            // Sync an already-active account only where a different identity is visible.
            if alreadyActive && !reportsAnotherAccount(pane, expected: target.email) { continue }
            if paneMatchesTargetAccount(pane, targetEmail: target.email, accounts: vaultState.accounts) { continue }
            guard canResume else {
                leave(pane, " because agy could not confirm conversation resume support.")
                continue
            }
            let statusLower = pane.status?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            let canRestartStatus = (!pane.hasPendingInput
                && (pane.isVerifiedIdle || ["running", "working", "error"].contains(statusLower)))
                || (pane.isQuotaBlocked && statusLower == "blocked")
            guard herdr.available, herdr.error == nil, settings.restartHerdrSessions,
                  pane.hasExactConversationID, groups[pane.conversationID]?.count == 1,
                  canRestartStatus else {
                leave(pane, ". Restart it to use the new account.")
                continue
            }
            guard AntigravityHerdrRestarter.statingMode(pane) != nil else {
                leave(pane, ". \(AntigravityHerdrRestarter.settingsFile(pane))")
                continue
            }
            let work = await herdrRestarter.backgroundWork(in: pane)
            if let reason = work.blockReason {
                leave(pane, ". \(reason)")
                continue
            }
            if !work.schedules.isEmpty { pane.schedules = work.schedules }
            pane.interruptedCommands = work.commands
            panes.append(pane)
        }
        guard pendingSwitch == pending else { return .noChange(reason: "pending-superseded") }
        if !retrying.isEmpty && panes.isEmpty { return .noChange(reason: "waiting-for-resumable-session") }
        if alreadyActive && panes.isEmpty && warnings.isEmpty { return .noChange(reason: "already-active") }
        guard initialPIDs == Set(cli.runningAgyPIDs()) else {
            return .failed("agy processes changed during the switch. No session was interrupted.", refusal: .sessionsChanged)
        }
        return await commitSwitch(
            target: target, pending: pending, settings: settings, vaultState: vaultState,
            herdrPanesToResume: panes, left: left, initialPIDs: initialPIDs, warnings: warnings
        )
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
        target: AntigravityVault.StoredAccount,
        pending: AntigravityPendingSwitch,
        settings: AntigravitySettings,
        vaultState: AntigravityVault.VaultState,
        herdrPanesToResume: [AntigravityHerdrPane],
        left: Set<String>,
        initialPIDs: Set<Int32>,
        warnings: [String]
    ) async -> AntigravitySwitchOutcome {
        let owner = evaluationID
        let previous = failedResumeByPaneID
        let original = vaultState.accounts.first { $0.number == vaultState.activeAccountNumber }
        var stopped: [AntigravityHerdrPane] = []
        let source = original.map { Account(slot: $0.number, email: $0.email) }
        if pending.source != Self.sessionSync { progress?.moving = herdrPanesToResume.count }
        func abort(_ reason: String, uncertain: [AntigravityHerdrPane] = [],
                   refusal: AntigravityRefusal = .failed) async -> AntigravitySwitchOutcome {
            guard evaluationID == owner else {
                return .noChange(reason: "pending-superseded")
            }
            committingFrom = nil
            if pendingSwitch == pending {
                pendingSwitch = nil
            }
            for pane in herdrPanesToResume {
                let id = pane.paneID
                if !stopped.contains(where: { $0.paneID == id }) && !uncertain.contains(where: { $0.paneID == id }) {
                    failedResumeByPaneID[id] = previous[id]
                }
            }
            checkpoint()
            var warnings = [reason]
            if !failedResumeByPaneID.isEmpty {
                let result = await recoverExitedPanes(sessionsHeld: true)
                warnings += result.warnings
            }
            let message = warnings.joined(separator: " · ")
            await vault.appendLog(level: "WARNING", message: message)
            _ = await refreshSessionState()
            return .failed(message, refusal: refusal)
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
                return await abort("Verify the active agy account before restarting Herdr sessions", refusal: .sourceChanged)
            }
            guard initialPIDs == Set(cli.runningAgyPIDs()) else {
                return await abort("agy processes changed before the switch", refusal: .sessionsChanged)
            }
            guard pendingSwitch == pending else { return .noChange(reason: "pending-superseded") }
            let isQuotaSwitch = pending.source.trigger == "quota-exhausted" || pending.source.trigger == "at-limit"
            // Persist recovery data before the very first keystroke.
            for var pane in herdrPanesToResume {
                let saved = previous[pane.paneID]
                var subagents = pane.conversationID.map(inFlightSubagentsProvider) ?? []
                for agent in saved?.subagents ?? [] where !subagents.contains(where: { $0.conversationID == agent.conversationID }) {
                    subagents.append(agent)
                }
                if let commands = saved?.pane.interruptedCommands {
                    pane.interruptedCommands = Set(commands).union(pane.interruptedCommands ?? []).sorted()
                }
                for timer in saved?.pane.schedules ?? [] where !(pane.schedules ?? []).contains(where: {
                    $0.conversationID == timer.conversationID && $0.step == timer.step
                }) {
                    pane.schedules = (pane.schedules ?? []) + [timer]
                }
                let needsContinuation = saved?.continueInterrupted == true || !pane.isVerifiedIdle
                    || isQuotaSwitch || pane.isQuotaBlocked || pane.status?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "error"
                    || !subagents.isEmpty || pane.interruptedCommands?.isEmpty == false
                failedResumeByPaneID[pane.paneID] = RetainedFailure(
                    pane: pane, targetSlot: source.slot, targetEmail: source.email,
                    reason: "Waiting for agy to exit before restoring Herdr pane \(pane.paneID)",
                    waitForExitUntil: now().addingTimeInterval(90),
                    subagents: subagents,
                    continueInterrupted: needsContinuation,
                    blockedOnQuotaSource: (isQuotaSwitch || pane.isQuotaBlocked) ? true : nil,
                    capturedAt: saved?.capturedAt ?? now()
                )
            }
            guard checkpoint(), !Task.isCancelled else {
                return await abort(journalError ?? "Switch interrupted before shutdown")
            }
            let result = await herdrRestarter.stopAgyPanes(
                herdrPanesToResume,
                allowInterruptWorking: true,
                shouldEscalate: { [weak self] in
                    await self?.canEscalate(pending, settings: settings, original: source) == true
                }
            )
            let uncertain = result.failedPanes.map(\.pane)
            for var pane in result.restartedPanes + uncertain {
                let id = pane.paneID
                if let saved = failedResumeByPaneID[id]?.pane {
                    pane.interruptedCommands = Set(saved.interruptedCommands ?? [])
                        .union(pane.interruptedCommands ?? []).sorted()
                    pane.schedules = saved.schedules
                }
                failedResumeByPaneID[id]?.pane = pane
                if !pane.isVerifiedIdle || pane.interruptedCommands?.isEmpty == false {
                    failedResumeByPaneID[id]?.continueInterrupted = true
                }
            }
            stopped = result.restartedPanes.map { failedResumeByPaneID[$0.paneID]?.pane ?? $0 }
            guard stopped.count == herdrPanesToResume.count else {
                return await abort(
                    result.warnings.first ?? "Could not stop every Herdr session",
                    uncertain: uncertain
                )
            }
        }

        // Only the processes actually selected for restart must exit.
        let allowedPIDs = initialPIDs.subtracting(stopped.compactMap(\.pid))
        for _ in 0..<exitGraceAttempts where !stopped.isEmpty {
            if Task.isCancelled || Set(cli.runningAgyPIDs()).isSubset(of: allowedPIDs) { break }
            if exitGraceInterval > .zero { try? await Task.sleep(for: exitGraceInterval) }
        }
        guard pendingSwitch == pending, Set(cli.runningAgyPIDs()).isSubset(of: allowedPIDs) else {
            return await abort("Switch cancelled or agy sessions changed", refusal: .sessionsChanged)
        }
        guard (try? await vault.loadSettings()) == settings,
              pendingSwitch == pending, !Task.isCancelled, Set(cli.runningAgyPIDs()).isSubset(of: allowedPIDs) else {
            return await abort("Switch cancelled because settings or sessions changed", refusal: .sessionsChanged)
        }

        let switchResult: AntigravitySwitchResult
        if pending.source == Self.sessionSync {
            guard await liveAccountMatches(slot: target.number, email: target.email),
                  pendingSwitch == pending, !Task.isCancelled else {
                return await abort("Account changed during Herdr sync")
            }
            switchResult = .init(fromSlot: target.number, fromEmail: target.email,
                                 toSlot: target.number, toEmail: target.email)
        } else {
            committingFrom = source
            guard checkpoint() else {
                return await abort(journalError ?? "Cannot journal switch")
            }
            do {
                switchResult = try await vault.switchTo(
                    slot: target.number,
                    force: false,
                    trigger: pending.source.trigger,
                    recordHistory: false,
                    expectedEmail: target.email,
                    expectedSourceEmail: pending.source.isAutomatic ? original?.email : nil
                )
            } catch {
                return await abort("Switch to slot \(target.number) failed: \(error.localizedDescription)")
            }
        }

        // Before any session starts again: a session's start tells which account it took.
        let switchedAt = now()
        committingFrom = nil
        pendingSwitch = nil
        if pending.source != Self.sessionSync { leftBehind.formUnion(left) }
        for pane in stopped {
            failedResumeByPaneID[pane.paneID]?.targetSlot = target.number
            failedResumeByPaneID[pane.paneID]?.targetEmail = target.email
            failedResumeByPaneID[pane.paneID]?.waitForExitUntil = nil
            failedResumeByPaneID[pane.paneID]?.blockedOnQuotaSource = nil
            failedResumeByPaneID[pane.paneID]?.retry.schedule(after: now())
        }
        let interrupted = failedResumeByPaneID
        checkpoint()
        var combinedWarnings = switchResult.warnings + warnings + stopped.compactMap(\.modeWarning)
        var fullyVerified = warnings.isEmpty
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
            date: switchedAt,
            fromSlot: switchResult.fromSlot,
            fromEmail: switchResult.fromEmail,
            toSlot: switchResult.toSlot,
            toEmail: switchResult.toEmail,
            trigger: pending.source.trigger,
            warnings: combinedWarnings
        )
        if pending.source != Self.sessionSync { await vault.appendSwitchRecord(record) }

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
        if recovery.blockedOnQuotaSource == true {
            recovery.waitForExitUntil = nil
            recovery.awaitingPrompt = true
            recovery.reason = "Waiting to switch accounts before continuing Herdr pane \(pane.paneID)"
            recovery.pane.paneID = pane.paneID
            failedResumeByPaneID.removeValue(forKey: originalID)
            failedResumeByPaneID[pane.paneID] = recovery
            checkpoint()
            return recovery.reason
        }
        var fallbackLines: [String] = []
        if let root = recovery.pane.conversationID, let schedules = recovery.pane.schedules {
            let previous = adoptedThrough
            for schedule in schedules {
                guard let timer = RestoredTimer(root: root, schedule: schedule, capturedAt: recovery.capturedAt ?? now()) else {
                    // Delegate cron dialects the local clock cannot evaluate to agy's own scheduler.
                    var line = "Use manage_task to check for task \(schedule.conversationID)/task-\(schedule.step)."
                    line += " If absent, restore it with schedule using the original prompt, cron \(schedule.cron ?? "")"
                    if let count = schedule.remainingIterations { line += " and \(count) remaining iterations" }
                    line += ". Verify it is running."
                    fallbackLines.append(line)
                    continue
                }
                guard schedule.step > (previous[schedule.conversationID] ?? -1) else { continue }
                timers.append(timer)
                adoptedThrough[schedule.conversationID] = max(adoptedThrough[schedule.conversationID] ?? -1, schedule.step)
            }
        }
        guard recovery.continueInterrupted || !fallbackLines.isEmpty else {
            failedResumeByPaneID.removeValue(forKey: originalID)
            checkpoint()
            return nil
        }
        let promptLines = recovery.continueInterrupted
            ? [AntigravitySubagentTracker.buildContinuationPrompt(
                inFlightSubagents: recovery.subagents, commands: recovery.pane.interruptedCommands ?? []
            )] + fallbackLines
            : fallbackLines
        let prompt = promptLines.joined(separator: "\n")
        func retryWhenReady() -> String {
            let action = recovery.continueInterrupted ? "sending Continue" : "restoring schedule"
            recovery.reason = "Waiting to verify Herdr pane \(pane.paneID) before \(action)"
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
            try await typeLine(prompt, into: pane)
            let message = recovery.continueInterrupted
                ? "Sent auto-continue to Herdr pane \(pane.paneID)"
                : "Sent schedule restoration to Herdr pane \(pane.paneID)"
            await vault.appendLog(level: "INFO", message: message)
            return nil
        } catch HerdrPromptError.blocked, HerdrPromptError.retryable, AntigravityError.cliNotFound, AntigravityError.cliLaunch {
            return retryWhenReady()
        } catch {
            let label = recovery.continueInterrupted ? "Auto-continue" : "Schedule restoration"
            let warning = "\(label) failed in Herdr pane \(pane.paneID): \(error.localizedDescription)"
            await vault.appendLog(level: "WARNING", message: warning)
            return warning
        }
    }

    /// Notes the line before it is typed, so a crash in between can't leave it unmarked.
    private func typeLine(_ text: String, into pane: AntigravityHerdrPane) async throws {
        let line = AntigravityTypedLine(conversation: pane.conversationID ?? "", at: now(),
                                        sha256: AntigravityCredentialPayload.sha256Hex(text))
        typed = Array((typed + [line]).suffix(100))
        try? AntigravityAtomicIO.writeJSON(typed, to: typedURL)
        try await herdrRestarter.submitPrompt(paneID: pane.paneID, text: text)
    }

    /// Deliver only in the original conversation, after resume finishes (including any Continue or schedule restoration prompt). A native replacement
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

        func ready(_ timer: RestoredTimer, in inspection: AntigravityHerdrInspection) -> AntigravityHerdrPane? {
            let panes = inspection.panes.filter { $0.conversationID == timer.root }
            guard panes.count == 1, let pane = panes.first, pane.isVerifiedIdle,
                  paneMatchesTargetAccount(pane, targetEmail: active.email, accounts: state.accounts) else { return nil }
            return pane
        }
        var held: AntigravitySessionsLock.Held?
        defer { held?.release() }
        for index in timers.indices where timers[index].due <= now() {
            let timer = timers[index]
            guard !failedResumeByPaneID.values.contains(where: { $0.pane.conversationID == timer.root }),
                  ready(timer, in: inspection) != nil else { continue }
            if held == nil { held = await sessionsLock.acquire() }
            guard held != nil else { return }
            // Another app may have typed into the session before the lock was taken.
            guard let pane = ready(timer, in: await herdrRestarter.inspectAgyPanes()),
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
                try await typeLine(prefix + "\n" + timer.schedule.prompt, into: pane)
            } catch HerdrPromptError.blocked, HerdrPromptError.retryable, AntigravityError.cliNotFound, AntigravityError.cliLaunch {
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
            // A session moves to the account the user picked, held out of rotation or not.
            if acct.disabled && source != Self.sessionSync { return nil }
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
                if failure.waitForExitUntil == nil, (failure.continueInterrupted || failure.awaitingPrompt == true),
                   failure.pane.conversationID == pane.conversationID,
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
                state = .switching
                reason = delayReason
                canResume = false
            } else if verifiedBinding != nil {
                state = .verified
                reason = nil
                canResume = false
            } else {
                state = .unverified
                reason = "Idle; session account identity not verified"
                canResume = settings.restartHerdrSessions && pane.hasExactConversationID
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
                state: .unverified,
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
