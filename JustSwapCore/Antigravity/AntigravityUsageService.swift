import Foundation

// MARK: - Weekly Pace Calculator

public enum WeeklyPaceCalculator {
    /// Fixed 7-day weekly quota cycle (604,800 seconds).
    public static let weeklyPeriodSeconds: TimeInterval = 7 * 86400.0
    /// Suppress pace warnings during the first 24 hours after a weekly reset.
    public static let suppressAfterResetSeconds: TimeInterval = 24 * 3600.0
    /// Minimum (actual - expected) percentage-point lead to flag `aheadOfPace`.
    public static let aheadThresholdPct: Double = 15.0

    public struct PaceResult: Sendable, Equatable {
        public var expectedPct: Double
        public var actualPct: Double
        public var elapsedSeconds: TimeInterval
        public var periodSeconds: TimeInterval
        public var aheadOfPace: Bool
        public var projectedExhaustionAt: Date?
        public var willLastToReset: Bool?

        public init(
            expectedPct: Double,
            actualPct: Double,
            elapsedSeconds: TimeInterval,
            periodSeconds: TimeInterval,
            aheadOfPace: Bool,
            projectedExhaustionAt: Date?,
            willLastToReset: Bool?
        ) {
            self.expectedPct = expectedPct
            self.actualPct = actualPct
            self.elapsedSeconds = elapsedSeconds
            self.periodSeconds = periodSeconds
            self.aheadOfPace = aheadOfPace
            self.projectedExhaustionAt = projectedExhaustionAt
            self.willLastToReset = willLastToReset
        }
    }

    /// Computes weekly burn pace relative to `fetchedAt` using the next reset timestamp.
    public static func compute(
        usedPct: Double,
        resetAt: Date?,
        fetchedAt: Date,
        periodSeconds: TimeInterval = weeklyPeriodSeconds,
        suppressAfterResetSeconds: TimeInterval = suppressAfterResetSeconds,
        aheadThresholdPct: Double = aheadThresholdPct
    ) -> PaceResult? {
        guard let resetAt, periodSeconds > 0 else { return nil }

        let diff = resetAt.timeIntervalSince1970 - fetchedAt.timeIntervalSince1970
        var remaining = diff.truncatingRemainder(dividingBy: periodSeconds)
        if remaining < 0 { remaining += periodSeconds }
        let elapsed = remaining == 0 ? 0.0 : periodSeconds - remaining

        guard elapsed >= suppressAfterResetSeconds else { return nil }

        let expected = min(100.0, (elapsed / periodSeconds) * 100.0)
        let ahead = (usedPct - expected) >= aheadThresholdPct

        let projectedExhaustion: Date?
        let lastsToReset: Bool?
        if usedPct <= 0 {
            projectedExhaustion = nil
            lastsToReset = true
        } else {
            let ratePerSecond = usedPct / elapsed
            if ratePerSecond > 0 {
                let remainingPct = max(0.0, 100.0 - usedPct)
                projectedExhaustion = remainingPct <= 0
                    ? fetchedAt
                    : fetchedAt.addingTimeInterval(remainingPct / ratePerSecond)
                let projectedTotal = usedPct + ratePerSecond * (periodSeconds - elapsed)
                lastsToReset = projectedTotal <= 100.0
            } else {
                projectedExhaustion = nil
                lastsToReset = nil
            }
        }

        return PaceResult(
            expectedPct: (expected * 10.0).rounded() / 10.0,
            actualPct: usedPct,
            elapsedSeconds: elapsed,
            periodSeconds: periodSeconds,
            aheadOfPace: ahead,
            projectedExhaustionAt: projectedExhaustion,
            willLastToReset: lastsToReset
        )
    }

    public static func apply(to bucket: AntigravityQuotaBucket, fetchedAt: Date) -> AntigravityQuotaBucket {
        guard bucket.isWeekly, let pace = compute(usedPct: bucket.usedPct, resetAt: bucket.resetAt, fetchedAt: fetchedAt) else {
            return bucket
        }
        var updated = bucket
        updated.expectedPct = pace.expectedPct
        updated.aheadOfPace = pace.aheadOfPace
        updated.projectedExhaustionAt = pace.projectedExhaustionAt
        updated.willLastToReset = pace.willLastToReset
        return updated
    }
}

// MARK: - Adaptive Poll Policy

public enum AntigravityPollPolicy {
    public static let activeMovingInterval: TimeInterval = 180.0
    public static let activeIdleInterval: TimeInterval = 300.0
    public static let candidateIdleInterval: TimeInterval = 600.0
    public static let urgentInterval: TimeInterval = 60.0
    public static let escalationMarginPct: Double = 15.0
    public static let movementDeltaPct: Double = 1.0
    public static let resetSlackSeconds: TimeInterval = 60.0
    /// The pace of each account at rest; readings stay younger than `AntigravityUsageStore.trustMaxAgeSeconds`.
    public static let restInterval: TimeInterval = 1800.0

    public static let post429MinInterval: TimeInterval = 360.0
    public static let post429WindowSeconds: TimeInterval = 3600.0
    public static let post429BackoffMultiplier: Double = 1.5
    public static let post429MaxInterval: TimeInterval = 1800.0

    public static func isUrgent(
        previous: AntigravityUsage?,
        current: AntigravityUsage,
        threshold: Double,
        weeklyThreshold: Double?,
        pool: AntigravityPoolTarget
    ) -> Bool {
        let currentBuckets = current.buckets(for: pool)
        let prevByID = Dictionary(
            uniqueKeysWithValues: (previous?.buckets(for: pool) ?? []).map { ($0.id, $0.usedPct) }
        )
        for bucket in currentBuckets {
            let line = AntigravitySwitchMath.windowLine(
                for: bucket,
                threshold: threshold,
                weeklyThreshold: weeklyThreshold
            )
            let distanceToLine = line - bucket.usedPct
            guard distanceToLine > 0 && distanceToLine <= escalationMarginPct else { continue }
            if let prevPct = prevByID[bucket.id] {
                if (bucket.usedPct - prevPct) >= movementDeltaPct {
                    return true
                }
            } else if bucket.usedPct > 0 {
                return true
            }
        }
        return false
    }

    public static func didMove(
        previous: AntigravityUsage?,
        current: AntigravityUsage,
        pool: AntigravityPoolTarget
    ) -> Bool {
        guard let previous else { return true }
        let prevByID = Dictionary(
            uniqueKeysWithValues: previous.buckets(for: pool).map { ($0.id, $0.usedPct) }
        )
        for bucket in current.buckets(for: pool) {
            guard let prevPct = prevByID[bucket.id] else { return true }
            if abs(bucket.usedPct - prevPct) >= movementDeltaPct {
                return true
            }
        }
        return false
    }

    public static func nextPollInterval(
        isActive: Bool,
        previous: AntigravityUsage?,
        current: AntigravityUsage,
        threshold: Double,
        weeklyThreshold: Double?,
        pool: AntigravityPoolTarget,
        previousInterval: TimeInterval?,
        last429At: Date?,
        now: Date
    ) -> TimeInterval {
        var interval: TimeInterval
        if isActive && isUrgent(previous: previous, current: current, threshold: threshold, weeklyThreshold: weeklyThreshold, pool: pool) {
            interval = urgentInterval
        } else if didMove(previous: previous, current: current, pool: pool) {
            interval = isActive ? activeMovingInterval : activeIdleInterval
        } else {
            let ceiling = isActive ? activeIdleInterval : candidateIdleInterval
            let base = previousInterval ?? (isActive ? activeMovingInterval : activeIdleInterval)
            interval = min(ceiling, max(activeMovingInterval, base * 1.25))
        }

        // AIMD post-429 floor & multiplicative growth while within the 1h rate-limit horizon.
        if let last429At, now.timeIntervalSince(last429At) < post429WindowSeconds {
            let grown = (previousInterval ?? post429MinInterval) * post429BackoffMultiplier
            interval = max(interval, min(post429MaxInterval, max(post429MinInterval, grown)))
        }
        return interval
    }

    /// Computes next poll timestamp, clamping to `earliestUpcomingReset + 60s` so
    /// stale readings never outlive a quota rollover.
    public static func nextPollDate(
        interval: TimeInterval,
        usage: AntigravityUsage,
        pool: AntigravityPoolTarget,
        now: Date
    ) -> Date {
        var planned = now.addingTimeInterval(interval)
        let upcomingResets = usage.buckets(for: pool)
            .compactMap(\.resetAt)
            .filter { $0 > now }
        if let earliest = upcomingResets.min() {
            let resetBound = earliest.addingTimeInterval(resetSlackSeconds)
            if resetBound < planned {
                planned = resetBound
            }
        }
        return planned
    }
}

// MARK: - Persistent Usage Store

public actor AntigravityUsageStore {
    public static let fetchLeaseSeconds: TimeInterval = 90.0
    public static let staleOKSeconds: TimeInterval = 300.0
    public static let trustMaxAgeSeconds: TimeInterval = 3600.0
    public static let deadTokenStrikeLimit: Int = 2

    public struct Entry: Codable, Sendable, Equatable {
        public var lastGood: AntigravityUsage?
        public var lastGoodFetchedAt: Date?
        public var lastAttemptAt: Date?
        public var nextPollAt: Date?
        public var pollIntervalSeconds: Double?
        public var lastError: String?
        public var retryAt: Date?
        public var last429At: Date?
        public var consecutive429s: Int
        public var leaseOwner: String?
        public var leaseExpiresAt: Date?
        public var deadTokenStrikes: Int
        public var deadTokenFingerprint: String?
        public var quarantine: Quarantine?
        public var quarantineFingerprint: String?

        public init(
            lastGood: AntigravityUsage? = nil,
            lastGoodFetchedAt: Date? = nil,
            lastAttemptAt: Date? = nil,
            nextPollAt: Date? = nil,
            pollIntervalSeconds: Double? = nil,
            lastError: String? = nil,
            retryAt: Date? = nil,
            last429At: Date? = nil,
            consecutive429s: Int = 0,
            leaseOwner: String? = nil,
            leaseExpiresAt: Date? = nil,
            deadTokenStrikes: Int = 0,
            deadTokenFingerprint: String? = nil,
            quarantine: Quarantine? = nil,
            quarantineFingerprint: String? = nil
        ) {
            self.lastGood = lastGood
            self.lastGoodFetchedAt = lastGoodFetchedAt
            self.lastAttemptAt = lastAttemptAt
            self.nextPollAt = nextPollAt
            self.pollIntervalSeconds = pollIntervalSeconds
            self.lastError = lastError
            self.retryAt = retryAt
            self.last429At = last429At
            self.consecutive429s = consecutive429s
            self.leaseOwner = leaseOwner
            self.leaseExpiresAt = leaseExpiresAt
            self.deadTokenStrikes = deadTokenStrikes
            self.deadTokenFingerprint = deadTokenFingerprint
            self.quarantine = quarantine
            self.quarantineFingerprint = quarantineFingerprint
        }

        public func isLeaseActive(now: Date) -> Bool {
            guard let exp = leaseExpiresAt else { return false }
            return exp > now
        }

        /// Returns decision-grade usage respecting stale-on-error trust ceilings.
        public func decisionUsage(now: Date) -> AntigravityUsage? {
            guard let good = lastGood, let fetchedAt = lastGoodFetchedAt else { return nil }
            let age = now.timeIntervalSince(fetchedAt)
            guard age <= AntigravityUsageStore.trustMaxAgeSeconds else { return nil }
            if let lastError {
                if AntigravityHealth.extractVerificationURL(from: lastError) != nil {
                    return nil
                }
                // Under a transient fetch error, only trust cached usage up to `staleOKSeconds`.
                return age <= AntigravityUsageStore.staleOKSeconds ? good : nil
            }
            return good
        }

        public func isDue(now: Date) -> Bool {
            if let retryAt, now < retryAt { return false }
            if let nextPollAt { return now >= nextPollAt }
            return true
        }

        /// Whether a routine look reads the limits: the plan says so, or no usable reading is
        /// kept and no pause after an error runs.
        public func needsReading(now: Date) -> Bool {
            isDue(now: now) || decisionUsage(now: now) == nil && now >= retryAt ?? .distantPast
        }

        /// Whether a due reading can wait while nothing spends the limits and no window shows them:
        /// they have stopped moving, no window has reset since, and a reading that old still counts. An active
        /// account that can't be read keeps its retries: every look until one succeeds counts against it.
        public func canRest(isActive: Bool, now: Date) -> Bool {
            guard let lastAttemptAt, now.timeIntervalSince(lastAttemptAt) < AntigravityUsageStore.trustMaxAgeSeconds else {
                return false
            }
            if lastError == nil {
                let settled = isActive ? AntigravityPollPolicy.activeIdleInterval : AntigravityPollPolicy.candidateIdleInterval
                guard let pollIntervalSeconds, pollIntervalSeconds >= settled else { return false }
            } else if isActive {
                return false
            }
            let reset = lastGood?.buckets(for: .all).compactMap(\.resetAt).contains {
                $0 > lastAttemptAt && now >= $0.addingTimeInterval(AntigravityPollPolicy.resetSlackSeconds)
            }
            return reset != true
        }
    }

    private struct CacheFile: Codable, Sendable {
        var schemaVersion: Int = 1
        var entries: [String: Entry] = [:]
    }

    public nonisolated let url: URL
    private var entries: [String: Entry] = [:]
    private var loaded = false

    public init(url: URL) {
        self.url = url
    }

    private func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        if let file = try? AntigravityAtomicIO.readJSON(CacheFile.self, from: url) {
            entries = file.entries
        }
    }

    private func persist() {
        let file = CacheFile(schemaVersion: 1, entries: entries)
        try? AntigravityAtomicIO.writeJSON(file, to: url)
    }

    public func entry(for email: String) -> Entry {
        ensureLoaded()
        return entries[email.lowercased()] ?? Entry()
    }

    public func allEntries() -> [String: Entry] {
        ensureLoaded()
        return entries
    }

    public func claimLease(email: String, owner: String, now: Date) -> Bool {
        ensureLoaded()
        let key = email.lowercased()
        var e = entries[key] ?? Entry()
        if let exp = e.leaseExpiresAt, exp > now, e.leaseOwner != owner {
            return false
        }
        e.leaseOwner = owner
        e.leaseExpiresAt = now.addingTimeInterval(Self.fetchLeaseSeconds)
        entries[key] = e
        persist()
        return true
    }

    public func releaseLease(email: String, owner: String) {
        ensureLoaded()
        let key = email.lowercased()
        guard var e = entries[key] else { return }
        if e.leaseOwner == owner {
            e.leaseOwner = nil
            e.leaseExpiresAt = nil
            entries[key] = e
            persist()
        }
    }

    public func recordSuccess(
        email: String,
        usage: AntigravityUsage,
        nextPollAt: Date,
        pollIntervalSeconds: Double,
        fingerprint: String?,
        now: Date
    ) {
        ensureLoaded()
        let key = email.lowercased()
        var e = entries[key] ?? Entry()
        e.lastGood = usage
        e.lastGoodFetchedAt = usage.fetchedAt
        e.lastAttemptAt = now
        e.nextPollAt = nextPollAt
        e.pollIntervalSeconds = pollIntervalSeconds
        e.lastError = nil
        e.retryAt = nil
        e.consecutive429s = 0
        e.deadTokenStrikes = 0
        e.deadTokenFingerprint = fingerprint
        e.quarantine = nil
        e.quarantineFingerprint = nil
        e.leaseOwner = nil
        e.leaseExpiresAt = nil
        entries[key] = e
        persist()
    }

    /// Records a fetch error, applying AIMD 429 backoff or fingerprint-bound dead-token strikes.
    /// Returns `(quarantinedNow, reason)` if this failure newly quarantined the account.
    @discardableResult
    public func recordFailure(
        email: String,
        error: String,
        isRateLimited: Bool,
        isAuthFailure: Bool,
        fingerprint: String?,
        now: Date
    ) -> (newlyQuarantined: Bool, reason: String?) {
        ensureLoaded()
        let key = email.lowercased()
        var e = entries[key] ?? Entry()
        let previousError = e.lastError
        e.lastAttemptAt = now
        let hadVerificationURL = previousError.flatMap(AntigravityHealth.extractVerificationURL(from:)) != nil
        let newHasVerificationURL = AntigravityHealth.extractVerificationURL(from: error) != nil
        if hadVerificationURL && !newHasVerificationURL && !isAuthFailure {
            e.lastError = previousError
        } else {
            e.lastError = error
        }
        e.leaseOwner = nil
        e.leaseExpiresAt = nil

        var newlyQuarantined = false
        var quarantineReason: String?

        if isRateLimited {
            e.last429At = now
            e.consecutive429s += 1
            let backoff = min(
                AntigravityPollPolicy.post429MaxInterval,
                AntigravityPollPolicy.post429MinInterval * pow(AntigravityPollPolicy.post429BackoffMultiplier, Double(max(0, e.consecutive429s - 1)))
            )
            e.retryAt = now.addingTimeInterval(backoff)
            e.nextPollAt = e.retryAt
        } else if isAuthFailure {
            if let fp = fingerprint, e.deadTokenFingerprint != fp {
                e.deadTokenStrikes = 0
                e.deadTokenFingerprint = fp
            }
            e.deadTokenStrikes += 1
            if e.deadTokenStrikes >= Self.deadTokenStrikeLimit && e.quarantine == nil {
                let reason = error
                e.quarantine = Quarantine(reason: reason, at: AntigravityISO8601.format(now))
                e.quarantineFingerprint = fingerprint
                newlyQuarantined = true
                quarantineReason = reason
            }
            e.retryAt = now.addingTimeInterval(300)
            e.nextPollAt = e.retryAt
        } else {
            e.retryAt = now.addingTimeInterval(120)
            e.nextPollAt = e.retryAt
        }

        entries[key] = e
        persist()
        return (newlyQuarantined, quarantineReason)
    }

    /// Clears dead-token quarantine automatically when the stored refresh token changed
    /// (e.g., after re-login). Returns true if an account was unquarantined.
    @discardableResult
    public func reconcileFingerprint(email: String, currentFingerprint: String?) -> Bool {
        ensureLoaded()
        let key = email.lowercased()
        guard var e = entries[key],
              let currentFingerprint,
              e.quarantine != nil,
              let qfp = e.quarantineFingerprint,
              qfp != currentFingerprint else {
            return false
        }
        e.quarantine = nil
        e.quarantineFingerprint = nil
        e.deadTokenStrikes = 0
        e.deadTokenFingerprint = currentFingerprint
        e.lastError = nil
        e.retryAt = nil
        entries[key] = e
        persist()
        return true
    }

    public func setQuarantine(email: String, reason: String?, fingerprint: String?, now: Date) {
        ensureLoaded()
        let key = email.lowercased()
        var e = entries[key] ?? Entry()
        if let reason {
            e.quarantine = Quarantine(reason: reason, at: AntigravityISO8601.format(now))
            e.quarantineFingerprint = fingerprint
        } else {
            e.quarantine = nil
            e.quarantineFingerprint = nil
            e.deadTokenStrikes = 0
        }
        entries[key] = e
        persist()
    }

    public func clearAll() {
        entries = [:]
        loaded = true
        try? FileManager.default.removeItem(at: url)
    }
}

// MARK: - Usage Service Actor

public actor AntigravityUsageService {
    public nonisolated let vault: AntigravityVault
    public nonisolated let cli: any AntigravityCLIProtocol
    public nonisolated let store: AntigravityUsageStore
    private let now: @Sendable () -> Date

    public init(
        vault: AntigravityVault,
        cli: any AntigravityCLIProtocol = AntigravityCLI(),
        store: AntigravityUsageStore? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.vault = vault
        self.cli = cli
        self.store = store ?? AntigravityUsageStore(
            url: vault.cacheDirectoryURL.appendingPathComponent("usage.json")
        )
        self.now = now
    }

    /// Zero-network roster assembly combining `accounts.json`, `cache/usage.json`,
    /// and Keychain presence/drift check.
    public func listAccounts() async throws -> AntigravityRoster {
        let currentNow = now()
        let state = try await vault.loadState()
        let unclaimed = (try? await vault.unclaimedEntries()) ?? []
        let drift = try? await vault.checkAndGuardKeychainDrift(reassert: false)

        var accounts: [AntigravityAccount] = []
        for stored in state.accounts {
            if let fp = stored.lastFingerprint {
                _ = await store.reconcileFingerprint(email: stored.email, currentFingerprint: fp)
            }
            let entry = await store.entry(for: stored.email)
            let hasBackup = await vault.hasBackup(slot: stored.number, email: stored.email)
            let isActive = stored.number == state.activeAccountNumber
            let foreignEmail: String? = (isActive && drift?.drifted == true) ? (drift?.actualEmail ?? "unknown") : nil

            let decision = entry.decisionUsage(now: currentNow)?.withWeeklyPace()
            let lastGood = entry.lastGood?.withWeeklyPace()

            accounts.append(AntigravityAccount(
                number: stored.number,
                email: stored.email,
                tier: stored.tier,
                alias: stored.alias,
                disabled: stored.disabled,
                threshold: stored.threshold,
                priority: stored.priority,
                addedAt: stored.addedAt,
                active: isActive,
                usage: decision,
                lastGoodUsage: lastGood,
                usageFetchedAt: decision?.fetchedAt,
                lastGoodFetchedAt: entry.lastGoodFetchedAt,
                usageLastAttemptAt: entry.lastAttemptAt,
                usageNextPollAt: entry.nextPollAt,
                usageError: entry.lastError,
                usageRetryAt: entry.retryAt,
                usageFetchInFlight: entry.isLeaseActive(now: currentNow),
                quarantine: entry.quarantine,
                loginExpiresAt: stored.loginExpiresAt,
                hasStoredCredential: hasBackup,
                foreignEmail: foreignEmail
            ))
        }

        return AntigravityRoster(
            schemaVersion: 1,
            activeAccountNumber: state.activeAccountNumber,
            accounts: accounts,
            unclaimedCount: unclaimed.count,
            driftedLiveEmail: drift?.drifted == true ? drift?.actualEmail : nil
        )
    }

    /// Probes one slot's usage via `agy usage --json`.
    /// For inactive slots or when the live Keychain drifted from the active slot, runs an
    /// isolated file-backed probe against the slot's Keychain backup without touching the live
    /// `gemini` Keychain item (safe while interactive `agy` sessions are running).
    @discardableResult
    public func refreshSlot(_ slot: Int, force: Bool = false) async throws -> AntigravityAccount {
        let currentNow = now()
        let state = try await vault.loadState()
        let settings = (try? await vault.loadSettings()) ?? .defaults
        guard let target = state.accounts.first(where: { $0.number == slot }) else {
            throw AntigravityError.accountNotFound(slot)
        }
        let isActive = state.activeAccountNumber == slot
        let priorEntry = await store.entry(for: target.email)

        if !force && !priorEntry.needsReading(now: currentNow) {
            let roster = try await listAccounts()
            if let existing = roster.accounts.first(where: { $0.number == slot }) {
                return existing
            }
        }

        let leaseOwner = "probe-\(UUID().uuidString.prefix(8))"
        if !force {
            let claimed = await store.claimLease(email: target.email, owner: leaseOwner, now: currentNow)
            if !claimed {
                let roster = try await listAccounts()
                if let existing = roster.accounts.first(where: { $0.number == slot }) {
                    return existing
                }
            }
        }

        var fingerprint = target.lastFingerprint

        do {
            let useIsolatedProbe: Bool
            if isActive {
                let drift = try await vault.checkAndGuardKeychainDrift(reassert: false, fresh: true)
                useIsolatedProbe = drift.drifted
            } else {
                useIsolatedProbe = true
            }

            let rawUsage: AntigravityUsage
            if useIsolatedProbe {
                let backup = try await vault.readSlotBackupRaw(slot: slot)
                fingerprint = backup.fingerprint ?? fingerprint
                let credentialJSON = try AntigravityVault.decodeBackupJSON(from: backup.raw)
                let (usage, updatedJSON) = try await cli.fetchUsageIsolated(credentialJSON: credentialJSON)
                rawUsage = usage
                if let updatedJSON {
                    if let updatedText = String(data: updatedJSON, encoding: .utf8),
                       let updatedPayload = try? AntigravityCredentialPayload.decode(raw: updatedText),
                       updatedPayload.canonicalEmail == target.email.lowercased() {
                        fingerprint = updatedPayload.refreshTokenFingerprint
                    }
                    do {
                        try await vault.updateSlotBackupIfFresher(
                            slot: slot,
                            email: target.email,
                            updatedPayloadJSON: updatedJSON,
                            originalRaw: backup.raw
                        )
                    } catch {
                        await vault.appendLog(
                            level: "WARNING",
                            message: "Skipped persisting refreshed backup for slot \(slot) (\(target.email)): \(error.localizedDescription)"
                        )
                    }
                }
            } else {
                fingerprint = (try? await vault.backupPayload(for: slot))?.refreshTokenFingerprint ?? fingerprint
                rawUsage = try await cli.usageJSON()
            }

            let finishedNow = now()
            let enriched = AntigravityUsage(
                gemini: rawUsage.gemini,
                thirdParty: rawUsage.thirdParty,
                fetchedAt: finishedNow,
                source: rawUsage.source,
                error: nil
            ).withWeeklyPace(evaluatedAt: finishedNow)

            let slotThreshold = target.threshold ?? settings.threshold
            let interval = AntigravityPollPolicy.nextPollInterval(
                isActive: isActive,
                previous: priorEntry.lastGood,
                current: enriched,
                threshold: slotThreshold,
                weeklyThreshold: settings.weeklyThreshold,
                pool: settings.pool,
                previousInterval: priorEntry.pollIntervalSeconds,
                last429At: priorEntry.last429At,
                now: finishedNow
            )
            let nextPoll = AntigravityPollPolicy.nextPollDate(
                interval: interval,
                usage: enriched,
                pool: settings.pool,
                now: finishedNow
            )

            await store.recordSuccess(
                email: target.email,
                usage: enriched,
                nextPollAt: nextPoll,
                pollIntervalSeconds: interval,
                fingerprint: fingerprint,
                now: finishedNow
            )
            await logUsageLine(email: target.email, usage: enriched)
        } catch is CancellationError {
            await store.releaseLease(email: target.email, owner: leaseOwner)
            throw CancellationError()
        } catch {
            await store.releaseLease(email: target.email, owner: leaseOwner)
            let finishedNow = now()
            let msg = error.localizedDescription
            let lower = msg.lowercased()
            let hasVerificationURL = AntigravityHealth.extractVerificationURL(from: msg) != nil
            let is429 = !hasVerificationURL && (Self.matchesHTTPStatus(429, in: lower) || lower.contains("rate limit") || lower.contains("too many requests") || lower.contains("resource_exhausted"))
            let isAuth = !hasVerificationURL && (lower.contains("invalid_grant") || lower.contains("not signed in") || lower.contains("unauthenticated") || Self.matchesHTTPStatus(401, in: lower) || lower.contains("relogin"))
            let (newlyQuarantined, reason) = await store.recordFailure(
                email: target.email,
                error: is429 ? "http-429" : msg,
                isRateLimited: is429,
                isAuthFailure: isAuth,
                fingerprint: fingerprint,
                now: finishedNow
            )
            if newlyQuarantined, let reason {
                await vault.appendLog(level: "WARNING", message: "Quarantined slot \(slot) (\(target.email)): \(reason)")
            }
            throw error
        }

        let roster = try await listAccounts()
        guard let updated = roster.accounts.first(where: { $0.number == slot }) else {
            throw AntigravityError.accountNotFound(slot)
        }
        return updated
    }

    /// Reads the limits that need it, the active account's first. `atRest`: nothing spends them and
    /// no window shows them; accounts that can rest are then read one per look, the longest unread
    /// first, evenly over the half hour. Returns whether it read any.
    func refreshDue(_ accounts: [AntigravityAccount], atRest: Bool) async -> Bool {
        let watched = accounts.filter(\.active) + accounts.filter { !$0.active && $0.isEnabled && $0.quarantine == nil }
        var read = false
        var lastTry = Date.distantPast
        var resting: [(slot: Int, lastTry: Date)] = []
        for account in watched {
            let entry = await store.entry(for: account.email)
            if let attempt = entry.lastAttemptAt { lastTry = max(lastTry, attempt) }
            guard entry.needsReading(now: now()) else { continue }
            if atRest, entry.canRest(isActive: account.active, now: now()), let attempt = entry.lastAttemptAt {
                resting.append((account.number, attempt))
            } else {
                _ = try? await refreshSlot(account.number)
                read = true
            }
        }
        let interval = AntigravityPollPolicy.restInterval
        guard !read, let next = resting.min(by: { $0.lastTry < $1.lastTry }),
              now().timeIntervalSince(next.lastTry) >= interval
                || now().timeIntervalSince(lastTry) >= interval / Double(watched.count) else { return read }
        _ = try? await refreshSlot(next.slot)
        return true
    }

    /// Refreshes all eligible slots and returns the updated roster (never aborts on single-slot errors).
    @discardableResult
    public func refreshAll(ignoreDisabled: Bool = false, force: Bool = false) async throws -> AntigravityRoster {
        let initial = try await listAccounts()
        // Probe active account first, then inactive candidates in slot order.
        let ordered = initial.accounts.sorted { lhs, rhs in
            if lhs.active != rhs.active { return lhs.active }
            return lhs.number < rhs.number
        }
        for account in ordered where account.isProbed(ignoringDisabled: ignoreDisabled) {
            if Task.isCancelled { break }
            if account.quarantine != nil && !force { continue }
            _ = try? await refreshSlot(account.number, force: force)
        }
        return try await listAccounts()
    }

    // MARK: - Logs, Sparklines & History

    /// Returns 24h Gemini 5h & weekly usage samples parsed from `antigravity-swap.log`.
    public nonisolated func sparklineSamples(
        for email: String,
        windowSeconds: TimeInterval = 24 * 3600
    ) -> [SwapLog.UsageSample] {
        let tail = SwapLog.tail(vault.logURL, maxBytes: 512 * 1024)
        let byEmail = SwapLog.usageSamples(tail)
        let samples = byEmail[email] ?? byEmail[email.lowercased()] ?? []
        let cutoff = now().addingTimeInterval(-windowSeconds)
        return samples.filter { $0.date >= cutoff }
    }

    public nonisolated func readLogLines(maxBytes: Int = 256 * 1024) -> [SwapLog.Line] {
        vault.readLogLines(maxBytes: maxBytes)
    }

    public nonisolated func readSwitchHistory(limit: Int = 100) -> [AntigravitySwitchRecord] {
        vault.readSwitchHistory(limit: limit)
    }

    static func matchesHTTPStatus(_ code: Int, in lowercasedText: String) -> Bool {
        let s = String(code)
        let pattern = #"(?:(?<![a-z0-9_])(?:http(?:/\d(?:\.\d)?)?|status(?:[-_]?code)?|code|error|returned|got|failed)["']?\s*[:=\-\s]\s*"?"# + s + #"(?![0-9a-z_])|(?<![a-z0-9_])(?:unauthorized|unauthenticated|too\s+many\s+requests|rate[\s_-]*limit(?:ed)?|resource_exhausted|http(?:/\d(?:\.\d)?)?|status|code|error)\s*\("# + s + #"\)|^\s*"# + s + #"(?:\s+(?:unauthorized|unauthenticated|too\s+many\s+requests|resource_exhausted|rate[\s_-]*limit|error)|[:\-]|$))"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        let range = NSRange(lowercasedText.startIndex..<lowercasedText.endIndex, in: lowercasedText)
        return regex.firstMatch(in: lowercasedText, options: [], range: range) != nil
    }

    private func logUsageLine(email: String, usage: AntigravityUsage) async {
        var parts: [String] = []
        if let g5 = usage.gemini.fiveHour {
            parts.append("5h \(Int(g5.usedPct.rounded()))%")
        }
        if let gw = usage.gemini.weekly {
            parts.append("7d \(Int(gw.usedPct.rounded()))%")
        }
        if let t5 = usage.thirdParty.fiveHour {
            parts.append("3p-5h \(Int(t5.usedPct.rounded()))%")
        }
        if let tw = usage.thirdParty.weekly {
            parts.append("3p-7d \(Int(tw.usedPct.rounded()))%")
        }
        guard !parts.isEmpty else { return }
        await vault.appendLog(level: "INFO", message: "usage \(email): \(parts.joined(separator: " · "))")
    }
}
