import CryptoKit
import Foundation

/// What only the app itself can do for a request on the control socket.
public struct AntigravityControlHost: Sendable {
    public var automaticSwitching: @Sendable () async -> Bool
    public var setAutomaticSwitching: @Sendable (Bool) async -> Void
    /// Opens just swap's window on the Antigravity accounts.
    public var show: @Sendable () async -> Void
    /// Reads the accounts and sessions again.
    public var reload: @Sendable () async -> Void

    public init(automaticSwitching: @escaping @Sendable () async -> Bool,
                setAutomaticSwitching: @escaping @Sendable (Bool) async -> Void,
                show: @escaping @Sendable () async -> Void,
                reload: @escaping @Sendable () async -> Void) {
        self.automaticSwitching = automaticSwitching
        self.setAutomaticSwitching = setAutomaticSwitching
        self.show = show
        self.reload = reload
    }
}

/// Answers the control socket's client. just swap's own messages name e-mails, so an answer carries none
/// of them: an account goes by a salted hash and a reason by its code.
public actor AntigravityControl {
    private let app: String
    private let usageService: AntigravityUsageService
    private let engine: AntigravityAutoSwitchEngine
    private let coordinator: AntigravitySwitchCoordinator
    private let host: AntigravityControlHost
    private let now: @Sendable () -> Date
    private var vault: AntigravityVault { usageService.vault }
    private var changesURL: URL { vault.directory.appendingPathComponent("control-changes.json") }

    private var changes: [Change] = []
    private var salt: Data?
    private var agy: String?
    private var refreshing: Task<Void, Never>?
    private var loading: Task<Void, Never>?

    public init(app: String, usageService: AntigravityUsageService, engine: AntigravityAutoSwitchEngine,
                coordinator: AntigravitySwitchCoordinator, host: AntigravityControlHost,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.app = app
        self.usageService = usageService
        self.engine = engine
        self.coordinator = coordinator
        self.host = host
        self.now = now
    }

    /// Loads the kept changes once; one the last run left unfinished is settled by what it changed.
    /// Only for the holder of the socket: until then another copy of just swap may be making them.
    public func load() async {
        let task = loading ?? Task { await settleKeptChanges() }
        loading = task
        await task.value
    }

    private func settleKeptChanges() async {
        do {
            changes = try AntigravityAtomicIO.readJSON([Change].self, from: changesURL) ?? []
        } catch {
            let aside = changesURL.appendingPathExtension("unreadable")
            try? FileManager.default.removeItem(at: aside)
            try? FileManager.default.moveItem(at: changesURL, to: aside)
            await vault.appendLog(level: "WARNING", message: "Set aside an unreadable \(changesURL.lastPathComponent)")
        }
        guard changes.contains(where: { !$0.finished }) else { return }
        let roster = try? await usageService.listAccounts()
        for change in changes where !change.finished {
            let account = roster?.accounts.first { (try? identifier($0.email)) == change.account }
            let made = switch change.op {
            case .switchAccount: account != nil && account?.email == roster.flatMap(Self.liveEmail)
            case .rotation: account?.isEnabled == change.on
            case .auto: await host.automaticSwitching() == change.on
            }
            finish(change.id, made ? nil : .failed)
        }
    }

    public func answer(_ line: Data) async -> Data {
        await load()
        let body: any Encodable
        do { body = try await handle(line) } catch { body = Answer(refusal: .failed) }
        return (try? AntigravityISO8601.makeEncoder(pretty: false).encode(body)) ?? Data()
    }

    private func handle(_ line: Data) async throws -> any Encodable {
        guard let request = try? JSONDecoder().decode(Request.self, from: line), request.v == 1 else {
            return Answer(refusal: .invalid)
        }
        switch request.op {
        case "state":
            if request.refresh == true { await refresh() }
            return try await state()
        case "show":
            await host.show()
            return Answer(outcome: nil)
        default:
            guard let op = Operation(rawValue: request.op) else { return Answer(refusal: .unknownOp) }
            guard let change = Change(request, op: op, at: now()) else { return Answer(refusal: .invalid) }
            return await make(change)
        }
    }

    // MARK: - Changes

    private func make(_ change: Change) async -> Answer {
        if let known = changes.first(where: { $0.id == change.id }) { return known.answer }
        // On disk before it starts, so its id can't run again after a crash.
        let previous = changes
        changes = Array((changes + [change]).suffix(50))
        guard save() else {
            changes = previous
            return Answer(refusal: .failed)
        }
        do {
            let refusal = try await start(change)
            if change.op == .switchAccount && refusal == nil { return change.answer }
            finish(change.id, refusal)
            return refusal.map { Answer(refusal: $0) } ?? Answer(outcome: "done")
        } catch {
            finish(change.id, .failed)
            return Answer(refusal: .failed)
        }
    }

    /// Makes the change; a switch goes on by itself and ends in `finish`.
    private func start(_ change: Change) async throws -> AntigravityRefusal? {
        if change.op == .auto {
            await host.setAutomaticSwitching(change.on == true)
            return nil
        }
        guard let account = try await usageService.listAccounts().accounts.first(where: {
            try identifier($0.email) == change.account
        }) else { return .noSuchAccount }
        if change.op == .rotation {
            try await vault.setDisabled(slot: account.number, disabled: change.on != true)
            await host.reload()
            return nil
        }
        switch health(of: account, pool: .gemini).0 {
        case .signedOut: return .noSignIn
        case .verify: return .needsVerification
        case .ok, .limit, .unreadable: break
        }
        if let refusal = await coordinator.refusal(toSwitchTo: account.email) { return refusal }
        if await coordinator.currentState().sessions.contains(where: \.managedByHerdr),
           await !coordinator.herdrRestarter.supportsExactResume() { return .tooOldAgy }
        Task {
            let outcome = await engine.switchManually(toSlot: account.number, expectedEmail: account.email,
                                                      requestID: UUID(uuidString: change.id))
            finish(change.id, outcome.refusal)
            if outcome.refusal == nil { _ = try? await usageService.refreshSlot(account.number) }
            await host.reload()
        }
        return nil
    }

    private func finish(_ id: String, _ refusal: AntigravityRefusal?) {
        guard let index = changes.firstIndex(where: { $0.id == id }) else { return }
        changes[index].finished = true
        changes[index].refusal = refusal
        save()
    }

    @discardableResult
    private func save() -> Bool {
        (try? AntigravityAtomicIO.writeJSON(changes, to: changesURL)) != nil
    }

    // MARK: - State

    /// Reads every account's limits, except one in its pause after a 429. Requests share one reading.
    private func refresh() async {
        if let refreshing { return await refreshing.value }
        let task = Task {
            let accounts = (try? await usageService.listAccounts())?.accounts ?? []
            for account in accounts.sorted(by: { $0.active && !$1.active }) {
                let entry = await usageService.store.entry(for: account.email)
                if entry.consecutive429s > 0, let retryAt = entry.retryAt, retryAt > now() { continue }
                _ = try? await usageService.refreshSlot(account.number, force: true)
            }
            agy = await usageService.cli.version()
            await coordinator.refreshSessionState()
        }
        refreshing = task
        await task.value
        refreshing = nil
        await host.reload()
    }

    private func state() async throws -> State {
        let roster = try await usageService.listAccounts()
        let settings = (try? await vault.loadSettings()) ?? .defaults
        if agy == nil { agy = await usageService.cli.version() }
        let live = Self.liveEmail(roster)
        let progress = await coordinator.progress
        let recovering = await coordinator.recoveringConversations
        return State(
            app: app, agy: agy,
            auto: .init(on: await host.automaticSwitching(), line: Int(settings.threshold.rounded()),
                        weeklyLine: settings.weeklyThreshold.map { Int($0.rounded()) },
                        pool: settings.pool == .claudeGpt ? "claude" : settings.pool.rawValue),
            accounts: try roster.accounts.sorted { $0.number < $1.number }.map { account in
                let (health, until) = health(of: account, pool: settings.pool)
                let alias = account.alias?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return .init(id: try identifier(account.email), slot: account.number,
                             name: alias.isEmpty || alias.contains("@") ? "Account \(account.number)" : alias,
                             active: account.email == live, inRotation: account.isEnabled,
                             health: health, until: until, readAt: account.measuredAt,
                             gemini: .init(account.displayUsage?.gemini), claude: .init(account.displayUsage?.thirdParty))
            },
            change: try lastSwitch(progress),
            sessions: try await sessions(live: live, recovering: recovering, switching: progress?.finished == false),
            recovering: recovering.filter(Self.isUUID),
            timers: await coordinator.timedConversations.filter(Self.isUUID),
            typed: await coordinator.typed.filter { Self.isUUID($0.conversation) }
        )
    }

    /// The switch that runs, or else the last one.
    private func lastSwitch(_ progress: AntigravitySwitchProgress?) throws -> Switch? {
        let asked = changes.last { $0.op == .switchAccount }
        if let progress, !progress.fromSocket,
           asked.map({ $0.finished && (!progress.finished || progress.startedAt > $0.at) }) ?? true {
            return .init(id: progress.id.uuidString.lowercased(), by: "justswap", to: try identifier(progress.toEmail),
                         finished: progress.finished, refusal: progress.refusal, moving: progress.moving)
        }
        guard let asked, let to = asked.account else { return nil }
        let moving = progress?.id.uuidString.lowercased() == asked.id ? progress?.moving : nil
        return .init(id: asked.id, by: "client", to: to, finished: asked.finished, refusal: asked.refusal, moving: moving ?? 0)
    }

    private func sessions(live: String?, recovering: [String], switching: Bool) async throws -> [Session] {
        let history = vault.readSwitchHistory()
        var sessions: [Session] = []
        for seen in await coordinator.currentState().sessions {
            var conversation = seen.conversationID
            var email = seen.verifiedEmail
            if conversation == nil || email == nil, let pid = seen.pid {
                let process = await coordinator.herdrRestarter.session(pid: pid)
                conversation = conversation ?? process.conversationID
                if email == nil, let startedAt = process.startedAt {
                    // agy takes its account when it starts: the one the next switch then left.
                    email = history.last { $0.date > startedAt }?.fromEmail
                }
            }
            guard let conversation, Self.isUUID(conversation), let email = email ?? live else { continue }
            let onLive = email.lowercased() == live?.lowercased()
            let state: SessionState = if seen.state == .switching
                || (recovering.contains(conversation) && (switching || seen.state == .actionRequired)) {
                .moving
            } else if !seen.managedByHerdr {
                onLive ? .moved : .outsideHerdr
            } else if seen.verifiedEmail == nil {
                .unverified
            } else {
                onLive ? .moved : .waitingForYou
            }
            sessions.append(.init(conversation: conversation, account: try identifier(email), state: state))
        }
        return sessions
    }

    private func health(of account: AntigravityAccount, pool: AntigravityPoolTarget) -> (Health, Date?) {
        // Another account in the Keychain says nothing of this one.
        var account = account
        account.foreignEmail = nil
        switch account.health(for: pool, now: now()) {
        case .limited(let until): return (.limit, until)
        case .quarantined, .reloginRequired, .noCredentials: return (.signedOut, nil)
        case .verificationRequired: return (.verify, nil)
        case .keychainUnavailable, .fetchError: return (.unreadable, nil)
        case .healthy, .foreignCredential, .tokenExpired, .unknown:
            // Without a fresh reading, as out of rotation, the last one stands until its reset.
            let spent = account.displayUsage?.buckets(for: pool).filter { $0.isSpent && ($0.resetAt ?? .distantPast) > now() }
            guard let until = spent?.compactMap(\.resetAt).max() else { return (.ok, nil) }
            return (.limit, until)
        }
    }

    /// The account agy runs on now, by its sign-in in the Keychain.
    private static func liveEmail(_ roster: AntigravityRoster) -> String? {
        roster.activeAccount?.foreignEmail ?? roster.activeAccount?.email
    }

    private static func isUUID(_ id: String) -> Bool { UUID(uuidString: id) != nil }

    /// SHA-256 of the kept salt and the lowercased e-mail.
    private func identifier(_ email: String) throws -> String {
        let salt = try self.salt ?? loadSalt()
        self.salt = salt
        let email = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return SHA256.hash(data: salt + Data(email.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func loadSalt() throws -> Data {
        let url = vault.directory.appendingPathComponent("control-salt")
        if FileManager.default.fileExists(atPath: url.path) {
            let kept = try Data(contentsOf: url)
            if kept.count == 32 { return kept }
        }
        let fresh = Data((0..<32).map { _ in UInt8.random(in: .min ... .max) })
        try AntigravityAtomicIO.writePrivate(fresh, to: url)
        return fresh
    }
}

// MARK: - Lines

private enum Operation: String, Codable {
    case switchAccount = "switch"
    case rotation, auto
}

private struct Request: Decodable {
    var v: Int
    var op: String
    var id: String?
    var account: String?
    var on: Bool?
    var refresh: Bool?
}

/// A change the socket's client asked for, kept with its outcome so its id never runs twice.
private struct Change: Codable {
    var id: String
    var op: Operation
    var account: String?
    var on: Bool?
    var at: Date
    var finished = false
    var refusal: AntigravityRefusal?

    init?(_ request: Request, op: Operation, at: Date) {
        guard let id = request.id.flatMap(UUID.init(uuidString:)),
              op == .auto || request.account?.wholeMatch(of: #/[0-9a-f]{64}/#) != nil,
              op == .switchAccount || request.on != nil else { return nil }
        self.id = id.uuidString.lowercased()
        self.op = op
        account = op == .auto ? nil : request.account
        on = op == .switchAccount ? nil : request.on
        self.at = at
    }

    var answer: Answer {
        if let refusal { return Answer(refusal: refusal) }
        return Answer(outcome: finished ? "done" : "accepted")
    }
}

private struct Answer: Encodable {
    var v = 1
    var ok: Bool
    var outcome: String?
    var refusal: AntigravityRefusal?

    init(outcome: String?) {
        ok = true
        self.outcome = outcome
    }

    init(refusal: AntigravityRefusal) {
        ok = false
        self.refusal = refusal
    }
}

/// Writes a missing value as `null`: the state names every field.
@propertyWrapper
private struct Nullable<Value: Encodable>: Encodable {
    var wrappedValue: Value?

    init(wrappedValue: Value?) { self.wrappedValue = wrappedValue }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        if let wrappedValue { try container.encode(wrappedValue) } else { try container.encodeNil() }
    }
}

private struct State: Encodable {
    var v = 1
    var app: String
    @Nullable var agy: String?
    var auto: Auto
    var accounts: [Account]
    @Nullable var change: Switch?
    var sessions: [Session]
    var recovering: [String]
    var timers: [String]
    var typed: [AntigravityTypedLine]
}

private struct Auto: Encodable {
    var on: Bool
    var line: Int
    @Nullable var weeklyLine: Int?
    var pool: String
}

private enum Health: String, Encodable {
    case ok, limit, signedOut, verify, unreadable
}

private struct Account: Encodable {
    var id: String
    var slot: Int
    var name: String
    var active: Bool
    var inRotation: Bool
    var health: Health
    @Nullable var until: Date?
    @Nullable var readAt: Date?
    var gemini: Pool
    var claude: Pool
}

private struct Pool: Encodable {
    @Nullable var fiveHour: Window?
    @Nullable var weekly: Window?

    init(_ usage: AntigravityPoolUsage?) {
        fiveHour = usage?.fiveHour.map(Window.init)
        weekly = usage?.weekly.map(Window.init)
    }
}

private struct Window: Encodable {
    var used: Int
    @Nullable var resetsAt: Date?

    init(_ bucket: AntigravityQuotaBucket) {
        used = Int(bucket.usedPct.rounded())
        resetsAt = bucket.resetAt
    }
}

private struct Switch: Encodable {
    var id: String
    var by: String
    var to: String
    var phase: String
    @Nullable var outcome: String?
    var moving: Int

    init(id: String, by: String, to: String, finished: Bool, refusal: AntigravityRefusal?, moving: Int) {
        self.id = id
        self.by = by
        self.to = to
        phase = !finished ? "moving" : refusal == nil ? "done" : "failed"
        outcome = finished ? refusal?.rawValue ?? "done" : nil
        self.moving = moving
    }
}

private enum SessionState: String, Encodable {
    case moved, moving, waitingForYou, outsideHerdr, unverified
}

private struct Session: Encodable {
    var conversation: String
    var account: String
    var state: SessionState
}
