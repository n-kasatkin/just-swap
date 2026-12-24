import Foundation
import Security

// MARK: - Keychain Store Protocol & Slot Naming

public protocol AntigravityKeychainStore: Sendable {
    /// Changes with every change of an item; nil when that can't be told.
    var stamp: FileStamp? { get }
    func read(service: String, account: String) async throws -> String?
    func write(service: String, account: String, value: String) async throws
    func delete(service: String, account: String) async throws
    func exists(service: String, account: String) async throws -> Bool
}

public extension AntigravityKeychainStore {
    var stamp: FileStamp? { nil }
}

public enum AntigravityLiveSlot {
    /// Live macOS Keychain service used by `agy` (Antigravity CLI).
    public static let service = "gemini"
    public static let unifiedAccount = "antigravity-unified"
    public static let legacyAccount = "antigravity"

    /// Backup macOS Keychain service managed by JustSwap for Antigravity accounts.
    public static let backupService = "just-swap-antigravity"

    /// Resolves the live Keychain account name used by `agy`.
    /// When `~/.gemini/antigravity-unified-session` exists, `agy` uses `"antigravity-unified"`;
    /// otherwise it falls back to `"antigravity"`.
    public static func liveAccount(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String {
        let marker = homeDirectory
            .appendingPathComponent(".gemini", isDirectory: true)
            .appendingPathComponent("antigravity-unified-session")
        if FileManager.default.fileExists(atPath: marker.path) {
            return unifiedAccount
        }
        return legacyAccount
    }

    public static func backupAccount(slot: Int, email: String) -> String {
        "account-\(slot)-\(email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
    }

    public static func previousBackupAccount(slot: Int, email: String) -> String {
        backupAccount(slot: slot, email: email) + ".prev"
    }
}

// MARK: - macOS `/usr/bin/security` Keychain Implementation

/// macOS Keychain wrapper using `/usr/bin/security` directly so ACLs remain
/// anchored to Apple's system binary and secrets stay out of process argv.
public struct MacOSAntigravityKeychain: AntigravityKeychainStore, Sendable {
    public static let securityExecutable = URL(fileURLWithPath: "/usr/bin/security")
    /// `security -i` reads lines via a 4096-byte `fgets()` buffer; keep 64 bytes of margin.
    public static let stdinLineLimit = 4096 - 64
    private static let itemNotFoundStatus: Int32 = 44
    private static let duplicateItemStatus: Int32 = 45
    private static let interactionNotAllowedStatus: Int32 = 36
    private static let userCanceledStatus: Int32 = 128
    private static let duplicateRetryDelaysMs: [UInt64] = [50, 100, 200, 400]

    public let timeout: TimeInterval
    private let environment: [String: String]
    private let securityRunner: @Sendable ([String], String?) async throws -> ProcessResult

    public init(
        timeout: TimeInterval = 5.0,
        environment: [String: String] = CoreEnvironment.make()
    ) {
        self.timeout = timeout
        self.environment = environment
        self.securityRunner = { args, stdin in
            try await ProcessRunner.run(
                Self.securityExecutable,
                args,
                environment: environment,
                timeout: timeout,
                stdin: stdin
            )
        }
    }

    init(
        timeout: TimeInterval = 5.0,
        environment: [String: String] = CoreEnvironment.make(),
        securityRunner: @escaping @Sendable ([String], String?) async throws -> ProcessResult
    ) {
        self.timeout = timeout
        self.environment = environment
        self.securityRunner = securityRunner
    }

    /// `security` keeps the items in this file and rewrites it for every change, unless the user
    /// made another keychain the default one.
    private static let loginKeychain = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Keychains/login.keychain-db").path

    public var stamp: FileStamp? {
        Self.defaultKeychain() == Self.loginKeychain ? FileStamp(Self.loginKeychain) : nil
    }

    private static func defaultKeychain() -> String? {
        var keychain: SecKeychain?
        var length = UInt32(PATH_MAX)
        var path = [CChar](repeating: 0, count: Int(length))
        guard SecKeychainCopyDefault(&keychain) == errSecSuccess, let keychain,
              SecKeychainGetPath(keychain, &length, &path) == errSecSuccess else { return nil }
        return String(decoding: path.prefix(Int(length)).map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    public func read(service: String, account: String) async throws -> String? {
        let result = try await runSecurity(
            ["find-generic-password", "-a", account, "-w", "-s", service]
        )
        if result.status == Self.itemNotFoundStatus {
            return nil
        }
        guard result.status == 0 else {
            throw Self.classifyFailure(status: result.status, stderr: result.stderrText, op: "find-generic-password")
        }
        var raw = String(decoding: result.stdout, as: UTF8.self)
        if raw.hasSuffix("\r\n") {
            raw.removeLast(2)
        } else if raw.hasSuffix("\n") {
            raw.removeLast()
        }
        return Self.decodeHexIfNeeded(raw)
    }

    public func write(service: String, account: String, value: String) async throws {
        let stdinLine = Self.interactiveWriteLine(service: service, account: account, value: value)

        if stdinLine.utf8.count <= Self.stdinLineLimit {
            var attempt = 0
            while true {
                let result = try await runSecurity(["-i"], stdin: stdinLine)
                // `security -i` can occasionally exit 0 while printing a SecKeychain error to stderr.
                let stderrTrimmed = result.stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
                let isDuplicate = Self.isDuplicateItemFailure(status: result.status, stderr: stderrTrimmed)
                if isDuplicate && attempt < Self.duplicateRetryDelaysMs.count {
                    try await Task.sleep(for: .milliseconds(Self.duplicateRetryDelaysMs[attempt]))
                    attempt += 1
                    continue
                }
                if result.status == 0, Self.looksLikeInteractiveError(stderrTrimmed) {
                    throw Self.classifyFailure(status: 1, stderr: stderrTrimmed, op: "add-generic-password")
                }
                guard result.status == 0 else {
                    throw Self.classifyFailure(status: result.status, stderr: result.stderrText, op: "add-generic-password")
                }
                return
            }
        } else {
            // Exceeds `security -i` 4096-byte line buffer: write directly via Security.framework
            // in-process so credential bytes are never exposed on process argv.
            let data = Data(value.utf8)
            var status: OSStatus = errSecSuccess
            for attempt in 0...Self.duplicateRetryDelaysMs.count {
                status = await Task.detached(priority: .userInitiated) {
                    Self.writeOnceViaSecurityFramework(service: service, account: account, data: data)
                }.value
                if status == errSecDuplicateItem && attempt < Self.duplicateRetryDelaysMs.count {
                    try await Task.sleep(for: .milliseconds(Self.duplicateRetryDelaysMs[attempt]))
                    continue
                }
                break
            }
            guard status == errSecSuccess else {
                let msg = (SecCopyErrorMessageString(status, nil) as String?) ?? "OSStatus \(status)"
                if status == errSecInteractionNotAllowed || status == errSecUserCanceled || status == errSecAuthFailed {
                    throw AntigravityError.keychainLocked(msg)
                }
                throw AntigravityError.keychainFailed(status: status, message: msg)
            }
        }
    }

    private static func writeOnceViaSecurityFramework(service: String, account: String, data: Data) -> OSStatus {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attributesToUpdate: [String: Any] = [
            kSecValueData as String: data,
        ]
        var status = SecItemUpdate(query as CFDictionary, attributesToUpdate as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            status = SecItemAdd(addQuery as CFDictionary, nil)
        }
        return status
    }

    public func delete(service: String, account: String) async throws {
        let result = try await runSecurity(
            ["delete-generic-password", "-a", account, "-s", service]
        )
        if result.status == 0 || result.status == Self.itemNotFoundStatus {
            return
        }
        throw Self.classifyFailure(status: result.status, stderr: result.stderrText, op: "delete-generic-password")
    }

    public func exists(service: String, account: String) async throws -> Bool {
        // Attribute-only lookup (no `-w`) so nothing is decrypted and no Keychain prompt fires.
        let result = try await runSecurity(
            ["find-generic-password", "-a", account, "-s", service]
        )
        if result.status == 0 {
            return true
        }
        if result.status == Self.itemNotFoundStatus {
            return false
        }
        throw Self.classifyFailure(status: result.status, stderr: result.stderrText, op: "find-generic-password")
    }

    private func runSecurity(_ args: [String], stdin: String? = nil) async throws -> ProcessResult {
        do {
            return try await securityRunner(args, stdin)
        } catch let err as CoreError {
            switch err {
            case .timeout(let s):
                throw AntigravityError.keychainFailed(status: -1, message: "security timed out after \(Int(s))s")
            case .launch(let m):
                throw AntigravityError.keychainFailed(status: -1, message: m)
            default:
                throw AntigravityError.keychainFailed(status: -1, message: err.localizedDescription)
            }
        }
    }

    // MARK: - Pure Helpers (internal for tests)

    static func isDuplicateItemFailure(status: Int32, stderr: String) -> Bool {
        if status == duplicateItemStatus { return true }
        let lower = stderr.lowercased()
        return lower.contains("already exists in the keychain")
            || lower.contains("-25299")
            || lower.contains("duplicate item")
            || lower.contains("errsecduplicateitem")
    }

    static func interactiveWriteLine(service: String, account: String, value: String) -> String {
        let header = "add-generic-password -U -a \(quoteForInteractive(account)) -s \(quoteForInteractive(service))"
        if isSafeForInteractivePlainValue(value) {
            return "\(header) -w \(quoteForInteractive(value))\n"
        }
        return "\(header) -X \(hexEncode(value))\n"
    }

    /// True when `value` contains only printable ASCII without quotes, backslashes, or newlines,
    /// allowing `-w` over `security -i` stdin (half the line length of `-X <hex>`).
    static func isSafeForInteractivePlainValue(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { byte in
            byte >= 0x20 && byte <= 0x7E
                && byte != 0x22 // "
                && byte != 0x27 // '
                && byte != 0x5C // \
        }
    }

    static func quoteForInteractive(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    static func hexEncode(_ value: String) -> String {
        Data(value.utf8).map { String(format: "%02x", $0) }.joined()
    }

    /// `security find-generic-password -w` prints hex when the stored item contains
    /// non-ASCII or control bytes. Decode back to UTF-8 if it represents a credential.
    static func decodeHexIfNeeded(_ raw: String) -> String {
        if raw.hasPrefix(AntigravityCredentialPayload.goKeyringPrefix) || raw.hasPrefix("{") {
            return raw
        }
        guard !raw.isEmpty, raw.count % 2 == 0, let bytes = hexDecode(raw),
              let text = String(data: bytes, encoding: .utf8) else {
            return raw
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix(AntigravityCredentialPayload.goKeyringPrefix) || trimmed.hasPrefix("{") {
            return text
        }
        return raw
    }

    static func hexDecode(_ hex: String) -> Data? {
        let chars = Array(hex.utf8)
        guard chars.count % 2 == 0 else { return nil }
        var out = Data(capacity: chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let hi = hexNibble(chars[i]), let lo = hexNibble(chars[i + 1]) else {
                return nil
            }
            out.append((hi << 4) | lo)
            i += 2
        }
        return out
    }

    private static func hexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: return byte - 48         // 0-9
        case 65...70: return byte - 65 + 10    // A-F
        case 97...102: return byte - 97 + 10   // a-f
        default: return nil
        }
    }

    private static func looksLikeInteractiveError(_ stderr: String) -> Bool {
        guard !stderr.isEmpty else { return false }
        let lower = stderr.lowercased()
        return lower.contains("seckeychain") || lower.contains("security: ") || lower.contains("errsec")
    }

    private static func classifyFailure(status: Int32, stderr: String, op: String) -> AntigravityError {
        let cleaned = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = cleaned.lowercased()
        if status == interactionNotAllowedStatus
            || status == userCanceledStatus
            || lower.contains("interaction is not allowed")
            || lower.contains("user canceled")
            || lower.contains("keychain is locked")
        {
            return .keychainLocked(cleaned.isEmpty ? "\(op) denied (rc=\(status))" : cleaned)
        }
        return .keychainFailed(status: status, message: cleaned.isEmpty ? "\(op) failed" : cleaned)
    }
}

// MARK: - In-Memory Test Double

public actor InMemoryAntigravityKeychain: AntigravityKeychainStore {
    public struct Key: Hashable, Sendable {
        public var service: String
        public var account: String

        public init(service: String, account: String) {
            self.service = service
            self.account = account
        }
    }

    private var storage: [Key: String] = [:]
    private var writeFailure: (service: String?, account: String?, error: AntigravityError)?
    private var readFailure: AntigravityError?
    public private(set) var writeCount: Int = 0

    public init(initial: [Key: String] = [:]) {
        self.storage = initial
    }

    public func read(service: String, account: String) async throws -> String? {
        if let readFailure { throw readFailure }
        return storage[Key(service: service, account: account)]
    }

    public func write(service: String, account: String, value: String) async throws {
        if let f = writeFailure {
            let serviceMatch = (f.service == nil || f.service == service)
            let accountMatch = (f.account == nil || f.account == account)
            if serviceMatch && accountMatch {
                throw f.error
            }
        }
        writeCount += 1
        storage[Key(service: service, account: account)] = value
    }

    public func delete(service: String, account: String) async throws {
        storage.removeValue(forKey: Key(service: service, account: account))
    }

    public func exists(service: String, account: String) async throws -> Bool {
        storage[Key(service: service, account: account)] != nil
    }

    public func setWriteFailure(
        service: String? = nil,
        account: String? = nil,
        error: AntigravityError?
    ) {
        if let error {
            writeFailure = (service, account, error)
        } else {
            writeFailure = nil
        }
    }

    public func setReadFailure(_ error: AntigravityError?) {
        readFailure = error
    }

    public func snapshot() -> [Key: String] {
        storage
    }
}
