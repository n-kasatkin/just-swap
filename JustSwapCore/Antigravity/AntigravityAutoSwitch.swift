import Foundation

// MARK: - Switch Line & Headroom Math

public enum AntigravitySwitchMath {
    /// Minimum raw-headroom margin & no-return recovery bar (percentage points).
    public static let spentHeadroomPct: Double = 3.0
    /// Ratio factor in the all-above-threshold regime (`min(2 * active, active + 3)`).
    public static let horizonHeadroomRatio: Double = 2.0

    public struct BindingBucket: Sendable, Equatable {
        public var bucket: AntigravityQuotaBucket
        public var line: Double
        public var lineHeadroom: Double

        public init(bucket: AntigravityQuotaBucket, line: Double, lineHeadroom: Double) {
            self.bucket = bucket
            self.line = line
            self.lineHeadroom = lineHeadroom
        }

        /// Direct raw-percentage check against this bucket's own line.
        public var over: Bool { bucket.usedPct >= line }
        public var isExhausted: Bool { bucket.isSpent }
    }

    public static func windowLine(
        for bucket: AntigravityQuotaBucket,
        threshold: Double,
        weeklyThreshold: Double?
    ) -> Double {
        guard let weeklyThreshold, !bucket.isFiveHour else {
            return threshold
        }
        return weeklyThreshold
    }

    /// Policy headroom of one bucket mapped onto the 5h scale (`0% -> 100`, `line -> 100 - threshold`, `100% -> 0`).
    /// Bit-identical to `100 - pct` whenever `line == threshold`.
    public static func lineHeadroom(pct: Double, line: Double, threshold: Double) -> Double {
        if line == threshold {
            return 100.0 - pct
        }
        if pct <= line {
            guard line > 0 else { return 100.0 - threshold }
            return (100.0 - threshold) + threshold * (line - pct) / line
        }
        let denom = 100.0 - line
        guard denom > 0 else { return 0.0 }
        return (100.0 - threshold) * (100.0 - pct) / denom
    }

    /// The bucket holding an account back: over-line buckets first, then least policy headroom.
    public static func bindingBucket(
        for usage: AntigravityUsage,
        pool: AntigravityPoolTarget,
        threshold: Double,
        weeklyThreshold: Double?,
        scale: Double? = nil
    ) -> BindingBucket? {
        let buckets = usage.buckets(for: pool)
        guard !buckets.isEmpty else { return nil }
        let ruler = scale ?? threshold

        var best: BindingBucket?
        for bucket in buckets {
            let line = windowLine(for: bucket, threshold: threshold, weeklyThreshold: weeklyThreshold)
            let candidate = BindingBucket(
                bucket: bucket,
                line: line,
                lineHeadroom: lineHeadroom(pct: bucket.usedPct, line: line, threshold: ruler)
            )
            if let current = best {
                let candOver = candidate.over
                let currOver = current.over
                if (candOver && !currOver) || (candOver == currOver && candidate.lineHeadroom < current.lineHeadroom) {
                    best = candidate
                }
            } else {
                best = candidate
            }
        }
        return best
    }

    /// Physical raw headroom (`100 - max usedPct`) across the selected pool(s).
    public static func rawHeadroom(for usage: AntigravityUsage, pool: AntigravityPoolTarget) -> Double? {
        let buckets = usage.buckets(for: pool)
        guard let maxUsed = buckets.map(\.usedPct).max() else { return nil }
        return max(0.0, 100.0 - maxUsed)
    }

    /// Earliest weekly bucket reset timestamp within the selected pool(s).
    public static func weeklyResetDate(for usage: AntigravityUsage, pool: AntigravityPoolTarget) -> Date? {
        usage.buckets(for: pool)
            .filter(\.isWeekly)
            .compactMap(\.resetAt)
            .min()
    }

    /// Earliest reset timestamp among spent buckets (falling back to any bucket in the selected pool).
    public static func earliestResetDate(for usage: AntigravityUsage, pool: AntigravityPoolTarget) -> Date? {
        let buckets = usage.buckets(for: pool)
        let spentResets = buckets.filter(\.isSpent).compactMap(\.resetAt)
        if let earliest = spentResets.min() {
            return earliest
        }
        return buckets.compactMap(\.resetAt).min()
    }

    /// All-above-threshold margin check on RAW headroom:
    /// `candidate >= min(active * 2.0, active + 3.0)`.
    public static func allAboveMarginMet(candidateRawHeadroom: Double, activeRawHeadroom: Double) -> Bool {
        let required = min(
            activeRawHeadroom * horizonHeadroomRatio,
            activeRawHeadroom + spentHeadroomPct
        )
        return candidateRawHeadroom >= required
    }
}

// MARK: - AutoSwitch State & Engine

public actor AntigravityAutoSwitchEngine {
    public struct PersistedState: Codable, Sendable, Equatable {
        public var lastSwitchAt: Date?
        public var lastLeftSlot: Int?
        public var lastLeftRawHeadroom: Double?
        public var consecutiveUnhealthyTicks: Int
        public var unhealthySlot: Int?

        public init(
            lastSwitchAt: Date? = nil,
            lastLeftSlot: Int? = nil,
            lastLeftRawHeadroom: Double? = nil,
            consecutiveUnhealthyTicks: Int = 0,
            unhealthySlot: Int? = nil
        ) {
            self.lastSwitchAt = lastSwitchAt
            self.lastLeftSlot = lastLeftSlot
            self.lastLeftRawHeadroom = lastLeftRawHeadroom
            self.consecutiveUnhealthyTicks = consecutiveUnhealthyTicks
            self.unhealthySlot = unhealthySlot
        }
    }

    public nonisolated let vault: AntigravityVault
    public nonisolated let usageService: AntigravityUsageService
    public nonisolated let cli: any AntigravityCLIProtocol
    public nonisolated let herdrRestarter: any AntigravityHerdrRestarting
    public nonisolated let coordinator: AntigravitySwitchCoordinator
    private let detectExhaustion: @Sendable (_ since: Date, _ now: Date) -> AntigravityQuotaExhaustionSignal?
    /// Whether a window shows the limits.
    private let limitsShown: @Sendable () async -> Bool
    private let now: @Sendable () -> Date
    /// A switch starts only from readings at most this old.
    private static let switchReadingAge: TimeInterval = 60

    private var state: PersistedState
    private var lastWatchdogEventDate: Date
    private var lastWatchdogRetryAt: Date?
    private var watchdogUnconfirmedCount = 0
    private var watchdogRetryAttempts = 0
    private var watchdogRetryActiveSlot: Int?
    private var watchdogRetryActiveEmail: String?
    private var lastWatchdogErrorMessage: String?
    private var automaticEnabled = true
    private var evaluationInFlight = false
    private var watchdogEvictedAtBySlot: [Int: Date] = [:]
    private var loopTask: Task<Void, Never>?
    private var sleepTask: Task<Void, Never>?
    private var sleepContinuation: CheckedContinuation<Void, Never>?
    /// Woken during a look: the next one follows at once.
    private var wakePending = false
    private var subscribers: [UUID: AsyncStream<AntigravityAutoEvent>.Continuation] = [:]
    private var onEventHandler: (@Sendable (AntigravityAutoEvent) async -> Void)?

    public init(
        vault: AntigravityVault,
        usageService: AntigravityUsageService,
        cli: any AntigravityCLIProtocol = AntigravityCLI(),
        herdrRestarter: any AntigravityHerdrRestarting = AntigravityHerdrRestarter(),
        coordinator: AntigravitySwitchCoordinator? = nil,
        logWatchdog: AntigravityLogWatchdog = AntigravityLogWatchdog(earliestStart: AntigravityProcessScanner.earliestStart),
        detectExhaustion: (@Sendable (_ since: Date, _ now: Date) -> AntigravityQuotaExhaustionSignal?)? = nil,
        limitsShown: @escaping @Sendable () async -> Bool = { true },
        now: @escaping @Sendable () -> Date = { Date() },
        onEvent: (@Sendable (AntigravityAutoEvent) async -> Void)? = nil
    ) {
        self.vault = vault
        self.usageService = usageService
        self.cli = cli
        self.herdrRestarter = herdrRestarter
        self.coordinator = coordinator ?? AntigravitySwitchCoordinator(
            vault: vault,
            cli: cli,
            herdrRestarter: herdrRestarter,
            usageStore: usageService.store,
            now: now
        )
        if let detectExhaustion {
            self.detectExhaustion = detectExhaustion
        } else {
            self.detectExhaustion = { since, currentNow in
                logWatchdog.detectRecentExhaustion(since: since, now: currentNow)
            }
        }
        self.limitsShown = limitsShown
        self.now = now
        self.lastWatchdogEventDate = now()
        self.onEventHandler = onEvent
        self.state = (try? AntigravityAtomicIO.readJSON(PersistedState.self, from: vault.autoswitchStateURL))
            ?? PersistedState()
    }

    public var isRunning: Bool {
        loopTask != nil && !(loopTask?.isCancelled ?? true)
    }

    public func currentState() -> PersistedState {
        state
    }

    public func setOnEvent(_ handler: (@Sendable (AntigravityAutoEvent) async -> Void)?) {
        onEventHandler = handler
    }

    public func eventStream() -> AsyncStream<AntigravityAutoEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            subscribers[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeSubscriber(id) }
            }
        }
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers.removeValue(forKey: id)
    }

    public func start() {
        guard loopTask == nil else { return }
        automaticEnabled = true
        wakePending = false
        lastWatchdogEventDate = max(lastWatchdogEventDate, now())
        loopTask = Task { [weak self] in
            await self?.runLoop()
        }
    }

    public func stop(cancelPending: Bool = true) async {
        automaticEnabled = false
        loopTask?.cancel()
        loopTask = nil
        endSleep()
        if cancelPending {
            await coordinator.cancelPendingAutomaticSwitch(reason: "Autoswitch disabled")
            _ = await coordinator.refreshSessionState()
        }
    }

    public func switchManually(toSlot slot: Int, expectedEmail: String?,
                               requestID: UUID? = nil) async -> AntigravitySwitchOutcome {
        let outcome = await coordinator.requestSwitch(toSlot: slot, source: .manual, expectedEmail: expectedEmail,
                                                      requestID: requestID)
        switch outcome {
        case .switched, .noChange(reason: "already-active"):
            // A quota error from the previous account must not evict the new one.
            lastWatchdogEventDate = max(lastWatchdogEventDate, now().addingTimeInterval(0.001))
            resetWatchdogRetryState()
        default: break
        }
        return outcome
    }

    /// Finishes recoveries and moves sessions to the active account: with automatic switching off,
    /// only those a switch left behind.
    @discardableResult
    public func reconcilePendingSwitch(allowSessionSync: Bool = true) async -> AntigravitySwitchOutcome? {
        guard !evaluationInFlight else { return nil }
        evaluationInFlight = true
        defer { evaluationInFlight = false }
        return await coordinator.reconcileAndProcessPending(allowSessionSync: allowSessionSync,
                                                            leftBehindOnly: !automaticEnabled)
    }

    private func canEvaluateAutomaticSwitch() async -> Bool {
        guard !(await coordinator.hasDurableRecovery) else { return false }
        if let pending = await coordinator.currentState().pendingSwitch,
           !pending.source.isAutomatic {
            return false
        }
        return automaticEnabled && !Task.isCancelled
    }

    /// Scans recent `agy` CLI logs for hard HTTP 429 / `RESOURCE_EXHAUSTED` quota errors while
    /// interactive `agy` sessions are running, and triggers an emergency quota-interrupt switch
    /// when a healthy alternative slot is available.
    @discardableResult
    public func checkQuotaExhaustionWatchdog(now overrideNow: Date? = nil) async -> AntigravitySwitchOutcome? {
        guard !evaluationInFlight else { return nil }
        evaluationInFlight = true
        defer { evaluationInFlight = false }

        let checkNow = overrideNow ?? now()
        guard await canEvaluateAutomaticSwitch() else { return nil }

        // Without a session there is nothing to switch, and no reason to look at the logs.
        let initialPIDs = Set(cli.runningAgyPIDs())
        guard !initialPIDs.isEmpty else { return nil }
        guard let signal = detectExhaustion(lastWatchdogEventDate, checkNow),
              signal.detectedAt >= lastWatchdogEventDate else {
            return nil
        }

        if let retryAt = lastWatchdogRetryAt, checkNow < retryAt {
            return nil
        }
        // Keep unconfirmed/backoff counters intact so repeated 429 lines cannot defeat
        // the cap or hammer active usage refresh.

        func deferSignal(baseSeconds: TimeInterval = 10, maxSeconds: TimeInterval = 300) {
            let delay = min(maxSeconds, baseSeconds * pow(2.0, Double(min(watchdogRetryAttempts, 5))))
            watchdogRetryAttempts += 1
            lastWatchdogRetryAt = checkNow.addingTimeInterval(delay)
        }

        func consumeSignal() {
            lastWatchdogEventDate = max(
                lastWatchdogEventDate,
                max(signal.detectedAt, checkNow).addingTimeInterval(0.001)
            )
            resetWatchdogRetryState()
        }

        let settings = (try? await vault.loadSettings()) ?? .defaults
        guard var roster = try? await usageService.listAccounts(),
              let initialActive = roster.activeAccount else {
            deferSignal()
            return nil
        }
        if let trackedSlot = watchdogRetryActiveSlot,
           trackedSlot != initialActive.number || watchdogRetryActiveEmail != initialActive.email {
            resetWatchdogRetryState()
        }
        watchdogRetryActiveSlot = initialActive.number
        watchdogRetryActiveEmail = initialActive.email

        // Force-refresh active slot and refresh due/eligible candidates via isolated probing.
        // Old terminals can still report 429s after a manual switch.
        guard let current = try? await usageService.refreshSlot(initialActive.number, force: true) else {
            deferSignal()
            return nil
        }
        guard current.email == initialActive.email else {
            resetWatchdogRetryState()
            return nil
        }
        guard current.usageError == nil, let usage = current.usage else {
            deferSignal()
            return nil
        }
        guard AntigravitySwitchMath.bindingBucket(
            for: usage, pool: settings.pool, threshold: current.threshold ?? settings.threshold,
            weeklyThreshold: settings.weeklyThreshold, scale: settings.threshold
        )?.over == true else {
            watchdogUnconfirmedCount += 1
            if watchdogUnconfirmedCount >= 2 {
                consumeSignal()
            } else {
                lastWatchdogRetryAt = checkNow.addingTimeInterval(15)
            }
            return nil
        }
        let watermark = lastWatchdogEventDate
        for acct in roster.accounts where acct.number != initialActive.number
            && acct.isEnabled
            && acct.quarantine == nil
            && acct.hasStoredCredential
            && (acct.health(for: settings.pool, now: checkNow).verificationURL == nil
                || (acct.usageRetryAt ?? .distantPast) <= checkNow)
        {
            _ = try? await usageService.refreshSlot(acct.number, force: false)
        }
        roster = (try? await usageService.listAccounts()) ?? roster

        guard let active = roster.activeAccount, active.number == initialActive.number, active.email == initialActive.email else {
            resetWatchdogRetryState()
            return nil
        }

        let evictionWindow = max(TimeInterval(settings.cooldownSeconds), 300.0)
        watchdogEvictedAtBySlot = watchdogEvictedAtBySlot.filter { _, evictedAt in
            checkNow.timeIntervalSince(evictedAt) < evictionWindow
        }

        let pool = settings.pool
        let globalThreshold = settings.threshold
        let weeklyThreshold = settings.weeklyThreshold
        let activeRawHeadroom = active.usage.flatMap { AntigravitySwitchMath.rawHeadroom(for: $0, pool: pool) }

        struct Candidate {
            var account: AntigravityAccount
            var binding: AntigravitySwitchMath.BindingBucket
            var rawHeadroom: Double
            var weeklyReset: Date?
            var priority: Int { account.priority ?? 0 }
            var isUnderAllLines: Bool { !binding.over }
        }

        func candidates(_ accounts: [AntigravityAccount]) -> [Candidate] {
            accounts.compactMap { acct in
                guard acct.number != active.number,
                      watchdogEvictedAtBySlot[acct.number] == nil,
                      acct.isEnabled,
                      acct.quarantine == nil,
                      acct.hasStoredCredential,
                      acct.usageError == nil,
                      acct.health(for: pool, now: checkNow).verificationURL == nil,
                      let usage = acct.usage,
                      let binding = AntigravitySwitchMath.bindingBucket(
                          for: usage,
                          pool: pool,
                          threshold: acct.threshold ?? globalThreshold,
                          weeklyThreshold: weeklyThreshold,
                          scale: globalThreshold
                      ),
                      let rawHeadroom = AntigravitySwitchMath.rawHeadroom(for: usage, pool: pool),
                      rawHeadroom > 0 else {
                    return nil
                }
                return Candidate(
                    account: acct,
                    binding: binding,
                    rawHeadroom: rawHeadroom,
                    weeklyReset: AntigravitySwitchMath.weeklyResetDate(for: usage, pool: pool)
                )
            }
        }

        func choose(_ candidates: [Candidate]) -> Candidate? {
            switch settings.strategy {
            case "priority-consume-first":
                return candidates
                    .filter(\.isUnderAllLines)
                    .sorted { lhs, rhs in
                        if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
                        let lr = lhs.weeklyReset ?? .distantFuture
                        let rr = rhs.weeklyReset ?? .distantFuture
                        if lr != rr { return lr < rr }
                        if lhs.binding.lineHeadroom != rhs.binding.lineHeadroom {
                            return lhs.binding.lineHeadroom > rhs.binding.lineHeadroom
                        }
                        return lhs.account.number < rhs.account.number
                    }
                    .first
            case "consume-first":
                let underLine = candidates
                    .filter(\.isUnderAllLines)
                    .sorted { lhs, rhs in
                        let lr = lhs.weeklyReset ?? .distantFuture
                        let rr = rhs.weeklyReset ?? .distantFuture
                        if lr != rr { return lr < rr }
                        if lhs.binding.lineHeadroom != rhs.binding.lineHeadroom {
                            return lhs.binding.lineHeadroom > rhs.binding.lineHeadroom
                        }
                        return lhs.account.number < rhs.account.number
                    }
                return underLine.first ?? candidates.sorted { lhs, rhs in
                    let lr = lhs.weeklyReset ?? .distantFuture
                    let rr = rhs.weeklyReset ?? .distantFuture
                    if lr != rr { return lr < rr }
                    if lhs.rawHeadroom != rhs.rawHeadroom { return lhs.rawHeadroom > rhs.rawHeadroom }
                    return lhs.account.number < rhs.account.number
                }.first
            default: // "best" & "weekly-first" emergency ordering
                return candidates.sorted { lhs, rhs in
                    if lhs.binding.lineHeadroom != rhs.binding.lineHeadroom {
                        return lhs.binding.lineHeadroom > rhs.binding.lineHeadroom
                    }
                    if lhs.rawHeadroom != rhs.rawHeadroom { return lhs.rawHeadroom > rhs.rawHeadroom }
                    return lhs.account.number < rhs.account.number
                }.first
            }
        }

        // The active account can't go on: where no fresh reading can be had, the last trusted ones decide.
        var reread: [String: Date] = [:]
        func nextTarget() -> Candidate? {
            choose(candidates(roster.accounts.filter { !isUnread($0, since: reread) }))
                ?? choose(candidates(roster.accounts.map { trusted($0, pool: pool, now: checkNow) }))
        }
        // Each target is read again at most once.
        var chosen = nextTarget()
        while let target = chosen, reread[target.account.email] == nil, isOutdated(target.account, now: now()) {
            reread[target.account.email] = target.account.lastGoodFetchedAt ?? .distantPast
            _ = try? await usageService.refreshSlot(target.account.number, force: true)
            roster = (try? await usageService.listAccounts()) ?? roster
            chosen = nextTarget()
        }

        guard let target = chosen else {
            consumeSignal()
            let msg = "Quota exhaustion detected (\(signal.reason)), but no healthy alternative slot is available; leaving sessions untouched"
            await vault.appendLog(level: "WARNING", message: msg)
            _ = await publish(.noSwitch(
                timestamp: checkNow,
                reason: "quota-exhausted-no-candidate",
                detail: msg
            ))
            return .noChange(reason: "no-healthy-alternative")
        }

        await vault.appendLog(
            level: "INFO",
            message: "Quota exhaustion detected (\(signal.reason)); requesting emergency switch to slot \(target.account.number)"
        )
        guard await canEvaluateAutomaticSwitch(), Set(cli.runningAgyPIDs()) == initialPIDs else {
            deferSignal()
            return nil
        }
        guard watermark == lastWatchdogEventDate else {
            resetWatchdogRetryState()
            return nil
        }
        let outcome = await coordinator.requestSwitch(
            toSlot: target.account.number,
            source: .automatic(trigger: "quota-exhausted"),
            expectedEmail: target.account.email,
            expectedSourceEmail: active.email
        )

        switch outcome {
        case .switched(let coordinated):
            consumeSignal()
            _ = await recordAutomaticSwitch(
                coordinated: coordinated,
                trigger: "quota-exhausted",
                timestamp: checkNow,
                leftSlot: active.number,
                leftRawHeadroom: activeRawHeadroom
            )
        case .supersededByManual:
            consumeSignal()
            _ = await publish(.noSwitch(
                timestamp: checkNow,
                reason: "manual-pending",
                detail: "Manual switch is pending"
            ))
        case .noChange(let reason):
            if reason == "commit-in-progress" || reason == "recovery-in-progress" || reason == "cancelled" {
                deferSignal()
            } else {
                consumeSignal()
            }
            _ = await publish(.noSwitch(
                timestamp: checkNow,
                reason: reason,
                detail: nil
            ))
        case .failed(let message, _):
            deferSignal()
            if lastWatchdogErrorMessage != message {
                lastWatchdogErrorMessage = message
                _ = await publish(.error(timestamp: now(), message: message))
            }
        }

        return outcome
    }

    /// Asks for a look now.
    public func wake() {
        if sleepContinuation == nil { wakePending = true } else { endSleep() }
    }

    private func endSleep() {
        sleepTask?.cancel()
        sleepTask = nil
        if let cont = sleepContinuation {
            sleepContinuation = nil
            cont.resume()
        }
    }

    private func runLoop() async {
        while !Task.isCancelled {
            _ = await runTickOnce(skipRefresh: false)
            guard !Task.isCancelled else { break }

            let settings = (try? await vault.loadSettings()) ?? .defaults
            let sleepSeconds = max(15.0, settings.intervalSeconds)
            let ts = now()
            await emit(.sleep(timestamp: ts, seconds: sleepSeconds, until: ts.addingTimeInterval(sleepSeconds)))

            await interruptibleSleep(seconds: sleepSeconds)
        }
    }

    private func interruptibleSleep(seconds: TimeInterval) async {
        if wakePending {
            wakePending = false
            return
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                sleepContinuation = cont
                let nanos = UInt64(max(0.05, seconds) * 1_000_000_000)
                sleepTask?.cancel()
                sleepTask = Task { [weak self] in
                    do {
                        try await Task.sleep(nanoseconds: nanos)
                    } catch {
                        return
                    }
                    await self?.endSleep()
                }
            }
        } onCancel: {
            Task { await self.endSleep() }
        }
    }

    // MARK: - Single Deterministic Tick

    /// Executes one complete evaluation tick:
    /// 1. Optional Keychain drift guard (`guardKeychainDrift`)
    /// 2. Refresh due usage readings (unless `skipRefresh` is true)
    /// 3. Evaluate strategy (`best`, `weekly-first`, `consume-first`, `priority-consume-first`)
    /// 4. Enforce anti-flap (cooldown, hysteresis, no-return bar, all-above raw headroom)
    /// 5. Execute transactional switch if warranted and persist `autoswitch_state.json`.
    @discardableResult
    public func runTickOnce(skipRefresh: Bool = false) async -> [AntigravityAutoEvent] {
        guard !evaluationInFlight else { return [] }
        evaluationInFlight = true
        defer { evaluationInFlight = false }
        return await evaluateTick(skipRefresh: skipRefresh).events
    }

    /// Whether the account's reading is too old to switch on and no pause after a failed one runs.
    private func isOutdated(_ account: AntigravityAccount, now: Date) -> Bool {
        now >= account.usageRetryAt ?? .distantPast
            && account.usage.map { now.timeIntervalSince($0.fetchedAt) > Self.switchReadingAge } == true
    }

    /// Whether reading the account again, noted in `reread` with the time of its last reading, brought nothing new.
    private func isUnread(_ account: AntigravityAccount, since reread: [String: Date]) -> Bool {
        reread[account.email].map { $0 == account.lastGoodFetchedAt } == true
    }

    /// The account with its last good reading where its newest try failed, while that reading counts
    /// and the failure says nothing against the account itself.
    private func trusted(_ account: AntigravityAccount, pool: AntigravityPoolTarget, now: Date) -> AntigravityAccount {
        guard account.usageError != nil, let readAt = account.lastGoodFetchedAt,
              now.timeIntervalSince(readAt) <= AntigravityUsageStore.trustMaxAgeSeconds else { return account }
        var account = account
        account.usage = nil
        switch account.health(for: pool, now: now) {
        case .fetchError, .keychainUnavailable:
            account.usage = account.lastGoodUsage
            account.usageError = nil
        default: break
        }
        return account
    }

    /// `reread`: the accounts of a chosen switch that this tick has read again, each once, with the
    /// times of their readings until then.
    private func evaluateTick(
        skipRefresh: Bool, reread: [String: Date] = [:]
    ) async -> (events: [AntigravityAutoEvent], outcome: AntigravitySwitchOutcome?) {
        guard await canEvaluateAutomaticSwitch() else { return ([], nil) }
        var emitted: [AntigravityAutoEvent] = []

        let currentNow = now()
        let settings: AntigravitySettings
        do {
            settings = try await vault.loadSettings()
        } catch {
            emitted.append(await publish(.error(timestamp: currentNow, message: error.localizedDescription)))
            return (emitted, .failed(error.localizedDescription))
        }

        // A manual login can happen between stopping agy and reopening it.
        if settings.guardKeychainDrift {
            if let drift = try? await vault.checkAndGuardKeychainDrift(),
               drift.drifted,
               let expectedSlot = drift.expectedSlot,
               let expectedEmail = drift.expectedEmail
            {
                emitted.append(await publish(.keychainDriftDetected(
                    timestamp: now(),
                    expectedSlot: expectedSlot,
                    expectedEmail: expectedEmail,
                    actualEmail: drift.actualEmail,
                    reasserted: drift.reasserted
                )))
                return (emitted, nil)
            }
        }

        // 2. Load roster and optionally refresh due slots.
        let initialPIDs = Set(cli.runningAgyPIDs())
        var roster: AntigravityRoster
        do {
            roster = try await usageService.listAccounts()
            if !skipRefresh && reread.isEmpty {
                let lastTry = roster.activeAccount?.usageLastAttemptAt ?? .distantPast
                let atRest = await !limitsShown() && !cli.isSpending(since: lastTry)
                if await usageService.refreshDue(roster.accounts, atRest: atRest) {
                    let sourceEmail = roster.activeAccount?.email
                    roster = try await usageService.listAccounts()
                    guard roster.activeAccount?.email == sourceEmail else { return (emitted, nil) }
                }
            }
        } catch {
            emitted.append(await publish(.error(timestamp: now(), message: error.localizedDescription)))
            return (emitted, .failed(error.localizedDescription))
        }

        guard var listed = roster.activeAccount else {
            emitted.append(await publish(.noSwitch(timestamp: now(), reason: "no-active-account", detail: "No active Antigravity slot configured")))
            return (emitted, nil)
        }
        // A failed second reading leaves this tick the one it started from.
        if isUnread(listed, since: reread) { listed.usage = listed.lastGoodUsage }
        let active = listed

        let tickNow = now()
        let pool = settings.pool
        let globalThreshold = settings.threshold
        let weeklyThreshold = settings.weeklyThreshold

        // Build per-slot metrics & poll event.
        struct EvaluatedSlot {
            var account: AntigravityAccount
            var slotThreshold: Double
            var binding: AntigravitySwitchMath.BindingBucket?
            var rawHeadroom: Double?
            var weeklyReset: Date?

            var priority: Int { account.priority ?? 0 }
            var isUnderAllLines: Bool { binding.map { !$0.over } ?? false }
            var isExhausted: Bool {
                if let raw = rawHeadroom, raw <= 0 { return true }
                return binding?.isExhausted == true
            }
        }

        @Sendable func evaluate(_ account: AntigravityAccount) -> EvaluatedSlot {
            let t = account.threshold ?? globalThreshold
            let u = account.usage
            return EvaluatedSlot(
                account: account,
                slotThreshold: t,
                binding: u.flatMap {
                    AntigravitySwitchMath.bindingBucket(
                        for: $0,
                        pool: pool,
                        threshold: t,
                        weeklyThreshold: weeklyThreshold,
                        scale: globalThreshold
                    )
                },
                rawHeadroom: u.flatMap { AntigravitySwitchMath.rawHeadroom(for: $0, pool: pool) },
                weeklyReset: u.flatMap { AntigravitySwitchMath.weeklyResetDate(for: $0, pool: pool) }
            )
        }

        let evaluatedActive = evaluate(active)
        let evaluatedAll = roster.accounts.map(evaluate)

        var headroomBySlot: [Int: Double?] = [:]
        var fetchErrors: [Int: String] = [:]
        for item in evaluatedAll {
            headroomBySlot[item.account.number] = item.rawHeadroom
            if (item.binding == nil || item.account.health(for: pool).verificationURL != nil), let err = item.account.usageError {
                fetchErrors[item.account.number] = err
            }
        }

        if reread.isEmpty {
            emitted.append(await publish(.poll(
                timestamp: tickNow,
                activeSlot: active.number,
                activeEmail: active.email,
                headroomBySlot: headroomBySlot,
                threshold: evaluatedActive.slotThreshold,
                weeklyThreshold: weeklyThreshold,
                pool: pool,
                fetchErrors: fetchErrors
            )))
        }

        // 3. Track active unhealthy ticks.
        let activeQuarantined = active.quarantine != nil
        let activeNeedsVerification = active.health(for: pool).verificationURL != nil
        let activeUnreadable = evaluatedActive.binding == nil || activeNeedsVerification
        if activeUnreadable && !activeQuarantined {
            if state.unhealthySlot == active.number {
                state.consecutiveUnhealthyTicks += 1
            } else {
                state.unhealthySlot = active.number
                state.consecutiveUnhealthyTicks = 1
            }
            saveState()
        } else {
            if state.consecutiveUnhealthyTicks != 0 || state.unhealthySlot != nil {
                state.consecutiveUnhealthyTicks = 0
                state.unhealthySlot = nil
                saveState()
            }
        }

        // Eligible for selection (requires no active verification gate).
        @Sendable func eligible(_ item: EvaluatedSlot) -> Bool {
            item.account.number != active.number
                && item.account.isEnabled
                && item.account.quarantine == nil
                && item.account.hasStoredCredential
                && item.account.health(for: pool).verificationURL == nil
        }
        let peers = evaluatedAll.filter(eligible)
        @Sendable func readable(_ item: EvaluatedSlot) -> Bool { item.binding != nil && item.account.usageError == nil }
        let candidates = peers.filter { readable($0) && !isUnread($0.account, since: reread) }

        // Release no-return bar once the previously-left account has recovered >= SPENT_HEADROOM_PCT.
        if let leftSlot = state.lastLeftSlot,
           let leftRaw = state.lastLeftRawHeadroom,
           let leftEval = evaluatedAll.first(where: { $0.account.number == leftSlot }),
           let currentLeftRaw = leftEval.rawHeadroom
        {
            if currentLeftRaw >= leftRaw + AntigravitySwitchMath.spentHeadroomPct {
                state.lastLeftSlot = nil
                state.lastLeftRawHeadroom = nil
                saveState()
            }
        }

        let activeExhausted = evaluatedActive.isExhausted
        let activeOverLine = evaluatedActive.binding?.over == true
        let activeUnhealthyFailover = activeUnreadable && state.consecutiveUnhealthyTicks >= settings.unhealthyTicks
        let isEmergency = activeQuarantined || activeExhausted || activeUnhealthyFailover

        // Transient unreadable ticks must wait `settings.unhealthyTicks` regardless of strategy.
        if activeUnreadable && !isEmergency {
            emitted.append(await publish(.noSwitch(
                timestamp: tickNow,
                reason: "unhealthy-wait",
                detail: "Active slot unreadable (\(state.consecutiveUnhealthyTicks)/\(settings.unhealthyTicks))"
            )))
            return (emitted, nil)
        }

        guard await canEvaluateAutomaticSwitch() else { return (emitted, nil) }

        // Check if active is healthy and below line when strategy doesn't leave early.
        let strategy = settings.strategy
        let leavesBeforeLine = (strategy == "consume-first" || strategy == "priority-consume-first")

        if !isEmergency && !activeOverLine && !leavesBeforeLine {
            await coordinator.cancelPendingAutomaticSwitch(reason: "Active slot is below threshold")
            if let b = evaluatedActive.binding {
                emitted.append(await publish(.noSwitch(
                    timestamp: tickNow,
                    reason: "below-threshold",
                    detail: "\(b.bucket.window) \(Int(b.bucket.usedPct.rounded()))% < \(Int(b.line.rounded()))%"
                )))
            }
            return (emitted, nil)
        }

        // Cooldown enforcement (bypassed only on hard emergencies).
        if !isEmergency, let lastSwitch = state.lastSwitchAt {
            let elapsed = tickNow.timeIntervalSince(lastSwitch)
            if elapsed < settings.cooldownSeconds {
                let remaining = Int((settings.cooldownSeconds - elapsed).rounded(.up))
                emitted.append(await publish(.noSwitch(
                    timestamp: tickNow,
                    reason: "cooldown",
                    detail: "Cooldown active (\(remaining)s remaining)"
                )))
                return (emitted, nil)
            }
        }

        // Helper: filter no-return bar for non-emergency moves.
        let lastLeftSlot = state.lastLeftSlot
        @Sendable func applyNoReturnBar(_ poolList: [EvaluatedSlot]) -> [EvaluatedSlot] {
            guard !isEmergency, let barred = lastLeftSlot else { return poolList }
            return poolList.filter { $0.account.number != barred }
        }

        // Determine trigger & target candidate per strategy.
        var trigger: String
        if activeQuarantined {
            trigger = "quarantined"
        } else if activeUnhealthyFailover {
            trigger = "unhealthy-failover"
        } else if activeExhausted {
            trigger = "at-limit"
        } else if activeOverLine {
            trigger = "proactive"
        } else {
            trigger = strategy
        }

        @Sendable func choose(_ candidates: [EvaluatedSlot]) -> (EvaluatedSlot?, String?) {
            let chosen: EvaluatedSlot?
            let noSwitchReason: String?

            switch strategy {
            case "priority-consume-first":
                let underLine = applyNoReturnBar(candidates.filter(\.isUnderAllLines))
                let sorted = underLine.sorted { lhs, rhs in
                    if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
                    let lr = lhs.weeklyReset ?? .distantFuture
                    let rr = rhs.weeklyReset ?? .distantFuture
                    if lr != rr { return lr < rr }
                    let lh = lhs.binding?.lineHeadroom ?? -1
                    let rh = rhs.binding?.lineHeadroom ?? -1
                    if lh != rh { return lh > rh }
                    return lhs.account.number < rhs.account.number
                }

                if isEmergency || activeOverLine {
                    // Strictly lands only on under-line accounts even at limit / unhealthy!
                    chosen = sorted.first
                    noSwitchReason = chosen == nil ? "no-under-line-candidate" : nil
                } else {
                    // Before line: leave only for a higher tier, or same tier with sooner weekly reset.
                    let activePriority = evaluatedActive.priority
                    let activeReset = evaluatedActive.weeklyReset ?? .distantFuture
                    let better = sorted.first { cand in
                        if cand.priority > activePriority { return true }
                        if cand.priority == activePriority, let candReset = cand.weeklyReset, candReset < activeReset {
                            return true
                        }
                        return false
                    }
                    chosen = better
                    noSwitchReason = chosen == nil ? "priority-hold" : nil
                }

            case "consume-first":
                let underLine = applyNoReturnBar(candidates.filter(\.isUnderAllLines))
                let sortedUnderLine = underLine.sorted { lhs, rhs in
                    let lr = lhs.weeklyReset ?? .distantFuture
                    let rr = rhs.weeklyReset ?? .distantFuture
                    if lr != rr { return lr < rr }
                    let lh = lhs.binding?.lineHeadroom ?? -1
                    let rh = rhs.binding?.lineHeadroom ?? -1
                    if lh != rh { return lh > rh }
                    return lhs.account.number < rhs.account.number
                }

                if !isEmergency && !activeOverLine {
                    let activeReset = evaluatedActive.weeklyReset ?? .distantFuture
                    let earlier = sortedUnderLine.first { cand in
                        if let candReset = cand.weeklyReset {
                            return candReset < activeReset
                        }
                        return false
                    }
                    chosen = earlier
                    noSwitchReason = chosen == nil ? "consume-first-hold" : nil
                } else if let bestUnder = sortedUnderLine.first {
                    chosen = bestUnder
                    noSwitchReason = nil
                } else if isEmergency {
                    // At limit or unhealthy: any non-exhausted candidate qualifies.
                    let withRoom = candidates
                        .filter { ($0.rawHeadroom ?? 0) > 0 }
                        .sorted { lhs, rhs in
                            let lr = lhs.weeklyReset ?? .distantFuture
                            let rr = rhs.weeklyReset ?? .distantFuture
                            if lr != rr { return lr < rr }
                            return (lhs.rawHeadroom ?? 0) > (rhs.rawHeadroom ?? 0)
                        }
                    chosen = withRoom.first
                    noSwitchReason = chosen == nil ? "all-exhausted" : nil
                } else {
                    // All-above-threshold raw-headroom regime.
                    let activeRaw = evaluatedActive.rawHeadroom ?? 0
                    let betterRaw = applyNoReturnBar(candidates)
                        .filter { cand in
                            guard let raw = cand.rawHeadroom, raw > 0 else { return false }
                            return AntigravitySwitchMath.allAboveMarginMet(candidateRawHeadroom: raw, activeRawHeadroom: activeRaw)
                        }
                        .sorted { ($0.rawHeadroom ?? 0) > ($1.rawHeadroom ?? 0) }
                    chosen = betterRaw.first
                    noSwitchReason = chosen == nil ? "all-above-margin-not-met" : nil
                }

            case "weekly-first":
                if isEmergency {
                    let withRoom = candidates
                        .filter { ($0.rawHeadroom ?? 0) > 0 }
                        .sorted { lhs, rhs in
                            let lh = lhs.binding?.lineHeadroom ?? -1
                            let rh = rhs.binding?.lineHeadroom ?? -1
                            if lh != rh { return lh > rh }
                            return (lhs.rawHeadroom ?? 0) > (rhs.rawHeadroom ?? 0)
                        }
                    chosen = withRoom.first
                    noSwitchReason = chosen == nil ? "all-exhausted" : nil
                } else {
                    let activeLineH = evaluatedActive.binding?.lineHeadroom ?? 0
                    let underLine = applyNoReturnBar(candidates.filter(\.isUnderAllLines))
                    let hysteresisQualifiers = underLine.filter { cand in
                        guard let h = cand.binding?.lineHeadroom else { return false }
                        return h >= activeLineH + settings.hysteresisPct
                    }
                    if let bestWeekly = hysteresisQualifiers.sorted(by: { lhs, rhs in
                        let lr = lhs.weeklyReset ?? .distantFuture
                        let rr = rhs.weeklyReset ?? .distantFuture
                        if lr != rr { return lr < rr }
                        let lh = lhs.binding?.lineHeadroom ?? -1
                        let rh = rhs.binding?.lineHeadroom ?? -1
                        if lh != rh { return lh > rh }
                        return lhs.account.number < rhs.account.number
                    }).first {
                        chosen = bestWeekly
                        noSwitchReason = nil
                    } else if underLine.isEmpty {
                        // All-above-threshold raw-headroom regime.
                        let activeRaw = evaluatedActive.rawHeadroom ?? 0
                        let betterRaw = applyNoReturnBar(candidates)
                            .filter { cand in
                                guard let raw = cand.rawHeadroom, raw > 0 else { return false }
                                return AntigravitySwitchMath.allAboveMarginMet(candidateRawHeadroom: raw, activeRawHeadroom: activeRaw)
                            }
                            .sorted { ($0.rawHeadroom ?? 0) > ($1.rawHeadroom ?? 0) }
                        chosen = betterRaw.first
                        noSwitchReason = chosen == nil ? "all-above-margin-not-met" : nil
                    } else {
                        chosen = nil
                        noSwitchReason = "hysteresis"
                    }
                }

            default: // "best"
                if isEmergency {
                    let withRoom = candidates
                        .filter { ($0.rawHeadroom ?? 0) > 0 }
                        .sorted { lhs, rhs in
                            let lh = lhs.binding?.lineHeadroom ?? -1
                            let rh = rhs.binding?.lineHeadroom ?? -1
                            if lh != rh { return lh > rh }
                            return (lhs.rawHeadroom ?? 0) > (rhs.rawHeadroom ?? 0)
                        }
                    chosen = withRoom.first
                    noSwitchReason = chosen == nil ? "all-exhausted" : nil
                } else {
                    let activeLineH = evaluatedActive.binding?.lineHeadroom ?? 0
                    let underLine = applyNoReturnBar(candidates.filter(\.isUnderAllLines))
                    let hysteresisQualifiers = underLine.filter { cand in
                        guard let h = cand.binding?.lineHeadroom else { return false }
                        return h >= activeLineH + settings.hysteresisPct
                    }
                    if let bestRoom = hysteresisQualifiers.sorted(by: { lhs, rhs in
                        let lh = lhs.binding?.lineHeadroom ?? -1
                        let rh = rhs.binding?.lineHeadroom ?? -1
                        if lh != rh { return lh > rh }
                        return lhs.account.number < rhs.account.number
                    }).first {
                        chosen = bestRoom
                        noSwitchReason = nil
                    } else if underLine.isEmpty {
                        let activeRaw = evaluatedActive.rawHeadroom ?? 0
                        let betterRaw = applyNoReturnBar(candidates)
                            .filter { cand in
                                guard let raw = cand.rawHeadroom, raw > 0 else { return false }
                                return AntigravitySwitchMath.allAboveMarginMet(candidateRawHeadroom: raw, activeRawHeadroom: activeRaw)
                            }
                            .sorted { ($0.rawHeadroom ?? 0) > ($1.rawHeadroom ?? 0) }
                        chosen = betterRaw.first
                        noSwitchReason = chosen == nil ? "all-above-margin-not-met" : nil
                    } else {
                        chosen = nil
                        noSwitchReason = "hysteresis"
                    }
                }
            }

            return (chosen, noSwitchReason)
        }

        var (chosen, noSwitchReason) = choose(candidates)
        let unread = chosen == nil
            ? peers.contains { isUnread($0.account, since: reread) }
            : !isEmergency && (active.usageError != nil || isUnread(active, since: reread))
        if chosen == nil, activeExhausted || activeQuarantined {
            // The active account can't go on: where no fresh reading can be had, the last trusted ones decide.
            chosen = choose(peers.map { evaluate(trusted($0.account, pool: pool, now: tickNow)) }.filter(readable)).0
        } else if unread {
            emitted.append(await publish(.noSwitch(
                timestamp: tickNow,
                reason: "reading-failed",
                detail: "Limits could not be read again before a switch"
            )))
            return (emitted, nil)
        }
        guard let target = chosen else {
            await coordinator.cancelPendingAutomaticSwitch(reason: noSwitchReason ?? "no-candidate")
            let allExhausted = activeExhausted
                && candidates.count == peers.count
                && candidates.allSatisfy { ($0.rawHeadroom ?? 0) <= 0 }
            if allExhausted {
                let earliest = evaluatedAll
                    .compactMap { $0.account.usage.flatMap { AntigravitySwitchMath.earliestResetDate(for: $0, pool: pool) } }
                    .min()
                emitted.append(await publish(.allExhausted(timestamp: tickNow, earliestResetAt: earliest)))
            } else {
                emitted.append(await publish(.noSwitch(
                    timestamp: tickNow,
                    reason: noSwitchReason == "all-exhausted" ? "no-eligible-account" : (noSwitchReason ?? "no-candidate"),
                    detail: "No qualifying target slot for strategy '\(strategy)'"
                )))
            }
            return (emitted, nil)
        }

        guard Set(cli.runningAgyPIDs()) == initialPIDs, await canEvaluateAutomaticSwitch() else {
            return (emitted, nil)
        }
        if !skipRefresh {
            let outdated = [active, target.account].filter { reread[$0.email] == nil && isOutdated($0, now: tickNow) }
            if !outdated.isEmpty {
                var reread = reread
                for account in outdated {
                    reread[account.email] = account.lastGoodFetchedAt ?? .distantPast
                    _ = try? await usageService.refreshSlot(account.number, force: true)
                }
                let confirmed = await evaluateTick(skipRefresh: false, reread: reread)
                return (emitted + confirmed.events, confirmed.outcome)
            }
        }
        // 4 & 5. Route switch and any Herdr session resume through the serialized coordinator.
        let outcome = await coordinator.requestSwitch(
            toSlot: target.account.number,
            source: .automatic(trigger: trigger),
            expectedEmail: target.account.email,
            expectedSourceEmail: active.email
        )
        switch outcome {
        case .switched(let coordinated):
            emitted.append(await recordAutomaticSwitch(
                coordinated: coordinated,
                trigger: trigger,
                timestamp: tickNow,
                leftSlot: active.number,
                leftRawHeadroom: evaluatedActive.rawHeadroom
            ))
        case .supersededByManual:
            emitted.append(await publish(.noSwitch(
                timestamp: tickNow,
                reason: "manual-pending",
                detail: "Manual switch is pending"
            )))
        case .noChange(let reason):
            emitted.append(await publish(.noSwitch(
                timestamp: tickNow,
                reason: reason,
                detail: nil
            )))
        case .failed(let message, _):
            emitted.append(await publish(.error(timestamp: now(), message: message)))
        }

        return (emitted, outcome)
    }

    private func recordAutomaticSwitch(
        coordinated: AntigravityCoordinatedSwitchResult,
        trigger: String,
        timestamp: Date,
        leftSlot: Int?,
        leftRawHeadroom: Double?
    ) async -> AntigravityAutoEvent {
        // Start cooldown only on a confirmed switch and advance watchdog watermark past the switch.
        lastWatchdogEventDate = max(
            lastWatchdogEventDate,
            max(timestamp, now()).addingTimeInterval(0.001)
        )
        resetWatchdogRetryState()
        if trigger == "quota-exhausted", let leftSlot {
            watchdogEvictedAtBySlot[leftSlot] = timestamp
        }
        state.lastSwitchAt = timestamp
        state.lastLeftSlot = leftSlot
        state.lastLeftRawHeadroom = leftRawHeadroom
        state.consecutiveUnhealthyTicks = 0
        state.unhealthySlot = nil
        saveState()

        return await publish(.switched(
            timestamp: timestamp,
            trigger: trigger,
            fromSlot: coordinated.switchResult.fromSlot,
            fromEmail: coordinated.switchResult.fromEmail,
            toSlot: coordinated.switchResult.toSlot,
            toEmail: coordinated.switchResult.toEmail,
            warnings: coordinated.warnings
        ))
    }

    private func resetWatchdogRetryState() {
        lastWatchdogRetryAt = nil
        watchdogUnconfirmedCount = 0
        watchdogRetryAttempts = 0
        watchdogRetryActiveSlot = nil
        watchdogRetryActiveEmail = nil
        lastWatchdogErrorMessage = nil
    }

    private func publish(_ event: AntigravityAutoEvent) async -> AntigravityAutoEvent {
        await emit(event)
        return event
    }

    private func saveState() {
        try? AntigravityAtomicIO.writeJSON(state, to: vault.autoswitchStateURL)
    }

    private func emit(_ event: AntigravityAutoEvent) async {
        for cont in subscribers.values {
            cont.yield(event)
        }
        if let onEventHandler {
            await onEventHandler(event)
        }
    }
}
