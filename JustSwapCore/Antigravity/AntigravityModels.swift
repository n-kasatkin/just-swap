import CryptoKit
import Foundation

// MARK: - Errors

public enum AntigravityError: Error, LocalizedError, Equatable, Sendable {
    case invalidCredential(String)
    case noLiveCredential
    case keychainLocked(String)
    case keychainFailed(status: Int32, message: String)
    case cliNotFound(String)
    case cliLaunch(String)
    case cliTimeout(seconds: Double)
    case cliFailed(status: Int32, message: String)
    case invalidUsagePayload(String)
    case accountNotFound(Int)
    case accountMismatch(expected: String, actual: String)
    case missingBackupCredential(slot: Int)
    case invalidSetting(key: String, reason: String)
    case invalidSlot(String)
    case liveProcessDeferred(pids: [Int32])
    case ioFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidCredential(let m): return "Invalid Antigravity credential: \(m)"
        case .noLiveCredential: return "No signed-in Antigravity account found in Keychain"
        case .keychainLocked(let m): return "macOS Keychain is locked or denied: \(m)"
        case .keychainFailed(let rc, let m): return "Keychain operation failed (rc=\(rc)): \(m)"
        case .cliNotFound(let m): return "Antigravity CLI (agy) not found: \(m)"
        case .cliLaunch(let m): return "Could not launch agy: \(m)"
        case .cliTimeout(let s): return "agy timed out after \(Int(s))s"
        case .cliFailed(let rc, let m): return m.isEmpty ? "agy exited with status \(rc)" : m
        case .invalidUsagePayload(let m): return "Invalid agy usage JSON: \(m)"
        case .accountNotFound(let n): return "Antigravity account slot \(n) not found"
        case .accountMismatch(let expected, let actual):
            return "Expected \(expected), but signed-in account is \(actual)"
        case .missingBackupCredential(let slot):
            return "No stored Keychain backup for Antigravity slot \(slot)"
        case .invalidSetting(let key, let reason): return "Invalid setting '\(key)': \(reason)"
        case .invalidSlot(let m): return m
        case .liveProcessDeferred(let pids):
            return "Deferred because running agy process(es) detected: \(pids.map(String.init).joined(separator: ", "))"
        case .ioFailed(let m): return "Storage error: \(m)"
        }
    }
}

// MARK: - ISO-8601 Date Utilities

public enum AntigravityISO8601 {
    private static let formatStyle = Date.ISO8601FormatStyle()
    private static let fractionalFormatStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    public static func format(_ date: Date) -> String {
        formatStyle.format(date)
    }

    public static func parse(_ string: String) -> Date? {
        if let date = try? fractionalFormatStyle.parse(string) {
            return date
        }
        if let date = try? formatStyle.parse(string) {
            return date
        }
        return ISODate.parse(string)
    }

    public static func makeEncoder(pretty: Bool = true) -> JSONEncoder {
        let enc = JSONEncoder()
        if pretty {
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        } else {
            enc.outputFormatting = [.sortedKeys]
        }
        enc.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(format(date))
        }
        return enc
    }

    public static func makeDecoder() -> JSONDecoder {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            if let str = try? container.decode(String.self), let parsed = parse(str) {
                return parsed
            }
            if let ts = try? container.decode(Double.self) {
                return Date(timeIntervalSince1970: ts)
            }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO-8601 date")
        }
        return dec
    }
}

// MARK: - Credential Payload (zalando/go-keyring + JSON)

public struct AntigravityCredentialPayload: Codable, Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let goKeyringPrefix = "go-keyring-base64:"

    public struct Token: Codable, Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
        public var accessToken: String
        public var tokenType: String
        public var refreshToken: String
        public var expiry: String?

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case tokenType = "token_type"
            case refreshToken = "refresh_token"
            case expiry
        }

        public init(accessToken: String, tokenType: String = "Bearer", refreshToken: String, expiry: String? = nil) {
            self.accessToken = accessToken
            self.tokenType = tokenType
            self.refreshToken = refreshToken
            self.expiry = expiry
        }

        public var description: String {
            "Token(type=\(tokenType), expiry=\(expiry ?? "none"), redacted)"
        }

        public var debugDescription: String { description }
    }

    public var token: Token
    public var authMethod: String?
    public var unified: Bool?
    public var idTokenEmail: String
    /// Preserves the exact string read from or written to macOS Keychain so
    /// unknown fields and the `go-keyring-base64:` envelope round-trip cleanly.
    public var rawEncoded: String

    enum CodingKeys: String, CodingKey {
        case token
        case authMethod = "auth_method"
        case unified
        case idTokenEmail = "id_token_email"
    }

    public init(
        token: Token,
        authMethod: String? = "oauth",
        unified: Bool? = true,
        idTokenEmail: String,
        rawEncoded: String? = nil
    ) {
        self.token = token
        self.authMethod = authMethod
        self.unified = unified
        self.idTokenEmail = idTokenEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        if let rawEncoded, !rawEncoded.isEmpty {
            self.rawEncoded = rawEncoded
        } else {
            self.rawEncoded = Self.encodeJSONToGoKeyring(
                WireBody(token: token, authMethod: authMethod, unified: unified, idTokenEmail: self.idTokenEmail)
            )
        }
    }

    private struct WireBody: Codable {
        var token: Token
        var authMethod: String?
        var unified: Bool?
        var idTokenEmail: String?

        enum CodingKeys: String, CodingKey {
            case token
            case authMethod = "auth_method"
            case unified
            case idTokenEmail = "id_token_email"
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let token = try c.decode(Token.self, forKey: .token)
        let authMethod = try c.decodeIfPresent(String.self, forKey: .authMethod)
        let unified = try c.decodeIfPresent(Bool.self, forKey: .unified)
        let rawEmail = try c.decode(String.self, forKey: .idTokenEmail)
        let trimmedEmail = rawEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedEmail.isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .idTokenEmail, in: c, debugDescription: "Empty id_token_email")
        }
        self.init(token: token, authMethod: authMethod, unified: unified, idTokenEmail: trimmedEmail, rawEncoded: nil)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(token, forKey: .token)
        try c.encodeIfPresent(authMethod, forKey: .authMethod)
        try c.encodeIfPresent(unified, forKey: .unified)
        try c.encode(idTokenEmail, forKey: .idTokenEmail)
    }

    /// Lowercased, trimmed email identity from `id_token_email`.
    public var email: String { idTokenEmail.trimmingCharacters(in: .whitespacesAndNewlines) }

    public var canonicalEmail: String { email.lowercased() }

    /// SHA-256 hex digest of `token.refresh_token` for CAS / quarantine / fingerprinting.
    public var refreshTokenFingerprint: String {
        Self.sha256Hex(token.refreshToken)
    }

    public var expiryDate: Date? {
        token.expiry.flatMap(AntigravityISO8601.parse)
    }

    public static func sha256Hex(_ secret: String) -> String {
        let digest = SHA256.hash(data: Data(secret.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Decodes a `go-keyring-base64:<base64>` payload or plain UTF-8 JSON.
    public static func decode(raw: String) throws -> AntigravityCredentialPayload {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw AntigravityError.invalidCredential("Empty Keychain value")
        }
        let jsonData: Data
        if trimmed.hasPrefix(goKeyringPrefix) {
            let b64 = String(trimmed.dropFirst(goKeyringPrefix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !b64.isEmpty, let decoded = Data(base64Encoded: b64) else {
                throw AntigravityError.invalidCredential("Malformed base64 payload after \(goKeyringPrefix)")
            }
            jsonData = decoded
        } else if trimmed.hasPrefix("{") {
            jsonData = Data(trimmed.utf8)
        } else {
            throw AntigravityError.invalidCredential("Unsupported credential encoding")
        }

        let body: WireBody
        do {
            body = try JSONDecoder().decode(WireBody.self, from: jsonData)
        } catch {
            throw AntigravityError.invalidCredential("JSON decode failed: \(error.localizedDescription)")
        }

        let email = (body.idTokenEmail ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !email.isEmpty else {
            throw AntigravityError.invalidCredential("Missing id_token_email")
        }
        guard !body.token.refreshToken.isEmpty else {
            throw AntigravityError.invalidCredential("Missing token.refresh_token")
        }

        return AntigravityCredentialPayload(
            token: body.token,
            authMethod: body.authMethod,
            unified: body.unified,
            idTokenEmail: email,
            rawEncoded: trimmed
        )
    }

    /// Returns the Keychain-ready string. Preserves `rawEncoded` when it already carries
    /// the `go-keyring-base64:` prefix (or when `preservePlainJSON` is true).
    public func encodedForKeychain(preservePlainJSON: Bool = false) -> String {
        if rawEncoded.hasPrefix(Self.goKeyringPrefix) {
            return rawEncoded
        }
        if preservePlainJSON && rawEncoded.hasPrefix("{") {
            return rawEncoded
        }
        if rawEncoded.hasPrefix("{") {
            return Self.goKeyringPrefix + Data(rawEncoded.utf8).base64EncodedString()
        }
        return Self.encodeJSONToGoKeyring(
            WireBody(token: token, authMethod: authMethod, unified: unified, idTokenEmail: idTokenEmail)
        )
    }

    private static func encodeJSONToGoKeyring(_ body: WireBody) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        let data = (try? enc.encode(body)) ?? Data()
        return goKeyringPrefix + data.base64EncodedString()
    }

    public var description: String {
        "AntigravityCredentialPayload(email=\(email), fp=\(refreshTokenFingerprint.prefix(12)), unified=\(unified ?? false))"
    }

    public var debugDescription: String { description }
}

// MARK: - Pools & Policies

public enum AntigravityPoolKind: String, Codable, Sendable, CaseIterable, Equatable {
    case gemini = "gemini"
    case thirdParty = "claude-gpt"

    public var label: String {
        switch self {
        case .gemini: return "Gemini"
        case .thirdParty: return "Claude & GPT"
        }
    }
}

public enum AntigravityPoolTarget: String, Codable, Sendable, CaseIterable, Equatable {
    case gemini = "gemini"
    case all = "all"
    case claudeGpt = "claude-gpt"

    public var pools: [AntigravityPoolKind] {
        switch self {
        case .gemini: return [.gemini]
        case .all: return [.gemini, .thirdParty]
        case .claudeGpt: return [.thirdParty]
        }
    }

    public var label: String {
        switch self {
        case .gemini: return "Gemini only"
        case .all: return "All pools (Gemini + Claude/GPT)"
        case .claudeGpt: return "Claude & GPT only"
        }
    }
}

public enum AntigravityLiveProcessPolicy: Codable, Sendable, Equatable, Hashable {
    case smartSwitch
    case newSessionsOnly
    case waitUntilClosed
    case unknown(String)

    public static var selectableCases: [AntigravityLiveProcessPolicy] {
        [.smartSwitch, .newSessionsOnly, .waitUntilClosed]
    }

    public var rawValue: String {
        switch self {
        case .smartSwitch: return "smart-switch"
        case .newSessionsOnly: return "new-sessions-only"
        case .waitUntilClosed: return "wait-until-closed"
        case .unknown(let value): return value
        }
    }

    public var label: String {
        switch self {
        case .smartSwitch: return "Smart switch"
        case .newSessionsOnly: return "New sessions only"
        case .waitUntilClosed: return "Wait until closed"
        case .unknown(let value): return "Unknown (\(value))"
        }
    }

    public var summary: String {
        switch self {
        case .smartSwitch:
            return "Switch between turns. Apply immediately when safely idle, queue while busy, and resume verified idle Herdr panes by exact conversation ID."
        case .newSessionsOnly:
            return "Change the launch default without restarting existing terminals. When Keychain identity is shared with running agy sessions, wait until they close."
        case .waitUntilClosed:
            return "Hold account changes until all running agy sessions exit, including idle sessions, then recheck eligibility."
        case .unknown(let value):
            return "Unrecognized policy '\(value)'. Changes are deferred safely until you pick a supported mode."
        }
    }

    public var isUnknown: Bool {
        if case .unknown = self { return true }
        return false
    }

    public var allowsHerdrRestartControl: Bool {
        self == .smartSwitch
    }

    /// Parses a persisted or user-supplied policy string.
    /// Legacy `"defer"` maps to `.waitUntilClosed`, legacy `"warn"` maps to `.smartSwitch`
    /// (with `migratedFromWarn == true`), and unknown values are preserved as `.unknown(raw)`.
    public static func parse(_ raw: String) -> (policy: AntigravityLiveProcessPolicy, migratedFromWarn: Bool) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        switch trimmed.lowercased() {
        case "smart-switch", "smartswitch", "smart_switch":
            return (.smartSwitch, false)
        case "new-sessions-only", "newsessionsonly", "new_sessions_only":
            return (.newSessionsOnly, false)
        case "wait-until-closed", "waituntilclosed", "wait_until_closed", "defer":
            return (.waitUntilClosed, false)
        case "warn":
            return (.smartSwitch, true)
        default:
            return (.unknown(trimmed), false)
        }
    }

    /// Strict parser for interactive `setSetting` calls; rejects unknown values.
    public init?(strictRawValue: String) {
        let (parsed, _) = Self.parse(strictRawValue)
        if parsed.isUnknown { return nil }
        self = parsed
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        self = Self.parse(raw).policy
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

// MARK: - Session & Coordinator State

public enum AntigravitySessionState: String, Codable, Sendable, Equatable {
    case busy
    case waiting
    case switching
    case verified
    case unverified
    case actionRequired = "action-required"

    public var label: String {
        switch self {
        case .busy: return "Busy"
        case .waiting: return "Waiting"
        case .switching: return "Switching"
        case .verified: return "Verified"
        case .unverified: return "Unverified"
        case .actionRequired: return "Action required"
        }
    }

    public var tone: SlotHealth.Tone {
        switch self {
        case .verified: return .good
        case .busy, .waiting, .switching, .unverified: return .warn
        case .actionRequired: return .bad
        }
    }
}

public enum AntigravitySwitchSource: Codable, Sendable, Equatable {
    case automatic(trigger: String)
    case manual

    public var isAutomatic: Bool {
        if case .automatic = self { return true }
        return false
    }

    public var trigger: String? {
        if case .automatic(let t) = self { return t }
        return nil
    }
}

public struct AntigravitySessionSnapshot: Sendable, Equatable, Identifiable {
    public var id: String
    public var label: String
    public var managedByHerdr: Bool
    public var paneID: String?
    public var pid: Int32?
    public var conversationID: String?
    public var verifiedSlot: Int?
    public var verifiedEmail: String?
    public var pendingTargetSlot: Int?
    public var pendingTargetEmail: String?
    public var state: AntigravitySessionState
    public var reason: String?
    public var canResume: Bool

    public init(
        id: String,
        label: String,
        managedByHerdr: Bool,
        paneID: String? = nil,
        pid: Int32? = nil,
        conversationID: String? = nil,
        verifiedSlot: Int? = nil,
        verifiedEmail: String? = nil,
        pendingTargetSlot: Int? = nil,
        pendingTargetEmail: String? = nil,
        state: AntigravitySessionState,
        reason: String? = nil,
        canResume: Bool = false
    ) {
        self.id = id
        self.label = label
        self.managedByHerdr = managedByHerdr
        self.paneID = paneID
        self.pid = pid
        self.conversationID = conversationID
        self.verifiedSlot = verifiedSlot
        self.verifiedEmail = verifiedEmail
        self.pendingTargetSlot = pendingTargetSlot
        self.pendingTargetEmail = pendingTargetEmail
        self.state = state
        self.reason = reason
        self.canResume = canResume
    }
}

public struct AntigravityPendingSwitch: Codable, Sendable, Equatable {
    public var targetSlot: Int
    public var targetEmail: String
    public var source: AntigravitySwitchSource
    public var reason: String
    public var queuedAt: Date
    public var emergencyQuotaInterrupt: Bool

    public init(
        targetSlot: Int,
        targetEmail: String,
        source: AntigravitySwitchSource,
        reason: String,
        queuedAt: Date,
        emergencyQuotaInterrupt: Bool = false
    ) {
        self.targetSlot = targetSlot
        self.targetEmail = targetEmail
        self.source = source
        self.reason = reason
        self.queuedAt = queuedAt
        self.emergencyQuotaInterrupt = emergencyQuotaInterrupt
    }
}

public struct AntigravitySwitchCoordinatorState: Sendable, Equatable {
    public var launchDefaultSlot: Int?
    public var launchDefaultEmail: String?
    public var pendingSwitch: AntigravityPendingSwitch?
    public var sessions: [AntigravitySessionSnapshot]
    public var delayReason: String?
    public var actionRequiredMessage: String?

    public init(
        launchDefaultSlot: Int? = nil,
        launchDefaultEmail: String? = nil,
        pendingSwitch: AntigravityPendingSwitch? = nil,
        sessions: [AntigravitySessionSnapshot] = [],
        delayReason: String? = nil,
        actionRequiredMessage: String? = nil
    ) {
        self.launchDefaultSlot = launchDefaultSlot
        self.launchDefaultEmail = launchDefaultEmail
        self.pendingSwitch = pendingSwitch
        self.sessions = sessions
        self.delayReason = delayReason
        self.actionRequiredMessage = actionRequiredMessage
    }
}

// MARK: - Quota & Usage

public struct AntigravityQuotaBucket: Codable, Sendable, Equatable {
    public var id: String
    public var name: String?
    /// `"5h"` or `"weekly"`.
    public var window: String
    public var remainingFraction: Double
    public var usedPct: Double
    public var resetAt: Date?
    public var expectedPct: Double?
    public var aheadOfPace: Bool?
    public var projectedExhaustionAt: Date?
    public var willLastToReset: Bool?

    public init(
        id: String,
        name: String? = nil,
        window: String,
        remainingFraction: Double,
        usedPct: Double? = nil,
        resetAt: Date? = nil,
        expectedPct: Double? = nil,
        aheadOfPace: Bool? = nil,
        projectedExhaustionAt: Date? = nil,
        willLastToReset: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.window = window
        let clampedRemaining = min(1.0, max(0.0, remainingFraction))
        self.remainingFraction = clampedRemaining
        let computedUsed = usedPct ?? ((1.0 - clampedRemaining) * 100.0)
        self.usedPct = min(100.0, max(0.0, computedUsed))
        self.resetAt = resetAt
        self.expectedPct = expectedPct
        self.aheadOfPace = aheadOfPace
        self.projectedExhaustionAt = projectedExhaustionAt
        self.willLastToReset = willLastToReset
    }

    public var isSpent: Bool {
        usedPct >= 100.0 || remainingFraction <= 0.0
    }

    public var isFiveHour: Bool {
        window == "5h"
    }

    public var isWeekly: Bool {
        window == "weekly" || window == "7d"
    }
}

public struct AntigravityPoolUsage: Codable, Sendable, Equatable {
    public var fiveHour: AntigravityQuotaBucket?
    public var weekly: AntigravityQuotaBucket?

    public init(fiveHour: AntigravityQuotaBucket? = nil, weekly: AntigravityQuotaBucket? = nil) {
        self.fiveHour = fiveHour
        self.weekly = weekly
    }

    public var hasAnyReading: Bool {
        fiveHour != nil || weekly != nil
    }

    public var buckets: [AntigravityQuotaBucket] {
        [fiveHour, weekly].compactMap { $0 }
    }
}

public struct AntigravityUsage: Codable, Sendable, Equatable {
    public var gemini: AntigravityPoolUsage
    public var thirdParty: AntigravityPoolUsage
    public var fetchedAt: Date
    public var source: String
    public var error: String?

    public init(
        gemini: AntigravityPoolUsage = AntigravityPoolUsage(),
        thirdParty: AntigravityPoolUsage = AntigravityPoolUsage(),
        fetchedAt: Date = Date(),
        source: String = "agy-cli",
        error: String? = nil
    ) {
        self.gemini = gemini
        self.thirdParty = thirdParty
        self.fetchedAt = fetchedAt
        self.source = source
        self.error = error
    }

    public func pool(_ kind: AntigravityPoolKind) -> AntigravityPoolUsage {
        switch kind {
        case .gemini: return gemini
        case .thirdParty: return thirdParty
        }
    }

    public func buckets(for target: AntigravityPoolTarget) -> [AntigravityQuotaBucket] {
        target.pools.flatMap { pool($0).buckets }
    }

    public var hasAnyReading: Bool {
        gemini.hasAnyReading || thirdParty.hasAnyReading
    }

    /// Returns a copy with 7-day pace fields populated on both pools' weekly buckets.
    public func withWeeklyPace(evaluatedAt: Date? = nil) -> AntigravityUsage {
        let ref = evaluatedAt ?? fetchedAt
        var copy = self
        if let gw = copy.gemini.weekly {
            copy.gemini.weekly = WeeklyPaceCalculator.apply(to: gw, fetchedAt: ref)
        }
        if let tw = copy.thirdParty.weekly {
            copy.thirdParty.weekly = WeeklyPaceCalculator.apply(to: tw, fetchedAt: ref)
        }
        return copy
    }
}

// MARK: - Health

public enum AntigravityHealth: Equatable, Sendable {
    case healthy
    case limited(until: Date?)
    case quarantined(reason: String?)
    case reloginRequired
    case verificationRequired(URL)
    case tokenExpired
    case keychainUnavailable
    case foreignCredential(actualEmail: String?)
    case noCredentials
    case fetchError(String)
    case unknown

    public var isLimited: Bool {
        if case .limited = self { return true }
        return false
    }

    public var verificationURL: URL? {
        if case .verificationRequired(let url) = self { return url }
        return nil
    }

    public static func extractVerificationURL(from text: String) -> URL? {
        let splitChars = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'<>"))
        let trimChars = CharacterSet(charactersIn: "()[]{}.,;:")
        let allowedPathPrefixes = ["/v3/signin/", "/signin/", "/servicelogin", "/accountchooser"]
        for rawToken in text.components(separatedBy: splitChars) where !rawToken.isEmpty {
            guard let start = rawToken.range(of: "https://", options: [.caseInsensitive]) else {
                continue
            }
            let candidate = String(rawToken[start.lowerBound...]).trimmingCharacters(in: trimChars)
            guard let url = URL(string: candidate),
                  url.scheme?.lowercased() == "https",
                  url.host?.lowercased() == "accounts.google.com" else {
                continue
            }
            let lowerPath = url.path.lowercased()
            if allowedPathPrefixes.contains(where: { lowerPath.hasPrefix($0) }) {
                return url
            }
        }
        return nil
    }

    public var tone: SlotHealth.Tone {
        switch self {
        case .healthy: return .good
        case .limited, .verificationRequired, .tokenExpired, .keychainUnavailable, .foreignCredential, .fetchError: return .warn
        case .quarantined, .reloginRequired: return .bad
        case .noCredentials, .unknown: return .neutral
        }
    }

    public var glyph: String? {
        switch self {
        case .limited: return "hourglass"
        case .quarantined: return "nosign"
        case .reloginRequired: return "person.crop.circle.badge.exclamationmark"
        case .verificationRequired, .fetchError, .foreignCredential: return "exclamationmark.triangle"
        case .keychainUnavailable: return "lock"
        case .healthy, .tokenExpired, .noCredentials, .unknown: return nil
        }
    }

    public func label(clock: (Date) -> String = { Format.clock($0) }) -> String {
        switch self {
        case .healthy: return "Healthy"
        case .limited(let until): return until.map { "Limit until \(clock($0))" } ?? "At limit"
        case .quarantined: return "Quarantined"
        case .reloginRequired: return "Re-login needed"
        case .verificationRequired: return "Verify account"
        case .tokenExpired: return "Token expired"
        case .keychainUnavailable: return "Keychain locked"
        case .foreignCredential: return "Keychain drift"
        case .noCredentials: return "No credentials"
        case .fetchError(let e): return "Error · \(e)"
        case .unknown: return "No fresh reading"
        }
    }

    public var detail: String? {
        switch self {
        case .quarantined(let reason):
            return "Held out of rotation\(reason.map { " (\($0))" } ?? ""); sign in again via agy login and re-capture this slot"
        case .reloginRequired:
            return "The OAuth refresh token was rejected; sign in again with agy login"
        case .verificationRequired:
            return "Google requires browser verification for this account"
        case .tokenExpired:
            return "Access token expired; agy refreshes it automatically on the next request"
        case .keychainUnavailable:
            return "macOS Keychain was locked or denied access"
        case .foreignCredential(let actual):
            let who = actual.map { " (\($0))" } ?? ""
            return "Live Antigravity Keychain belongs to another account\(who); switch or re-assert to repair"
        case .noCredentials:
            return "No stored Keychain backup for this slot"
        case .limited:
            return "Quota is exhausted; this slot waits for its reset window"
        case .fetchError:
            return "The last agy usage probe failed"
        case .healthy, .unknown:
            return nil
        }
    }
}

// MARK: - Account & Roster

public struct AntigravityAccount: Codable, Sendable, Equatable, Identifiable {
    public var number: Int
    public var email: String
    public var tier: String?
    public var alias: String?
    public var disabled: Bool
    public var threshold: Double?
    public var priority: Int?
    public var addedAt: Date
    public var active: Bool
    public var usage: AntigravityUsage?
    public var lastGoodUsage: AntigravityUsage?
    public var usageFetchedAt: Date?
    public var lastGoodFetchedAt: Date?
    public var usageLastAttemptAt: Date?
    public var usageNextPollAt: Date?
    public var usageError: String?
    public var usageRetryAt: Date?
    public var usageFetchInFlight: Bool
    public var quarantine: Quarantine?
    public var loginExpiresAt: Date?
    public var hasStoredCredential: Bool
    public var foreignEmail: String?

    public init(
        number: Int,
        email: String,
        tier: String? = nil,
        alias: String? = nil,
        disabled: Bool = false,
        threshold: Double? = nil,
        priority: Int? = nil,
        addedAt: Date = Date(),
        active: Bool = false,
        usage: AntigravityUsage? = nil,
        lastGoodUsage: AntigravityUsage? = nil,
        usageFetchedAt: Date? = nil,
        lastGoodFetchedAt: Date? = nil,
        usageLastAttemptAt: Date? = nil,
        usageNextPollAt: Date? = nil,
        usageError: String? = nil,
        usageRetryAt: Date? = nil,
        usageFetchInFlight: Bool = false,
        quarantine: Quarantine? = nil,
        loginExpiresAt: Date? = nil,
        hasStoredCredential: Bool = true,
        foreignEmail: String? = nil
    ) {
        self.number = number
        self.email = email
        self.tier = tier
        self.alias = alias
        self.disabled = disabled
        self.threshold = threshold
        self.priority = priority
        self.addedAt = addedAt
        self.active = active
        self.usage = usage
        self.lastGoodUsage = lastGoodUsage
        self.usageFetchedAt = usageFetchedAt
        self.lastGoodFetchedAt = lastGoodFetchedAt
        self.usageLastAttemptAt = usageLastAttemptAt
        self.usageNextPollAt = usageNextPollAt
        self.usageError = usageError
        self.usageRetryAt = usageRetryAt
        self.usageFetchInFlight = usageFetchInFlight
        self.quarantine = quarantine
        self.loginExpiresAt = loginExpiresAt
        self.hasStoredCredential = hasStoredCredential
        self.foreignEmail = foreignEmail
    }

    public var id: String { email.lowercased() }
    public var isEnabled: Bool { !disabled }
    public var displayName: String { (alias?.isEmpty == false ? alias : nil) ?? email }

    public var shortName: String {
        if let alias, !alias.isEmpty { return alias }
        if let at = email.firstIndex(of: "@") {
            let local = String(email[..<at])
            if !local.isEmpty { return local }
        }
        return email
    }

    public var displayUsage: AntigravityUsage? { usage ?? lastGoodUsage }
    public var isStale: Bool { usage == nil && lastGoodUsage != nil }
    public var measuredAt: Date? { usageFetchedAt ?? lastGoodFetchedAt }
    public var lastAttemptAt: Date? { usageLastAttemptAt ?? measuredAt }
    public var nextAttemptAt: Date? { usageNextPollAt ?? usageRetryAt }

    public func isProbed(ignoringDisabled: Bool) -> Bool {
        !ignoringDisabled || isEnabled || active
    }

    public var health: AntigravityHealth {
        health(for: .gemini)
    }

    public func health(for pool: AntigravityPoolTarget, now: Date = Date()) -> AntigravityHealth {
        if let q = quarantine {
            return .quarantined(reason: q.reason)
        }
        if !hasStoredCredential {
            return .noCredentials
        }
        if let foreignEmail {
            return .foreignCredential(actualEmail: foreignEmail)
        }
        if let err = usageError, let verifyURL = AntigravityHealth.extractVerificationURL(from: err) {
            return .verificationRequired(verifyURL)
        }
        if let err = usageError, usage == nil {
            let lower = err.lowercased()
            if lower.contains("invalid_grant") || lower.contains("relogin") || lower.contains("not signed in") || lower.contains("unauthenticated") {
                return .reloginRequired
            }
            if lower.contains("keychain") {
                return .keychainUnavailable
            }
            return .fetchError(err)
        }
        if let current = usage {
            let spent = current.buckets(for: pool).filter(\.isSpent)
            if !spent.isEmpty {
                let until = spent.compactMap(\.resetAt).max()
                return .limited(until: until)
            }
            if current.hasAnyReading {
                return .healthy
            }
        }
        if let exp = loginExpiresAt, exp < now, usage == nil, lastGoodUsage == nil {
            return .tokenExpired
        }
        if let err = usageError {
            return .fetchError(err)
        }
        return .unknown
    }
}

public struct AntigravityUnclaimedEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var email: String?
    public var fingerprint: String?
    public var reason: String
    public var stashedAt: Date
    public var fileName: String

    public init(
        id: String,
        email: String? = nil,
        fingerprint: String? = nil,
        reason: String,
        stashedAt: Date = Date(),
        fileName: String
    ) {
        self.id = id
        self.email = email
        self.fingerprint = fingerprint
        self.reason = reason
        self.stashedAt = stashedAt
        self.fileName = fileName
    }
}

public struct AntigravityRoster: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var activeAccountNumber: Int?
    public var accounts: [AntigravityAccount]
    public var unclaimedCount: Int
    public var driftedLiveEmail: String?
    public var runningAgyPIDs: [Int32]

    public init(
        schemaVersion: Int = 1,
        activeAccountNumber: Int? = nil,
        accounts: [AntigravityAccount] = [],
        unclaimedCount: Int = 0,
        driftedLiveEmail: String? = nil,
        runningAgyPIDs: [Int32] = []
    ) {
        self.schemaVersion = schemaVersion
        self.activeAccountNumber = activeAccountNumber
        self.accounts = accounts
        self.unclaimedCount = unclaimedCount
        self.driftedLiveEmail = driftedLiveEmail
        self.runningAgyPIDs = runningAgyPIDs
    }

    public var activeAccount: AntigravityAccount? {
        accounts.first { $0.active } ?? activeAccountNumber.flatMap { num in
            accounts.first { $0.number == num }
        }
    }
}

// MARK: - Settings

public struct AntigravitySettings: Codable, Sendable, Equatable {
    public static let strategyChoices = [
        "best",
        "weekly-first",
        "consume-first",
        "priority-consume-first",
    ]

    public var threshold: Double
    public var weeklyThreshold: Double?
    public var intervalSeconds: Double
    public var cooldownSeconds: Double
    public var hysteresisPct: Double
    public var strategy: String
    public var unhealthyTicks: Int
    public var pool: AntigravityPoolTarget
    public var liveProcessPolicy: AntigravityLiveProcessPolicy
    public var guardKeychainDrift: Bool
    public var restartHerdrSessions: Bool
    public var autoContinueOnQuotaInterrupt: Bool
    /// One-time migration notice flag set when a legacy `"warn"` policy is decoded into `.smartSwitch`.
    public var warnMigrationNoticePending: Bool

    public init(
        threshold: Double = 90.0,
        weeklyThreshold: Double? = nil,
        intervalSeconds: Double = 60.0,
        cooldownSeconds: Double = 300.0,
        hysteresisPct: Double = 10.0,
        strategy: String = "best",
        unhealthyTicks: Int = 3,
        pool: AntigravityPoolTarget = .gemini,
        liveProcessPolicy: AntigravityLiveProcessPolicy = .smartSwitch,
        guardKeychainDrift: Bool = true,
        restartHerdrSessions: Bool = true,
        autoContinueOnQuotaInterrupt: Bool = true,
        warnMigrationNoticePending: Bool = false
    ) {
        self.threshold = threshold
        self.weeklyThreshold = weeklyThreshold
        self.intervalSeconds = intervalSeconds
        self.cooldownSeconds = cooldownSeconds
        self.hysteresisPct = hysteresisPct
        self.strategy = strategy
        self.unhealthyTicks = unhealthyTicks
        self.pool = pool
        self.liveProcessPolicy = liveProcessPolicy
        self.guardKeychainDrift = guardKeychainDrift
        self.restartHerdrSessions = restartHerdrSessions
        self.autoContinueOnQuotaInterrupt = autoContinueOnQuotaInterrupt
        self.warnMigrationNoticePending = warnMigrationNoticePending
    }

    enum CodingKeys: String, CodingKey {
        case threshold
        case weeklyThreshold
        case intervalSeconds
        case cooldownSeconds
        case hysteresisPct
        case strategy
        case unhealthyTicks
        case pool
        case liveProcessPolicy
        case guardKeychainDrift
        case restartHerdrSessions
        case autoContinueOnQuotaInterrupt
        case warnMigrationNoticePending
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self.defaults
        self.threshold = try c.decodeIfPresent(Double.self, forKey: .threshold) ?? d.threshold
        self.weeklyThreshold = try c.decodeIfPresent(Double.self, forKey: .weeklyThreshold)
        self.intervalSeconds = try c.decodeIfPresent(Double.self, forKey: .intervalSeconds) ?? d.intervalSeconds
        self.cooldownSeconds = try c.decodeIfPresent(Double.self, forKey: .cooldownSeconds) ?? d.cooldownSeconds
        self.hysteresisPct = try c.decodeIfPresent(Double.self, forKey: .hysteresisPct) ?? d.hysteresisPct
        self.strategy = try c.decodeIfPresent(String.self, forKey: .strategy) ?? d.strategy
        self.unhealthyTicks = try c.decodeIfPresent(Int.self, forKey: .unhealthyTicks) ?? d.unhealthyTicks
        self.pool = try c.decodeIfPresent(AntigravityPoolTarget.self, forKey: .pool) ?? d.pool

        let storedNotice = try c.decodeIfPresent(Bool.self, forKey: .warnMigrationNoticePending)
        if let rawPolicy = try c.decodeIfPresent(String.self, forKey: .liveProcessPolicy) {
            let parsed = AntigravityLiveProcessPolicy.parse(rawPolicy)
            self.liveProcessPolicy = parsed.policy
            self.warnMigrationNoticePending = storedNotice ?? parsed.migratedFromWarn
        } else {
            self.liveProcessPolicy = d.liveProcessPolicy
            self.warnMigrationNoticePending = storedNotice ?? false
        }

        self.guardKeychainDrift = try c.decodeIfPresent(Bool.self, forKey: .guardKeychainDrift) ?? d.guardKeychainDrift
        self.restartHerdrSessions = try c.decodeIfPresent(Bool.self, forKey: .restartHerdrSessions) ?? d.restartHerdrSessions
        self.autoContinueOnQuotaInterrupt = try c.decodeIfPresent(Bool.self, forKey: .autoContinueOnQuotaInterrupt) ?? true
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(threshold, forKey: .threshold)
        try c.encodeIfPresent(weeklyThreshold, forKey: .weeklyThreshold)
        try c.encode(intervalSeconds, forKey: .intervalSeconds)
        try c.encode(cooldownSeconds, forKey: .cooldownSeconds)
        try c.encode(hysteresisPct, forKey: .hysteresisPct)
        try c.encode(strategy, forKey: .strategy)
        try c.encode(unhealthyTicks, forKey: .unhealthyTicks)
        try c.encode(pool, forKey: .pool)
        try c.encode(liveProcessPolicy, forKey: .liveProcessPolicy)
        try c.encode(guardKeychainDrift, forKey: .guardKeychainDrift)
        try c.encode(restartHerdrSessions, forKey: .restartHerdrSessions)
        try c.encode(autoContinueOnQuotaInterrupt, forKey: .autoContinueOnQuotaInterrupt)
        if warnMigrationNoticePending {
            try c.encode(warnMigrationNoticePending, forKey: .warnMigrationNoticePending)
        }
    }

    public static let defaults = AntigravitySettings()

    public func toConfigSettings() -> [ConfigSetting] {
        let d = Self.defaults
        return [
            ConfigSetting(
                key: "autoswitch.threshold",
                value: .number(threshold),
                isSet: threshold != d.threshold,
                kind: "float",
                default: .number(d.threshold),
                min: 50,
                max: 99.9,
                choices: nil,
                help: "Switch away when the 5-hour quota reaches this percentage."
            ),
            ConfigSetting(
                key: "autoswitch.weeklyThreshold",
                value: weeklyThreshold.map(JSONScalar.number) ?? .null,
                isSet: weeklyThreshold != nil,
                kind: "float",
                default: nil,
                min: 50,
                max: 99.9,
                choices: nil,
                help: "Optional separate switch line for weekly quota buckets."
            ),
            ConfigSetting(
                key: "autoswitch.intervalSeconds",
                value: .number(intervalSeconds),
                isSet: intervalSeconds != d.intervalSeconds,
                kind: "float",
                default: .number(d.intervalSeconds),
                min: 15,
                max: 3600,
                choices: nil,
                help: "Seconds between autoswitch ticks."
            ),
            ConfigSetting(
                key: "autoswitch.cooldownSeconds",
                value: .number(cooldownSeconds),
                isSet: cooldownSeconds != d.cooldownSeconds,
                kind: "float",
                default: .number(d.cooldownSeconds),
                min: 0,
                max: 86400,
                choices: nil,
                help: "Minimum seconds between automatic switches."
            ),
            ConfigSetting(
                key: "autoswitch.hysteresisPct",
                value: .number(hysteresisPct),
                isSet: hysteresisPct != d.hysteresisPct,
                kind: "float",
                default: .number(d.hysteresisPct),
                min: 0,
                max: 50,
                choices: nil,
                help: "Minimum headroom margin a candidate needs over the active slot."
            ),
            ConfigSetting(
                key: "autoswitch.strategy",
                value: .string(strategy),
                isSet: strategy != d.strategy,
                kind: "choice",
                default: .string(d.strategy),
                min: nil,
                max: nil,
                choices: Self.strategyChoices,
                help: "How the engine chooses when to leave and which slot to land on."
            ),
            ConfigSetting(
                key: "autoswitch.unhealthyTicks",
                value: .number(Double(unhealthyTicks)),
                isSet: unhealthyTicks != d.unhealthyTicks,
                kind: "int",
                default: .number(Double(d.unhealthyTicks)),
                min: 1,
                max: 100,
                choices: nil,
                help: "Consecutive unreadable polls before failing over off the active slot."
            ),
            ConfigSetting(
                key: "antigravity.pool",
                value: .string(pool.rawValue),
                isSet: pool != d.pool,
                kind: "choice",
                default: .string(d.pool.rawValue),
                min: nil,
                max: nil,
                choices: AntigravityPoolTarget.allCases.map(\.rawValue),
                help: "Which Antigravity quota pool drives switching (Gemini-first by default)."
            ),
            ConfigSetting(
                key: "antigravity.liveProcessPolicy",
                value: .string(liveProcessPolicy.rawValue),
                isSet: liveProcessPolicy != d.liveProcessPolicy,
                kind: "choice",
                default: .string(d.liveProcessPolicy.rawValue),
                min: nil,
                max: nil,
                choices: AntigravityLiveProcessPolicy.selectableCases.map(\.rawValue),
                help: "How running agy CLI sessions are handled when switching accounts."
            ),
            ConfigSetting(
                key: "antigravity.guardKeychainDrift",
                value: .bool(guardKeychainDrift),
                isSet: guardKeychainDrift != d.guardKeychainDrift,
                kind: "bool",
                default: .bool(d.guardKeychainDrift),
                min: nil,
                max: nil,
                choices: nil,
                help: "Detect when another client replaces the live Antigravity Keychain item."
            ),
            ConfigSetting(
                key: "antigravity.restartHerdrSessions",
                value: .bool(restartHerdrSessions),
                isSet: restartHerdrSessions != d.restartHerdrSessions,
                kind: "bool",
                default: .bool(d.restartHerdrSessions),
                min: nil,
                max: nil,
                choices: nil,
                help: "Resume verified idle Herdr agy panes by exact conversation ID in Smart switch mode."
            ),
            ConfigSetting(
                key: "antigravity.autoContinueOnQuotaInterrupt",
                value: .bool(autoContinueOnQuotaInterrupt),
                isSet: autoContinueOnQuotaInterrupt != d.autoContinueOnQuotaInterrupt,
                kind: "bool",
                default: .bool(d.autoContinueOnQuotaInterrupt),
                min: nil,
                max: nil,
                choices: nil,
                help: "Send a single continuation prompt to working sessions interrupted by a quota limit switch."
            ),
        ]
    }

    public mutating func apply(key: String, value: String) throws {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        switch key {
        case "autoswitch.threshold":
            guard let v = Double(trimmed), (50.0...99.9).contains(v) else {
                throw AntigravityError.invalidSetting(key: key, reason: "Must be a number between 50 and 99.9")
            }
            threshold = v
        case "autoswitch.weeklyThreshold":
            if trimmed.isEmpty || trimmed.lowercased() == "null" || trimmed.lowercased() == "none" {
                weeklyThreshold = nil
                return
            }
            guard let v = Double(trimmed), (50.0...99.9).contains(v) else {
                throw AntigravityError.invalidSetting(key: key, reason: "Must be a number between 50 and 99.9")
            }
            weeklyThreshold = v
        case "autoswitch.intervalSeconds":
            guard let v = Double(trimmed), (15.0...3600.0).contains(v) else {
                throw AntigravityError.invalidSetting(key: key, reason: "Must be between 15 and 3600 seconds")
            }
            intervalSeconds = v
        case "autoswitch.cooldownSeconds":
            guard let v = Double(trimmed), (0.0...86400.0).contains(v) else {
                throw AntigravityError.invalidSetting(key: key, reason: "Must be between 0 and 86400 seconds")
            }
            cooldownSeconds = v
        case "autoswitch.hysteresisPct":
            guard let v = Double(trimmed), (0.0...50.0).contains(v) else {
                throw AntigravityError.invalidSetting(key: key, reason: "Must be between 0 and 50")
            }
            hysteresisPct = v
        case "autoswitch.strategy":
            guard Self.strategyChoices.contains(trimmed) else {
                throw AntigravityError.invalidSetting(key: key, reason: "Must be one of: \(Self.strategyChoices.joined(separator: ", "))")
            }
            strategy = trimmed
        case "autoswitch.unhealthyTicks":
            guard let v = Int(trimmed), (1...100).contains(v) else {
                throw AntigravityError.invalidSetting(key: key, reason: "Must be an integer between 1 and 100")
            }
            unhealthyTicks = v
        case "antigravity.pool":
            guard let p = AntigravityPoolTarget(rawValue: trimmed) else {
                throw AntigravityError.invalidSetting(key: key, reason: "Must be gemini, all, or claude-gpt")
            }
            pool = p
        case "antigravity.liveProcessPolicy":
            guard let policy = AntigravityLiveProcessPolicy(strictRawValue: trimmed) else {
                throw AntigravityError.invalidSetting(
                    key: key,
                    reason: "Must be smart-switch, new-sessions-only, or wait-until-closed"
                )
            }
            liveProcessPolicy = policy
            warnMigrationNoticePending = false
        case "antigravity.guardKeychainDrift":
            switch trimmed.lowercased() {
            case "true", "1", "yes", "on": guardKeychainDrift = true
            case "false", "0", "no", "off": guardKeychainDrift = false
            default:
                throw AntigravityError.invalidSetting(key: key, reason: "Must be true or false")
            }
        case "antigravity.restartHerdrSessions":
            switch trimmed.lowercased() {
            case "true", "1", "yes", "on": restartHerdrSessions = true
            case "false", "0", "no", "off": restartHerdrSessions = false
            default:
                throw AntigravityError.invalidSetting(key: key, reason: "Must be true or false")
            }
        case "antigravity.autoContinueOnQuotaInterrupt":
            switch trimmed.lowercased() {
            case "true", "1", "yes", "on": autoContinueOnQuotaInterrupt = true
            case "false", "0", "no", "off": autoContinueOnQuotaInterrupt = false
            default:
                throw AntigravityError.invalidSetting(key: key, reason: "Must be true or false")
            }
        default:
            throw AntigravityError.invalidSetting(key: key, reason: "Unknown setting key")
        }
    }

    public mutating func unset(key: String) throws {
        let d = Self.defaults
        switch key {
        case "autoswitch.threshold": threshold = d.threshold
        case "autoswitch.weeklyThreshold": weeklyThreshold = d.weeklyThreshold
        case "autoswitch.intervalSeconds": intervalSeconds = d.intervalSeconds
        case "autoswitch.cooldownSeconds": cooldownSeconds = d.cooldownSeconds
        case "autoswitch.hysteresisPct": hysteresisPct = d.hysteresisPct
        case "autoswitch.strategy": strategy = d.strategy
        case "autoswitch.unhealthyTicks": unhealthyTicks = d.unhealthyTicks
        case "antigravity.pool": pool = d.pool
        case "antigravity.liveProcessPolicy":
            liveProcessPolicy = d.liveProcessPolicy
            warnMigrationNoticePending = false
        case "antigravity.guardKeychainDrift": guardKeychainDrift = d.guardKeychainDrift
        case "antigravity.restartHerdrSessions": restartHerdrSessions = d.restartHerdrSessions
        case "antigravity.autoContinueOnQuotaInterrupt": autoContinueOnQuotaInterrupt = d.autoContinueOnQuotaInterrupt
        default:
            throw AntigravityError.invalidSetting(key: key, reason: "Unknown setting key")
        }
    }
}

// MARK: - Events & Switch History

public enum AntigravityAutoEvent: Codable, Sendable, Equatable {
    case poll(
        timestamp: Date,
        activeSlot: Int?,
        activeEmail: String?,
        headroomBySlot: [Int: Double?],
        threshold: Double,
        weeklyThreshold: Double?,
        pool: AntigravityPoolTarget,
        fetchErrors: [Int: String]
    )
    case switched(
        timestamp: Date,
        trigger: String,
        fromSlot: Int?,
        fromEmail: String?,
        toSlot: Int,
        toEmail: String,
        warnings: [String]
    )
    case noSwitch(timestamp: Date, reason: String, detail: String?)
    case deferred(timestamp: Date, reason: String, runningPIDs: [Int32])
    case quarantined(timestamp: Date, slot: Int, email: String, reason: String)
    case unquarantined(timestamp: Date, slot: Int, email: String)
    case allExhausted(timestamp: Date, earliestResetAt: Date?)
    case keychainDriftDetected(
        timestamp: Date,
        expectedSlot: Int,
        expectedEmail: String,
        actualEmail: String?,
        reasserted: Bool
    )
    case sleep(timestamp: Date, seconds: Double, until: Date)
    case error(timestamp: Date, message: String)

    public var timestamp: Date {
        switch self {
        case .poll(let ts, _, _, _, _, _, _, _),
             .switched(let ts, _, _, _, _, _, _),
             .noSwitch(let ts, _, _),
             .deferred(let ts, _, _),
             .quarantined(let ts, _, _, _),
             .unquarantined(let ts, _, _),
             .allExhausted(let ts, _),
             .keychainDriftDetected(let ts, _, _, _, _),
             .sleep(let ts, _, _),
             .error(let ts, _):
            return ts
        }
    }

    public var notification: (title: String, body: String)? {
        switch self {
        case .switched(_, let trigger, let fromSlot, _, let toSlot, let toEmail, let warnings):
            let from = fromSlot.map { "Slot \($0)" } ?? "(none)"
            if warnings.isEmpty {
                return ("Antigravity switched", "\(from) → Slot \(toSlot) (\(toEmail)) (\(trigger))")
            }
            let detail = warnings.joined(separator: "; ")
            return ("Antigravity switched (partial)", "\(from) → Slot \(toSlot) (\(toEmail)) (\(trigger)): \(detail)")
        case .quarantined(_, let slot, let email, let reason):
            return ("Antigravity slot quarantined", "Slot \(slot) (\(email)): \(reason)")
        case .allExhausted(_, let earliest):
            let when = earliest.map { Format.clock($0) }
            return ("All Antigravity accounts exhausted", when.map { "Earliest reset at \($0)" } ?? "No reset time known")
        case .keychainDriftDetected(_, let expectedSlot, let expectedEmail, let actualEmail, let reasserted):
            let action = reasserted ? "re-asserted" : "detected"
            return ("Antigravity Keychain drift \(action)", "Expected Slot \(expectedSlot) (\(expectedEmail)), found \(actualEmail ?? "empty")")
        default:
            return nil
        }
    }
}

public struct AntigravitySwitchRecord: Codable, Sendable, Equatable, Identifiable {
    public var date: Date
    public var fromSlot: Int?
    public var fromEmail: String?
    public var toSlot: Int?
    public var toEmail: String?
    public var trigger: String?
    public var warnings: [String]

    public var id: String {
        "\(Int(date.timeIntervalSince1970))-\(fromSlot ?? -1)-\(toSlot ?? -1)"
    }

    public init(
        date: Date,
        fromSlot: Int?,
        fromEmail: String? = nil,
        toSlot: Int?,
        toEmail: String? = nil,
        trigger: String? = nil,
        warnings: [String] = []
    ) {
        self.date = date
        self.fromSlot = fromSlot
        self.fromEmail = fromEmail
        self.toSlot = toSlot
        self.toEmail = toEmail
        self.trigger = trigger
        self.warnings = warnings
    }

    public var asSwitchRecord: SwitchRecord {
        SwitchRecord(date: date, from: fromSlot, to: toSlot, trigger: trigger)
    }
}
