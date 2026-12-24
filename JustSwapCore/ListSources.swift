import Foundation

/// The core's kept limits, `cache/usage.json`: percentages and times, no secret.
struct KeptLimits: Decodable {
    struct Window: Decodable {
        var pct: Double?
        var resetsAt: String?

        enum CodingKeys: String, CodingKey { case pct, resetsAt = "resets_at" }
    }

    struct Reading: Decodable {
        var fiveHour: Window?
        var sevenDay: Window?

        enum CodingKeys: String, CodingKey { case fiveHour = "five_hour", sevenDay = "seven_day" }
    }

    struct Account: Decodable {
        var email: String
        var organizationUuid: String?
        var lastGood: Reading?
        var lastAttemptAt: Double?
        var nextPollAt: Double?
        /// Until when the core that is reading this account holds it.
        var claimUntil: Double?

        var isBeingRead: Bool { (claimUntil ?? 0) > Date().timeIntervalSince1970 }
    }

    var schemaVersion: Int
    /// By slot.
    var accounts: [String: Account]

    /// Nil for a file this version can't read.
    init?(contentsOf path: String) {
        guard let data = FileManager.default.contents(atPath: path),
              let kept = try? JSONDecoder().decode(Self.self, from: data), kept.schemaVersion == 2 else { return nil }
        self = kept
    }
}

extension ListPayload {
    /// Puts the kept limits into the rows of the accounts they belong to. What the core derives
    /// from them (status, pace) stays as it last said.
    mutating func take(_ kept: KeptLimits) {
        for i in accounts.indices {
            guard let new = kept.accounts[String(accounts[i].number)],
                  AccountKey(email: new.email, organizationUuid: new.organizationUuid ?? "") == accounts[i].key else { continue }
            accounts[i].usageFetchInFlight = new.isBeingRead ? true : nil
            accounts[i].usageLastAttemptAt = new.lastAttemptAt.map(Self.timestamp) ?? accounts[i].usageLastAttemptAt
            accounts[i].usageNextPollAt = new.nextPollAt.map(Self.timestamp) ?? accounts[i].usageNextPollAt
            guard let reading = new.lastGood else { continue }
            var usage = accounts[i].displayUsage ?? Usage()
            usage.fiveHour = Self.window(usage.fiveHour, reading.fiveHour)
            usage.sevenDay = Self.window(usage.sevenDay, reading.sevenDay)
            if accounts[i].usage != nil { accounts[i].usage = usage } else { accounts[i].lastGoodUsage = usage }
        }
    }

    private static func window(_ old: UsageWindow?, _ new: KeptLimits.Window?) -> UsageWindow? {
        guard let new else { return nil }
        var window = old ?? UsageWindow(pct: nil)
        window.pct = new.pct
        window.resetsAt = new.resetsAt
        return window
    }

    private static func timestamp(_ seconds: Double) -> String {
        Date(timeIntervalSince1970: seconds).formatted(.iso8601)
    }
}

/// The files the account list comes from. Every reader of the list asks here what changed, so
/// one change starts the core once, and new limits start it only while a window shows the list.
public struct ListSources {
    private let accounts: String
    private let limits: String
    private let login: String
    private var stamps: [String: FileStamp] = [:]
    private var signedIn: ClaudeLogin?

    /// The rows hold limits newer than the core's last answer.
    public private(set) var coreIsBehind = false

    /// `accounts` is the core's `sequence.json`, `limits` its `cache/usage.json`, `login` is `~/.claude.json`.
    public init(accounts: String, limits: String, login: String) {
        self.accounts = accounts
        self.limits = limits
        self.login = login
    }

    /// Takes new limits into the list. True when the core has to be asked for the rest.
    public mutating func update(_ list: inout ListPayload?, shown: Bool) -> Bool {
        let accountsChanged = takeAccounts()
        guard take(limits) else { return accountsChanged }
        guard list != nil, let kept = KeptLimits(contentsOf: limits) else { return true }
        list?.take(kept)
        coreIsBehind = true
        // The core writes the file twice per reading: when it starts and with the result.
        return accountsChanged || shown && !kept.accounts.values.contains(where: \.isBeingRead)
    }

    /// The core is about to read the list: its answer holds every change up to here.
    public mutating func coreReads() {
        _ = takeAccounts()
        coreReadLimits()
    }

    /// The core has just read the limits itself.
    public mutating func coreReadLimits() {
        _ = take(limits)
        coreIsBehind = false
    }

    /// Whether the file changed since the last call for it.
    private mutating func take(_ path: String) -> Bool {
        guard let stamp = FileStamp(path), stamps[path] != stamp else { return false }
        stamps[path] = stamp
        return true
    }

    private mutating func takeAccounts() -> Bool {
        let changed = take(accounts)
        // Claude Code rewrites its file all the time; the list shows only who is signed in.
        guard take(login), let now = ClaudeLogin(contentsOf: login), now != signedIn else { return changed }
        signedIn = now
        return true
    }
}
