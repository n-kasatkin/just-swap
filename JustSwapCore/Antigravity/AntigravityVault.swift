import Darwin
import Foundation

// MARK: - Atomic 0600 File I/O & Advisory Locking

public enum AntigravityAtomicIO {
    /// Atomically writes `data` to `url` with `0600` permissions via `mkstemp` + `fsync` + `rename`.
    public static func writePrivate(_ data: Data, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let template = dir.appendingPathComponent(".\(url.lastPathComponent).tmp.XXXXXX").path
        var cTemplate = Array(template.utf8CString)
        let fd = mkstemp(&cTemplate)
        guard fd >= 0 else {
            throw AntigravityError.ioFailed("mkstemp failed for \(url.lastPathComponent): \(String(cString: strerror(errno)))")
        }
        let tempPath = cTemplate.withUnsafeBufferPointer { buf -> String in
            guard let base = buf.baseAddress else { return "" }
            return String(cString: base)
        }

        var closed = false
        defer {
            if !closed { close(fd) }
        }

        if fchmod(fd, 0o600) != 0 {
            let err = String(cString: strerror(errno))
            unlink(tempPath)
            throw AntigravityError.ioFailed("fchmod(0600) failed: \(err)")
        }

        let writeErr: String? = data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return nil }
            var remaining = rawBuf.count
            var offset = 0
            while remaining > 0 {
                let n = Darwin.write(fd, base.advanced(by: offset), remaining)
                if n < 0 {
                    if errno == EINTR { continue }
                    return String(cString: strerror(errno))
                }
                offset += n
                remaining -= n
            }
            return nil
        }

        if let writeErr {
            unlink(tempPath)
            throw AntigravityError.ioFailed("write failed for \(url.lastPathComponent): \(writeErr)")
        }

        while fsync(fd) != 0 {
            if errno == EINTR { continue }
            let err = String(cString: strerror(errno))
            unlink(tempPath)
            throw AntigravityError.ioFailed("fsync failed for \(url.lastPathComponent): \(err)")
        }
        close(fd)
        closed = true

        if rename(tempPath, url.path) != 0 {
            let err = String(cString: strerror(errno))
            unlink(tempPath)
            throw AntigravityError.ioFailed("rename failed for \(url.lastPathComponent): \(err)")
        }
    }

    public static func writeJSON<T: Encodable>(_ value: T, to url: URL, pretty: Bool = true) throws {
        let data = try AntigravityISO8601.makeEncoder(pretty: pretty).encode(value)
        try writePrivate(data, to: url)
    }

    public static func readJSON<T: Decodable>(_ type: T.Type, from url: URL) throws -> T? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        return try AntigravityISO8601.makeDecoder().decode(T.self, from: data)
    }

    public static func appendLine(_ line: String, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw AntigravityError.ioFailed("open append failed for \(url.lastPathComponent): \(String(cString: strerror(errno)))")
        }
        defer { close(fd) }
        _ = fchmod(fd, 0o600)
        let payload = Data((line.hasSuffix("\n") ? line : line + "\n").utf8)
        payload.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var remaining = rawBuf.count
            var offset = 0
            while remaining > 0 {
                let n = Darwin.write(fd, base.advanced(by: offset), remaining)
                if n < 0 {
                    if errno == EINTR { continue }
                    break
                }
                offset += n
                remaining -= n
            }
        }
    }
}

// MARK: - Vault Result Types

public struct AntigravitySwitchResult: Sendable, Equatable {
    public var fromSlot: Int?
    public var fromEmail: String?
    public var toSlot: Int
    public var toEmail: String
    public var stashedUnclaimedID: String?
    public var warnings: [String]

    public init(
        fromSlot: Int?,
        fromEmail: String?,
        toSlot: Int,
        toEmail: String,
        stashedUnclaimedID: String? = nil,
        warnings: [String] = []
    ) {
        self.fromSlot = fromSlot
        self.fromEmail = fromEmail
        self.toSlot = toSlot
        self.toEmail = toEmail
        self.stashedUnclaimedID = stashedUnclaimedID
        self.warnings = warnings
    }
}

public struct AntigravityDriftCheckResult: Sendable, Equatable {
    public var drifted: Bool
    public var expectedSlot: Int?
    public var expectedEmail: String?
    public var actualEmail: String?
    public var reasserted: Bool
    public var stashedUnclaimedID: String?

    public init(
        drifted: Bool,
        expectedSlot: Int? = nil,
        expectedEmail: String? = nil,
        actualEmail: String? = nil,
        reasserted: Bool = false,
        stashedUnclaimedID: String? = nil
    ) {
        self.drifted = drifted
        self.expectedSlot = expectedSlot
        self.expectedEmail = expectedEmail
        self.actualEmail = actualEmail
        self.reasserted = reasserted
        self.stashedUnclaimedID = stashedUnclaimedID
    }
}

public struct AntigravityExportBundle: Codable, Sendable, Equatable {
    public struct Entry: Codable, Sendable, Equatable {
        public var number: Int
        public var email: String
        public var tier: String?
        public var alias: String?
        public var disabled: Bool
        public var threshold: Double?
        public var priority: Int?
        public var addedAt: Date
        public var credentialRaw: String?
    }

    public var schemaVersion: Int
    public var exportedAt: Date
    public var activeAccountNumber: Int?
    public var settings: AntigravitySettings
    public var accounts: [Entry]

    public init(
        schemaVersion: Int = 1,
        exportedAt: Date = Date(),
        activeAccountNumber: Int? = nil,
        settings: AntigravitySettings = .defaults,
        accounts: [Entry] = []
    ) {
        self.schemaVersion = schemaVersion
        self.exportedAt = exportedAt
        self.activeAccountNumber = activeAccountNumber
        self.settings = settings
        self.accounts = accounts
    }
}

// MARK: - Antigravity Vault Actor

public actor AntigravityVault {
    public struct StoredAccount: Codable, Sendable, Equatable {
        public var number: Int
        public var email: String
        public var tier: String?
        public var alias: String?
        public var disabled: Bool
        public var threshold: Double?
        public var priority: Int?
        public var addedAt: Date
        public var loginExpiresAt: Date?
        public var lastFingerprint: String?

        public init(
            number: Int,
            email: String,
            tier: String? = nil,
            alias: String? = nil,
            disabled: Bool = false,
            threshold: Double? = nil,
            priority: Int? = nil,
            addedAt: Date = Date(),
            loginExpiresAt: Date? = nil,
            lastFingerprint: String? = nil
        ) {
            self.number = number
            self.email = email
            self.tier = tier
            self.alias = alias
            self.disabled = disabled
            self.threshold = threshold
            self.priority = priority
            self.addedAt = addedAt
            self.loginExpiresAt = loginExpiresAt
            self.lastFingerprint = lastFingerprint
        }
    }

    public struct VaultState: Codable, Sendable, Equatable {
        public var schemaVersion: Int
        public var activeAccountNumber: Int?
        public var accounts: [StoredAccount]

        public init(
            schemaVersion: Int = 1,
            activeAccountNumber: Int? = nil,
            accounts: [StoredAccount] = []
        ) {
            self.schemaVersion = schemaVersion
            self.activeAccountNumber = activeAccountNumber
            self.accounts = accounts
        }

        fileprivate func switchIndex(slot: Int, expectedEmail: String?) throws -> Int {
            let matches = accounts.indices.filter { accounts[$0].number == slot }
            guard let index = matches.first else { throw AntigravityError.accountNotFound(slot) }
            let email = accounts[index].email
            guard matches.count == 1, accounts.count(where: { $0.email.lowercased() == email.lowercased() }) == 1 else {
                throw AntigravityError.invalidSlot("Ambiguous account in slot \(slot)")
            }
            if let expectedEmail, email.lowercased() != expectedEmail.lowercased() {
                throw AntigravityError.accountMismatch(expected: expectedEmail, actual: email)
            }
            return index
        }
    }

    struct ProbeRestoreJournal: Codable, Sendable, Equatable {
        var service: String
        var account: String
        var originalRawEncoded: String?
        var probingSlot: Int
        var probingEmail: String
        var createdAt: Date
    }

    private struct UnclaimedManifest: Codable, Sendable {
        var schemaVersion: Int = 1
        var entries: [AntigravityUnclaimedEntry] = []
    }

    public nonisolated let directory: URL
    public nonisolated let keychain: any AntigravityKeychainStore
    private let homeDirectory: URL
    private let now: @Sendable () -> Date
    private var lockHeld = false
    private var lockWaiters: [CheckedContinuation<Void, Never>] = []
    private var lastLoggedDrift: String?
    private var seen: SeenItems?

    /// What the Keychain held at `stamp`: whose sign-in is live and which backups exist, never a secret.
    /// Only a good answer is kept, so any other is asked again.
    private struct SeenItems {
        var stamp: FileStamp
        var live: (account: String, email: String)?
        var backups: Set<String> = []
    }

    public static var defaultDirectory: URL {
        SupervisorLock.defaultDirectory.appendingPathComponent("antigravity", isDirectory: true)
    }

    public nonisolated var lockURL: URL { directory.appendingPathComponent(".lock") }
    public nonisolated var accountsURL: URL { directory.appendingPathComponent("accounts.json") }
    public nonisolated var settingsURL: URL { directory.appendingPathComponent("settings.json") }
    public nonisolated var probeJournalURL: URL { directory.appendingPathComponent(".probe-restore.json") }
    nonisolated var switchJournalURL: URL { directory.appendingPathComponent("switch-recovery.json") }
    public nonisolated var unclaimedDirectoryURL: URL { directory.appendingPathComponent("unclaimed", isDirectory: true) }
    public nonisolated var unclaimedManifestURL: URL { unclaimedDirectoryURL.appendingPathComponent("manifest.json") }
    public nonisolated var logURL: URL { directory.appendingPathComponent("antigravity-swap.log") }
    public nonisolated var switchesURL: URL { directory.appendingPathComponent("switches.jsonl") }
    public nonisolated var cacheDirectoryURL: URL { directory.appendingPathComponent("cache", isDirectory: true) }
    public nonisolated var autoswitchStateURL: URL { directory.appendingPathComponent("autoswitch_state.json") }

    public init(
        directory: URL = AntigravityVault.defaultDirectory,
        keychain: any AntigravityKeychainStore = MacOSAntigravityKeychain(),
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.directory = directory
        self.keychain = keychain
        self.homeDirectory = homeDirectory
        self.now = now
    }

    public nonisolated var liveKeychainService: String { AntigravityLiveSlot.service }
    public nonisolated var liveKeychainAccount: String { AntigravityLiveSlot.liveAccount(homeDirectory: homeDirectory) }

    // MARK: - Crash Recovery

    /// If a previous process died mid-probe leaving `.probe-restore.json` on disk,
    /// immediately restore the saved live Keychain item and delete the journal.
    @discardableResult
    public func recoverInterruptedProbeIfNeeded() async throws -> Bool {
        try await withFileLock {
            try await recoverInterruptedProbeUnlocked()
        }
    }

    private func recoverInterruptedProbeUnlocked() async throws -> Bool {
        guard let journal = try AntigravityAtomicIO.readJSON(ProbeRestoreJournal.self, from: probeJournalURL) else {
            return false
        }
        if let original = journal.originalRawEncoded {
            try await keychain.write(service: journal.service, account: journal.account, value: original)
        } else {
            try await keychain.delete(service: journal.service, account: journal.account)
        }
        try? FileManager.default.removeItem(at: probeJournalURL)
        appendLogUnlocked(
            level: "WARNING",
            message: "Recovered interrupted probe journal for slot \(journal.probingSlot) (\(journal.probingEmail)); restored live Keychain"
        )
        return true
    }

    // MARK: - Read State & Settings

    public func loadState() async throws -> VaultState {
        try await withFileLock {
            _ = try? await recoverInterruptedProbeUnlocked()
            return try loadStateUnlocked()
        }
    }

    public func loadSettings() async throws -> AntigravitySettings {
        try await withFileLock {
            try AntigravityAtomicIO.readJSON(AntigravitySettings.self, from: settingsURL) ?? .defaults
        }
    }

    public func saveSettings(_ settings: AntigravitySettings) async throws {
        try await withFileLock {
            try AntigravityAtomicIO.writeJSON(settings, to: settingsURL)
        }
    }

    @discardableResult
    public func setSetting(key: String, value: String) async throws -> AntigravitySettings {
        try await withFileLock {
            var s = (try AntigravityAtomicIO.readJSON(AntigravitySettings.self, from: settingsURL)) ?? .defaults
            try s.apply(key: key, value: value)
            try AntigravityAtomicIO.writeJSON(s, to: settingsURL)
            return s
        }
    }

    @discardableResult
    public func unsetSetting(key: String) async throws -> AntigravitySettings {
        try await withFileLock {
            var s = (try AntigravityAtomicIO.readJSON(AntigravitySettings.self, from: settingsURL)) ?? .defaults
            try s.unset(key: key)
            try AntigravityAtomicIO.writeJSON(s, to: settingsURL)
            return s
        }
    }

    public func liveCredentialPayload() async throws -> AntigravityCredentialPayload? {
        guard let raw = try await keychain.read(service: liveKeychainService, account: liveKeychainAccount) else {
            return nil
        }
        return try AntigravityCredentialPayload.decode(raw: raw)
    }

    public func backupPayload(for slot: Int) async throws -> AntigravityCredentialPayload? {
        let state = try loadStateUnlocked()
        guard let acct = state.accounts.first(where: { $0.number == slot }) else { return nil }
        return try await backupPayload(for: acct)
    }

    private func backupPayload(for acct: StoredAccount) async throws -> AntigravityCredentialPayload? {
        let backupAcct = AntigravityLiveSlot.backupAccount(slot: acct.number, email: acct.email)
        guard let raw = try await keychain.read(service: AntigravityLiveSlot.backupService, account: backupAcct) else {
            return nil
        }
        return try AntigravityCredentialPayload.decode(raw: raw)
    }

    /// `fresh` asks the Keychain even when its file is unchanged since the last answer.
    public func hasBackup(slot: Int, email: String, fresh: Bool = false) async -> Bool {
        let backupAcct = AntigravityLiveSlot.backupAccount(slot: slot, email: email)
        let stamp = keychain.stamp
        if !fresh, let seen, seen.stamp == stamp, seen.backups.contains(backupAcct) { return true }
        let exists = (try? await keychain.exists(service: AntigravityLiveSlot.backupService, account: backupAcct)) ?? false
        if exists { remember(at: stamp) { $0.backups.insert(backupAcct) } }
        return exists
    }

    /// `stamp` was taken before the read, so a change during it makes the answer outdated.
    private func remember(at stamp: FileStamp?, _ note: (inout SeenItems) -> Void) {
        guard let stamp else { return }
        var items = seen.flatMap { $0.stamp == stamp ? $0 : nil } ?? SeenItems(stamp: stamp)
        note(&items)
        seen = items
    }

    /// Decodes a `go-keyring-base64:` or plain JSON backup string into raw UTF-8 JSON bytes
    /// after validating the credential payload structure.
    public static func decodeBackupJSON(from raw: String) throws -> Data {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw AntigravityError.invalidCredential("Empty Keychain backup value")
        }
        let jsonData: Data
        if trimmed.hasPrefix(AntigravityCredentialPayload.goKeyringPrefix) {
            let b64 = String(trimmed.dropFirst(AntigravityCredentialPayload.goKeyringPrefix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !b64.isEmpty, let decoded = Data(base64Encoded: b64) else {
                throw AntigravityError.invalidCredential("Malformed base64 payload after \(AntigravityCredentialPayload.goKeyringPrefix)")
            }
            jsonData = decoded
        } else if trimmed.hasPrefix("{") {
            jsonData = Data(trimmed.utf8)
        } else {
            throw AntigravityError.invalidCredential("Unsupported credential encoding")
        }
        _ = try AntigravityCredentialPayload.decode(raw: trimmed)
        return jsonData
    }

    /// Reads the raw `just-swap-antigravity` backup for `slot` under the vault lock
    /// without ever touching the live `gemini` Keychain item.
    public func readSlotBackupRaw(slot: Int) async throws -> (raw: String, email: String, fingerprint: String?) {
        try await withFileLock {
            let state = try loadStateUnlocked()
            guard let acct = state.accounts.first(where: { $0.number == slot }) else {
                throw AntigravityError.accountNotFound(slot)
            }
            let backupKey = AntigravityLiveSlot.backupAccount(slot: acct.number, email: acct.email)
            guard let raw = try await keychain.read(service: AntigravityLiveSlot.backupService, account: backupKey) else {
                throw AntigravityError.missingBackupCredential(slot: slot)
            }
            let fingerprint = (try? AntigravityCredentialPayload.decode(raw: raw))?.refreshTokenFingerprint
                ?? acct.lastFingerprint
            return (raw: raw, email: acct.email, fingerprint: fingerprint)
        }
    }

    /// Persists a refreshed credential JSON from an isolated probe into `just-swap-antigravity`
    /// without touching the live `gemini` Keychain item. Preserves `.prev`, verifies email match,
    /// updates `lastFingerprint` and `loginExpiresAt` in `accounts.json` if changed, and avoids
    /// clobbering concurrent switches or re-logins.
    public func updateSlotBackupIfFresher(
        slot: Int,
        email: String,
        updatedPayloadJSON: Data,
        originalRaw: String
    ) async throws {
        guard let jsonText = String(data: updatedPayloadJSON, encoding: .utf8) else {
            throw AntigravityError.invalidCredential("Updated credential JSON is not valid UTF-8")
        }
        let updatedPayload = try AntigravityCredentialPayload.decode(raw: jsonText)
        let canonicalEmail = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard updatedPayload.canonicalEmail == canonicalEmail else {
            throw AntigravityError.accountMismatch(expected: email, actual: updatedPayload.email)
        }

        let encoded = AntigravityCredentialPayload.goKeyringPrefix + updatedPayloadJSON.base64EncodedString()

        try await withFileLock {
            var state = try loadStateUnlocked()
            guard let idx = state.accounts.firstIndex(where: {
                $0.number == slot && $0.email.lowercased() == canonicalEmail
            }) else {
                return
            }

            let storedEmail = state.accounts[idx].email
            let backupKey = AntigravityLiveSlot.backupAccount(slot: slot, email: storedEmail)
            guard let currentRaw = try await keychain.read(service: AntigravityLiveSlot.backupService, account: backupKey) else {
                return
            }
            guard encoded != currentRaw else { return }

            if currentRaw != originalRaw {
                guard let currentPayload = try? AntigravityCredentialPayload.decode(raw: currentRaw),
                      currentPayload.canonicalEmail == canonicalEmail,
                      currentPayload.refreshTokenFingerprint == updatedPayload.refreshTokenFingerprint,
                      let updatedExpiry = updatedPayload.expiryDate,
                      let currentExpiry = currentPayload.expiryDate,
                      updatedExpiry > currentExpiry else {
                    return
                }
            }

            let prevKey = AntigravityLiveSlot.previousBackupAccount(slot: slot, email: storedEmail)
            try? await keychain.write(service: AntigravityLiveSlot.backupService, account: prevKey, value: currentRaw)
            try await keychain.write(service: AntigravityLiveSlot.backupService, account: backupKey, value: encoded)

            let newFingerprint = updatedPayload.refreshTokenFingerprint
            let newExpiry = updatedPayload.expiryDate
            if state.accounts[idx].lastFingerprint != newFingerprint || state.accounts[idx].loginExpiresAt != newExpiry {
                state.accounts[idx].lastFingerprint = newFingerprint
                state.accounts[idx].loginExpiresAt = newExpiry
                try saveStateUnlocked(state)
            }
        }
    }

    // MARK: - Account Enrollment & Capture

    /// Reads the live Antigravity Keychain item, extracts `id_token_email`,
    /// stores its backup in `just-swap-antigravity`, and adds or updates its slot.
    @discardableResult
    public func addCurrent(expectedSlot: Int? = nil) async throws -> AntigravityAccount {
        try await captureLoggedInAccount(expectedSlot: expectedSlot, restorePrevious: false)
    }

    /// Run the login under the vault lock so a switch or drift repair cannot replace its result.
    /// The login callback must only drive the CLI and must not call back into the vault.
    @discardableResult
    public func captureLoggedInAccount(
        expectedSlot: Int? = nil,
        restorePrevious: Bool = false,
        login: (@Sendable () async throws -> Void)? = nil
    ) async throws -> AntigravityAccount {
        try await withFileLock {
            _ = try await recoverInterruptedProbeUnlocked()
            guard let login else {
                return try await captureUnlocked(expectedSlot: expectedSlot, restorePrevious: restorePrevious, original: nil)
            }
            let original = try await keychain.read(service: liveKeychainService, account: liveKeychainAccount)
            do {
                try await login()
                return try await captureUnlocked(expectedSlot: expectedSlot, restorePrevious: restorePrevious, original: original)
            } catch {
                if let original,
                   try await keychain.read(service: liveKeychainService, account: liveKeychainAccount) != original {
                    try await keychain.write(service: liveKeychainService, account: liveKeychainAccount, value: original)
                }
                throw error
            }
        }
    }

    private func captureUnlocked(
        expectedSlot: Int?, restorePrevious: Bool, original: String?
    ) async throws -> AntigravityAccount {
        guard let payload = try await liveCredentialPayload() else { throw AntigravityError.noLiveCredential }
        var state = try loadStateUnlocked()
        let previousActiveNumber = state.activeAccountNumber
        let encoded = payload.encodedForKeychain()

        let slotNumber: Int
        if let expectedSlot {
            guard expectedSlot >= 1 else {
                throw AntigravityError.invalidSlot("Slot number must be >= 1")
            }
            if let existingIdx = state.accounts.firstIndex(where: { $0.number == expectedSlot }) {
                let existing = state.accounts[existingIdx]
                if existing.email.lowercased() != payload.canonicalEmail {
                    throw AntigravityError.accountMismatch(expected: existing.email, actual: payload.email)
                }
                slotNumber = expectedSlot
                state.accounts[existingIdx].loginExpiresAt = payload.expiryDate
                state.accounts[existingIdx].lastFingerprint = payload.refreshTokenFingerprint
            } else {
                if let dup = state.accounts.first(where: { $0.email.lowercased() == payload.canonicalEmail }) {
                    throw AntigravityError.invalidSlot("Account \(payload.email) is already stored in slot \(dup.number)")
                }
                slotNumber = expectedSlot
                state.accounts.append(StoredAccount(
                    number: slotNumber,
                    email: payload.email,
                    addedAt: now(),
                    loginExpiresAt: payload.expiryDate,
                    lastFingerprint: payload.refreshTokenFingerprint
                ))
            }
        } else if let existingIdx = state.accounts.firstIndex(where: { $0.email.lowercased() == payload.canonicalEmail }) {
            slotNumber = state.accounts[existingIdx].number
            state.accounts[existingIdx].loginExpiresAt = payload.expiryDate
            state.accounts[existingIdx].lastFingerprint = payload.refreshTokenFingerprint
        } else {
            slotNumber = nextAvailableSlot(in: state.accounts)
            state.accounts.append(StoredAccount(
                number: slotNumber,
                email: payload.email,
                addedAt: now(),
                loginExpiresAt: payload.expiryDate,
                lastFingerprint: payload.refreshTokenFingerprint
            ))
        }

        state.accounts.sort { $0.number < $1.number }

        let restore: String?
        if restorePrevious, let prevNum = previousActiveNumber, prevNum != slotNumber {
            let previous = state.accounts[try state.switchIndex(slot: prevNum, expectedEmail: nil)]
            // The live token may have rotated since the last backup.
            if let original,
               (try? AntigravityCredentialPayload.decode(raw: original))?.canonicalEmail == previous.email.lowercased() {
                restore = original
            } else {
                guard let backup = try await backupPayload(for: previous) else {
                    throw AntigravityError.missingBackupCredential(slot: prevNum)
                }
                guard backup.canonicalEmail == previous.email.lowercased() else {
                    throw AntigravityError.accountMismatch(expected: previous.email, actual: backup.email)
                }
                restore = backup.encodedForKeychain()
            }
        } else {
            restore = nil
            state.activeAccountNumber = slotNumber
        }

        // Save backup (preserving previous generation in `.prev`).
        let backupAccount = AntigravityLiveSlot.backupAccount(slot: slotNumber, email: payload.email)
        let prevBackupAccount = AntigravityLiveSlot.previousBackupAccount(slot: slotNumber, email: payload.email)
        if let oldBackup = try await keychain.read(service: AntigravityLiveSlot.backupService, account: backupAccount) {
            try? await keychain.write(service: AntigravityLiveSlot.backupService, account: prevBackupAccount, value: oldBackup)
        }
        try await keychain.write(service: AntigravityLiveSlot.backupService, account: backupAccount, value: encoded)
        if let restore {
            try await keychain.write(service: liveKeychainService, account: liveKeychainAccount, value: restore)
        }
        try saveStateUnlocked(state)
        appendLogUnlocked(level: "INFO", message: "Captured Antigravity account slot \(slotNumber) (\(payload.email))")

        let stored = state.accounts.first(where: { $0.number == slotNumber })!
        return makeAccount(from: stored, activeNumber: state.activeAccountNumber, hasStoredCredential: true)
    }

    // MARK: - Transactional Switch

    /// Returns false only when both the vault and Keychain still identify the source account.
    func reconcileInterruptedSwitch(
        fromSlot: Int, fromEmail: String, toSlot: Int, toEmail: String
    ) async throws -> Bool {
        try await withFileLock {
            _ = try await recoverInterruptedProbeUnlocked()
            var state = try loadStateUnlocked()
            let fromIndex = try state.switchIndex(slot: fromSlot, expectedEmail: fromEmail)
            let toIndex = try state.switchIndex(slot: toSlot, expectedEmail: toEmail)
            guard state.activeAccountNumber == fromSlot || state.activeAccountNumber == toSlot else {
                throw AntigravityError.invalidSlot("Account slots changed during the interrupted switch")
            }
            guard let live = try await liveCredentialPayload() else {
                throw AntigravityError.noLiveCredential
            }
            if state.activeAccountNumber == toSlot, live.canonicalEmail == toEmail.lowercased() { return true }
            if state.activeAccountNumber == fromSlot, live.canonicalEmail == fromEmail.lowercased() { return false }
            guard state.activeAccountNumber == fromSlot, live.canonicalEmail == toEmail.lowercased(),
                  let saved = try await backupPayload(for: state.accounts[toIndex]),
                  saved.encodedForKeychain() == live.encodedForKeychain() else {
                throw AntigravityError.invalidCredential("Cannot confirm the interrupted switch from Keychain")
            }

            // switchTo saves the outgoing token before updating the live item and accounts.json.
            guard let outgoing = try await backupPayload(for: state.accounts[fromIndex]),
                  outgoing.canonicalEmail == fromEmail.lowercased() else {
                throw AntigravityError.invalidCredential("Cannot confirm the outgoing account backup")
            }
            state.accounts[fromIndex].loginExpiresAt = outgoing.expiryDate
            state.accounts[fromIndex].lastFingerprint = outgoing.refreshTokenFingerprint
            state.activeAccountNumber = toSlot
            try saveStateUnlocked(state)
            return true
        }
    }

    /// Atomically switches the live Antigravity Keychain to `slot` with full reverse-order rollback on any error.
    @discardableResult
    public func switchTo(
        slot: Int,
        force: Bool = false,
        trigger: String? = nil,
        recordHistory: Bool = true,
        expectedEmail: String? = nil,
        expectedSourceEmail: String? = nil
    ) async throws -> AntigravitySwitchResult {
        try await withFileLock {
            _ = try await recoverInterruptedProbeUnlocked()
            var state = try loadStateUnlocked()
            let targetIndex = try state.switchIndex(slot: slot, expectedEmail: expectedEmail)
            let target = state.accounts[targetIndex]
            guard let targetPayload = try await backupPayload(for: target) else {
                throw AntigravityError.missingBackupCredential(slot: slot)
            }
            guard targetPayload.canonicalEmail == target.email.lowercased() else {
                throw AntigravityError.accountMismatch(expected: target.email, actual: targetPayload.email)
            }

            let outgoing = state.activeAccountNumber.flatMap { activeNum in
                state.accounts.first(where: { $0.number == activeNum })
            }
            let originalLive = try await keychain.read(service: liveKeychainService, account: liveKeychainAccount)

            let live = originalLive.flatMap { try? AntigravityCredentialPayload.decode(raw: $0) }
            if let expectedSourceEmail {
                guard outgoing?.email == expectedSourceEmail, live?.canonicalEmail == expectedSourceEmail.lowercased() else {
                    throw AntigravityError.accountMismatch(expected: expectedSourceEmail, actual: live?.email ?? "unknown")
                }
            }

            var warnings: [String] = []
            var stashedID: String?

            // Rollback tracking (executed in reverse order if any step fails).
            var outgoingBackupRollback: (account: String, previousValue: String?)?
            var wroteLiveKeychain = false
            var skipLiveKeychainWrite = false

            do {
                if let originalLive {
                    if let decodedLive = live {
                        if let owner = state.accounts.first(where: {
                            ($0.number == state.activeAccountNumber || $0.number == target.number)
                                && $0.email.lowercased() == decodedLive.canonicalEmail
                        }) {
                            // Write back fresher rotated token to outgoing backup.
                            let outKey = AntigravityLiveSlot.backupAccount(slot: owner.number, email: owner.email)
                            let outPrevKey = AntigravityLiveSlot.previousBackupAccount(slot: owner.number, email: owner.email)
                            let previousBackup = try await keychain.read(service: AntigravityLiveSlot.backupService, account: outKey)
                            outgoingBackupRollback = (account: outKey, previousValue: previousBackup)
                            if let previousBackup {
                                try? await keychain.write(service: AntigravityLiveSlot.backupService, account: outPrevKey, value: previousBackup)
                            }
                            try await keychain.write(
                                service: AntigravityLiveSlot.backupService,
                                account: outKey,
                                value: decodedLive.encodedForKeychain()
                            )
                            if let outIdx = state.accounts.firstIndex(where: { $0.number == owner.number }) {
                                state.accounts[outIdx].loginExpiresAt = decodedLive.expiryDate
                                state.accounts[outIdx].lastFingerprint = decodedLive.refreshTokenFingerprint
                            }
                            if owner.number == target.number {
                                // Live Keychain already holds the fresher token for this slot;
                                // keep it intact rather than overwriting with the pre-read backup.
                                skipLiveKeychainWrite = true
                            }
                        } else if !force || outgoing == nil || outgoing?.email.lowercased() != decodedLive.canonicalEmail {
                            // Foreign live credential: stash safely to unclaimed/ without corrupting outgoing backup.
                            let entry = try stashUnclaimedUnlocked(
                                raw: originalLive,
                                email: decodedLive.email,
                                fingerprint: decodedLive.refreshTokenFingerprint,
                                reason: "foreign-credential-on-switch"
                            )
                            stashedID = entry.id
                            warnings.append("Stashed foreign live credential (\(decodedLive.email)) to unclaimed/\(entry.id)")
                        }
                    } else {
                        let entry = try stashUnclaimedUnlocked(
                            raw: originalLive,
                            email: nil,
                            fingerprint: AntigravityCredentialPayload.sha256Hex(originalLive),
                            reason: "unparseable-credential-on-switch"
                        )
                        stashedID = entry.id
                        warnings.append("Stashed unparseable live credential to unclaimed/\(entry.id)")
                    }
                }

                // Write target credential to live Keychain unless self-switching with an already-matching live token.
                if !skipLiveKeychainWrite {
                    try await keychain.write(
                        service: liveKeychainService,
                        account: liveKeychainAccount,
                        value: targetPayload.encodedForKeychain()
                    )
                    wroteLiveKeychain = true
                }

                guard let confirmed = try await keychain.read(service: liveKeychainService, account: liveKeychainAccount) else {
                    throw AntigravityError.noLiveCredential
                }
                let actual = try AntigravityCredentialPayload.decode(raw: confirmed)
                guard actual.canonicalEmail == target.email.lowercased() else {
                    // Another login won the race. Never roll it back over the user's choice.
                    wroteLiveKeychain = false
                    throw AntigravityError.accountMismatch(expected: target.email, actual: actual.email)
                }

                // Commit updated active slot to accounts.json.
                state.activeAccountNumber = target.number
                try saveStateUnlocked(state)
            } catch {
                // Reverse-order rollback.
                if wroteLiveKeychain {
                    if let originalLive {
                        try? await keychain.write(service: liveKeychainService, account: liveKeychainAccount, value: originalLive)
                    } else {
                        try? await keychain.delete(service: liveKeychainService, account: liveKeychainAccount)
                    }
                }
                if let rb = outgoingBackupRollback {
                    if let prev = rb.previousValue {
                        try? await keychain.write(service: AntigravityLiveSlot.backupService, account: rb.account, value: prev)
                    } else {
                        try? await keychain.delete(service: AntigravityLiveSlot.backupService, account: rb.account)
                    }
                }
                throw error
            }

            let fromNum = outgoing?.number
            let fromEmail = outgoing?.email
            let ts = now()
            let logLine: String
            if let fromNum {
                logLine = "Switched from account \(fromNum) to \(target.number) (\(target.email))"
            } else {
                logLine = "Switched to account \(target.number) (\(target.email))"
            }
            appendLogUnlocked(level: "INFO", message: logLine)

            if recordHistory {
                let record = AntigravitySwitchRecord(
                    date: ts,
                    fromSlot: fromNum,
                    fromEmail: fromEmail,
                    toSlot: target.number,
                    toEmail: target.email,
                    trigger: trigger,
                    warnings: warnings
                )
                appendSwitchRecordUnlocked(record)
            }

            return AntigravitySwitchResult(
                fromSlot: fromNum,
                fromEmail: fromEmail,
                toSlot: target.number,
                toEmail: target.email,
                stashedUnclaimedID: stashedID,
                warnings: warnings
            )
        }
    }

    // MARK: - Keychain Drift Guard

    /// Compares live Keychain `id_token_email` against `activeAccountNumber`.
    /// Never overwrites the active slot's backup on drift; when `reassert` is true,
    /// stashes any unknown foreign live credential and re-writes the active slot's backup.
    /// `fresh` asks the Keychain even when its file is unchanged since the last answer.
    public func checkAndGuardKeychainDrift(reassert: Bool = false, fresh: Bool = false) async throws -> AntigravityDriftCheckResult {
        try await withFileLock {
            _ = try await recoverInterruptedProbeUnlocked()
            let state = try loadStateUnlocked()
            guard let activeNum = state.activeAccountNumber,
                  let active = state.accounts.first(where: { $0.number == activeNum }) else {
                lastLoggedDrift = nil
                return AntigravityDriftCheckResult(drifted: false)
            }

            func noDrift(_ email: String) -> AntigravityDriftCheckResult {
                lastLoggedDrift = nil
                return AntigravityDriftCheckResult(
                    drifted: false,
                    expectedSlot: active.number,
                    expectedEmail: active.email,
                    actualEmail: email,
                    reasserted: false
                )
            }
            let account = liveKeychainAccount
            let stamp = keychain.stamp
            if !fresh, let seen, seen.stamp == stamp, let live = seen.live,
               live.account == account, live.email.lowercased() == active.email.lowercased() {
                return noDrift(live.email)
            }

            let rawLive = try await keychain.read(service: liveKeychainService, account: account)
            let decodedLive = rawLive.flatMap { try? AntigravityCredentialPayload.decode(raw: $0) }
            if let decodedLive, decodedLive.canonicalEmail == active.email.lowercased() {
                remember(at: stamp) { $0.live = (account, decodedLive.email) }
                return noDrift(decodedLive.email)
            }

            // Drift detected!
            seen?.live = nil
            var stashedID: String?
            var reasserted = false

            if reassert {
                if let rawLive {
                    let isManagedOther = decodedLive.map { live in
                        state.accounts.contains { $0.email.lowercased() == live.canonicalEmail }
                    } ?? false
                    if !isManagedOther {
                        let entry = try stashUnclaimedUnlocked(
                            raw: rawLive,
                            email: decodedLive?.email,
                            fingerprint: decodedLive?.refreshTokenFingerprint ?? AntigravityCredentialPayload.sha256Hex(rawLive),
                            reason: "keychain-drift-reassert"
                        )
                        stashedID = entry.id
                    }
                }
                let backupKey = AntigravityLiveSlot.backupAccount(slot: active.number, email: active.email)
                if let backupRaw = try await keychain.read(service: AntigravityLiveSlot.backupService, account: backupKey) {
                    try await keychain.write(service: liveKeychainService, account: liveKeychainAccount, value: backupRaw)
                    reasserted = true
                    lastLoggedDrift = nil
                    appendLogUnlocked(
                        level: "WARNING",
                        message: "Keychain drift detected (found \(decodedLive?.email ?? "empty")); re-asserted slot \(active.number) (\(active.email))"
                    )
                }
            } else {
                let driftKey = "\(active.number):\(active.email.lowercased())->\(decodedLive?.canonicalEmail ?? "empty")"
                if lastLoggedDrift != driftKey {
                    lastLoggedDrift = driftKey
                    appendLogUnlocked(
                        level: "WARNING",
                        message: "Keychain drift detected: expected slot \(active.number) (\(active.email)), found \(decodedLive?.email ?? "empty")"
                    )
                }
            }

            return AntigravityDriftCheckResult(
                drifted: true,
                expectedSlot: active.number,
                expectedEmail: active.email,
                actualEmail: decodedLive?.email,
                reasserted: reasserted,
                stashedUnclaimedID: stashedID
            )
        }
    }

    // MARK: - Transactional Inactive-Slot Probe with Crash Journal

    /// Temporarily activates `slot` in the live Keychain under `.lock` with a crash-recovery
    /// `.probe-restore.json` journal, runs `operation()`, writes back any rotated token to
    /// `slot`'s backup, and always restores the original live Keychain before returning.
    public func probeWithJournal<T: Sendable>(
        slot: Int,
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        try await withFileLock {
            _ = try await recoverInterruptedProbeUnlocked()
            let state = try loadStateUnlocked()
            guard let target = state.accounts.first(where: { $0.number == slot }) else {
                throw AntigravityError.accountNotFound(slot)
            }
            let backupKey = AntigravityLiveSlot.backupAccount(slot: target.number, email: target.email)
            guard let targetRaw = try await keychain.read(service: AntigravityLiveSlot.backupService, account: backupKey) else {
                throw AntigravityError.missingBackupCredential(slot: slot)
            }

            let originalLive = try await keychain.read(service: liveKeychainService, account: liveKeychainAccount)

            // Write crash-recovery journal BEFORE mutating live Keychain.
            let journal = ProbeRestoreJournal(
                service: liveKeychainService,
                account: liveKeychainAccount,
                originalRawEncoded: originalLive,
                probingSlot: target.number,
                probingEmail: target.email,
                createdAt: now()
            )
            try AntigravityAtomicIO.writeJSON(journal, to: probeJournalURL)

            do {
                try await keychain.write(service: liveKeychainService, account: liveKeychainAccount, value: targetRaw)
            } catch {
                try? FileManager.default.removeItem(at: probeJournalURL)
                throw error
            }

            let result: Result<T, Error>
            do {
                let value = try await operation()
                result = .success(value)
            } catch {
                result = .failure(error)
            }

            // Capture any refreshed token back into target's backup if email matches.
            if let postProbeRaw = try? await keychain.read(service: liveKeychainService, account: liveKeychainAccount),
               postProbeRaw != targetRaw,
               let decodedPost = try? AntigravityCredentialPayload.decode(raw: postProbeRaw),
               decodedPost.canonicalEmail == target.email.lowercased()
            {
                let prevKey = AntigravityLiveSlot.previousBackupAccount(slot: target.number, email: target.email)
                try? await keychain.write(service: AntigravityLiveSlot.backupService, account: prevKey, value: targetRaw)
                try? await keychain.write(
                    service: AntigravityLiveSlot.backupService,
                    account: backupKey,
                    value: decodedPost.encodedForKeychain()
                )
            }

            // Always restore the original live Keychain and clear the journal.
            if let originalLive {
                try await keychain.write(service: liveKeychainService, account: liveKeychainAccount, value: originalLive)
            } else {
                try await keychain.delete(service: liveKeychainService, account: liveKeychainAccount)
            }
            try? FileManager.default.removeItem(at: probeJournalURL)

            return try result.get()
        }
    }

    // MARK: - Account CRUD

    public func remove(slot: Int) async throws {
        try await withFileLock {
            var state = try loadStateUnlocked()
            guard let idx = state.accounts.firstIndex(where: { $0.number == slot }) else {
                throw AntigravityError.accountNotFound(slot)
            }
            let acct = state.accounts.remove(at: idx)
            if state.activeAccountNumber == slot {
                state.activeAccountNumber = nil
            }
            let backupKey = AntigravityLiveSlot.backupAccount(slot: acct.number, email: acct.email)
            let prevKey = AntigravityLiveSlot.previousBackupAccount(slot: acct.number, email: acct.email)
            try? await keychain.delete(service: AntigravityLiveSlot.backupService, account: backupKey)
            try? await keychain.delete(service: AntigravityLiveSlot.backupService, account: prevKey)
            try saveStateUnlocked(state)
            appendLogUnlocked(level: "INFO", message: "Removed Antigravity slot \(slot) (\(acct.email))")
        }
    }

    public func setAlias(slot: Int, alias: String?) async throws {
        try await mutateAccount(slot: slot) { acct in
            let trimmed = alias?.trimmingCharacters(in: .whitespacesAndNewlines)
            acct.alias = (trimmed?.isEmpty == false) ? trimmed : nil
        }
    }

    public func setThreshold(slot: Int, pct: Double?) async throws {
        if let pct, !(50.0...99.9).contains(pct) {
            throw AntigravityError.invalidSetting(key: "threshold", reason: "Per-slot threshold must be between 50 and 99.9")
        }
        try await mutateAccount(slot: slot) { acct in
            acct.threshold = pct
        }
    }

    public func setPriority(slot: Int, tier: Int?) async throws {
        if let tier, tier < 0 {
            throw AntigravityError.invalidSetting(key: "priority", reason: "Priority tier must be >= 0")
        }
        try await mutateAccount(slot: slot) { acct in
            acct.priority = (tier ?? 0) > 0 ? tier : nil
        }
    }

    public func setDisabled(slot: Int, disabled: Bool) async throws {
        try await mutateAccount(slot: slot) { acct in
            acct.disabled = disabled
        }
    }

    public func swap(a: Int, b: Int) async throws {
        guard a >= 1, b >= 1 else {
            throw AntigravityError.invalidSlot("Slot numbers must be >= 1")
        }
        guard a != b else { return }
        try await withFileLock {
            var state = try loadStateUnlocked()
            guard let idxA = state.accounts.firstIndex(where: { $0.number == a }) else {
                throw AntigravityError.accountNotFound(a)
            }
            guard let idxB = state.accounts.firstIndex(where: { $0.number == b }) else {
                throw AntigravityError.accountNotFound(b)
            }

            let acctA = state.accounts[idxA]
            let acctB = state.accounts[idxB]

            let keyA = AntigravityLiveSlot.backupAccount(slot: a, email: acctA.email)
            let keyB = AntigravityLiveSlot.backupAccount(slot: b, email: acctB.email)
            let rawA = try await keychain.read(service: AntigravityLiveSlot.backupService, account: keyA)
            let rawB = try await keychain.read(service: AntigravityLiveSlot.backupService, account: keyB)

            let newKeyA = AntigravityLiveSlot.backupAccount(slot: b, email: acctA.email)
            let newKeyB = AntigravityLiveSlot.backupAccount(slot: a, email: acctB.email)

            if let rawA {
                try await keychain.write(service: AntigravityLiveSlot.backupService, account: newKeyA, value: rawA)
            }
            if let rawB {
                try await keychain.write(service: AntigravityLiveSlot.backupService, account: newKeyB, value: rawB)
            }
            if keyA != newKeyA && keyA != newKeyB {
                try? await keychain.delete(service: AntigravityLiveSlot.backupService, account: keyA)
            }
            if keyB != newKeyA && keyB != newKeyB {
                try? await keychain.delete(service: AntigravityLiveSlot.backupService, account: keyB)
            }

            state.accounts[idxA].number = b
            state.accounts[idxB].number = a
            if state.activeAccountNumber == a {
                state.activeAccountNumber = b
            } else if state.activeAccountNumber == b {
                state.activeAccountNumber = a
            }
            state.accounts.sort { $0.number < $1.number }
            try saveStateUnlocked(state)
        }
    }

    public func move(from: Int, to: Int) async throws {
        guard from >= 1, to >= 1 else {
            throw AntigravityError.invalidSlot("Slot numbers must be >= 1")
        }
        guard from != to else { return }

        let targetOccupied: Bool = try await withFileLock {
            let state = try loadStateUnlocked()
            guard state.accounts.contains(where: { $0.number == from }) else {
                throw AntigravityError.accountNotFound(from)
            }
            return state.accounts.contains(where: { $0.number == to })
        }

        if targetOccupied {
            try await swap(a: from, b: to)
            return
        }

        try await withFileLock {
            var state = try loadStateUnlocked()
            guard let idx = state.accounts.firstIndex(where: { $0.number == from }) else {
                throw AntigravityError.accountNotFound(from)
            }
            let acct = state.accounts[idx]
            let oldKey = AntigravityLiveSlot.backupAccount(slot: from, email: acct.email)
            let newKey = AntigravityLiveSlot.backupAccount(slot: to, email: acct.email)
            if let raw = try await keychain.read(service: AntigravityLiveSlot.backupService, account: oldKey) {
                try await keychain.write(service: AntigravityLiveSlot.backupService, account: newKey, value: raw)
                try? await keychain.delete(service: AntigravityLiveSlot.backupService, account: oldKey)
            }
            state.accounts[idx].number = to
            if state.activeAccountNumber == from {
                state.activeAccountNumber = to
            }
            state.accounts.sort { $0.number < $1.number }
            try saveStateUnlocked(state)
        }
    }

    // MARK: - Export / Import

    public func exportJSON(to url: URL) async throws {
        try await withFileLock {
            let state = try loadStateUnlocked()
            let settings = (try AntigravityAtomicIO.readJSON(AntigravitySettings.self, from: settingsURL)) ?? .defaults
            var entries: [AntigravityExportBundle.Entry] = []
            for acct in state.accounts {
                let backupKey = AntigravityLiveSlot.backupAccount(slot: acct.number, email: acct.email)
                let raw = try await keychain.read(service: AntigravityLiveSlot.backupService, account: backupKey)
                entries.append(AntigravityExportBundle.Entry(
                    number: acct.number,
                    email: acct.email,
                    tier: acct.tier,
                    alias: acct.alias,
                    disabled: acct.disabled,
                    threshold: acct.threshold,
                    priority: acct.priority,
                    addedAt: acct.addedAt,
                    credentialRaw: raw
                ))
            }
            let bundle = AntigravityExportBundle(
                schemaVersion: 1,
                exportedAt: now(),
                activeAccountNumber: state.activeAccountNumber,
                settings: settings,
                accounts: entries
            )
            try AntigravityAtomicIO.writeJSON(bundle, to: url)
        }
    }

    @discardableResult
    public func importJSON(from url: URL, overwrite: Bool = false) async throws -> Int {
        try await withFileLock {
            guard let bundle = try AntigravityAtomicIO.readJSON(AntigravityExportBundle.self, from: url) else {
                throw AntigravityError.ioFailed("Import file not found: \(url.path)")
            }
            var state = try loadStateUnlocked()
            var imported = 0

            for entry in bundle.accounts {
                let payload = try entry.credentialRaw.map { try AntigravityCredentialPayload.decode(raw: $0) }
                if let existingIdx = state.accounts.firstIndex(where: { $0.email.lowercased() == entry.email.lowercased() }) {
                    guard overwrite else { continue }
                    let slotNum = state.accounts[existingIdx].number
                    state.accounts[existingIdx].tier = entry.tier
                    state.accounts[existingIdx].alias = entry.alias
                    state.accounts[existingIdx].disabled = entry.disabled
                    state.accounts[existingIdx].threshold = entry.threshold
                    state.accounts[existingIdx].priority = entry.priority
                    state.accounts[existingIdx].loginExpiresAt = payload?.expiryDate
                    state.accounts[existingIdx].lastFingerprint = payload?.refreshTokenFingerprint
                    if let raw = payload?.encodedForKeychain() {
                        let key = AntigravityLiveSlot.backupAccount(slot: slotNum, email: entry.email)
                        try await keychain.write(service: AntigravityLiveSlot.backupService, account: key, value: raw)
                    }
                    imported += 1
                } else {
                    let desiredSlot = state.accounts.contains(where: { $0.number == entry.number })
                        ? nextAvailableSlot(in: state.accounts)
                        : max(1, entry.number)
                    state.accounts.append(StoredAccount(
                        number: desiredSlot,
                        email: entry.email,
                        tier: entry.tier,
                        alias: entry.alias,
                        disabled: entry.disabled,
                        threshold: entry.threshold,
                        priority: entry.priority,
                        addedAt: entry.addedAt,
                        loginExpiresAt: payload?.expiryDate,
                        lastFingerprint: payload?.refreshTokenFingerprint
                    ))
                    if let raw = payload?.encodedForKeychain() {
                        let key = AntigravityLiveSlot.backupAccount(slot: desiredSlot, email: entry.email)
                        try await keychain.write(service: AntigravityLiveSlot.backupService, account: key, value: raw)
                    }
                    imported += 1
                }
            }

            state.accounts.sort { $0.number < $1.number }
            if state.activeAccountNumber == nil {
                state.activeAccountNumber = bundle.activeAccountNumber
            }
            try saveStateUnlocked(state)
            if overwrite || !FileManager.default.fileExists(atPath: settingsURL.path) {
                try AntigravityAtomicIO.writeJSON(bundle.settings, to: settingsURL)
            }
            return imported
        }
    }

    // MARK: - Unclaimed & Purge

    public func unclaimedEntries() async throws -> [AntigravityUnclaimedEntry] {
        try await withFileLock {
            let manifest = try AntigravityAtomicIO.readJSON(UnclaimedManifest.self, from: unclaimedManifestURL)
            return manifest?.entries.sorted { $0.stashedAt > $1.stashedAt } ?? []
        }
    }

    public func purgeUnclaimed(id: String) async throws {
        try await withFileLock {
            var manifest = (try AntigravityAtomicIO.readJSON(UnclaimedManifest.self, from: unclaimedManifestURL))
                ?? UnclaimedManifest()
            if let idx = manifest.entries.firstIndex(where: { $0.id == id }) {
                let entry = manifest.entries.remove(at: idx)
                let fileURL = unclaimedDirectoryURL.appendingPathComponent(entry.fileName)
                try? FileManager.default.removeItem(at: fileURL)
                try AntigravityAtomicIO.writeJSON(manifest, to: unclaimedManifestURL)
            }
        }
    }

    /// Removes all JustSwap-managed Antigravity backups, accounts, settings, caches, and logs.
    /// Never touches the live `gemini` Keychain item.
    public func purgeAll() async throws {
        try await withFileLock {
            let state = (try? loadStateUnlocked()) ?? VaultState()
            if FileManager.default.fileExists(atPath: switchJournalURL.path) {
                try FileManager.default.removeItem(at: switchJournalURL)
            }
            for acct in state.accounts {
                let key = AntigravityLiveSlot.backupAccount(slot: acct.number, email: acct.email)
                let prevKey = AntigravityLiveSlot.previousBackupAccount(slot: acct.number, email: acct.email)
                try? await keychain.delete(service: AntigravityLiveSlot.backupService, account: key)
                try? await keychain.delete(service: AntigravityLiveSlot.backupService, account: prevKey)
            }
            let fm = FileManager.default
            for item in [
                accountsURL,
                settingsURL,
                probeJournalURL,
                unclaimedDirectoryURL,
                logURL,
                switchesURL,
                cacheDirectoryURL,
                autoswitchStateURL,
            ] + ["control-salt", "control-changes.json", "control-changes.json.unreadable", "typed-lines.json"].map({
                directory.appendingPathComponent($0)
            }) {
                try? fm.removeItem(at: item)
            }
        }
    }

    // MARK: - Logging & History

    public func appendLog(level: String = "INFO", message: String) async {
        try? await withFileLock {
            appendLogUnlocked(level: level, message: message)
        }
    }

    public func appendSwitchRecord(_ record: AntigravitySwitchRecord) async {
        try? await withFileLock {
            appendSwitchRecordUnlocked(record)
        }
    }

    public nonisolated func readLogLines(maxBytes: Int = 256 * 1024) -> [SwapLog.Line] {
        let text = SwapLog.tail(logURL, maxBytes: maxBytes)
        return SwapLog.lines(text)
    }

    public nonisolated func readSwitchHistory(limit: Int = 100) -> [AntigravitySwitchRecord] {
        guard let text = try? String(contentsOf: switchesURL, encoding: .utf8) else { return [] }
        let dec = AntigravityISO8601.makeDecoder()
        let records: [AntigravitySwitchRecord] = text
            .split(whereSeparator: \.isNewline)
            .compactMap { line in
                let data = Data(line.utf8)
                return try? dec.decode(AntigravitySwitchRecord.self, from: data)
            }
        return Array(records.sorted { $0.date > $1.date }.prefix(limit))
    }

    // MARK: - Private Helpers

    private func mutateAccount(slot: Int, _ body: (inout StoredAccount) -> Void) async throws {
        try await withFileLock {
            var state = try loadStateUnlocked()
            guard let idx = state.accounts.firstIndex(where: { $0.number == slot }) else {
                throw AntigravityError.accountNotFound(slot)
            }
            body(&state.accounts[idx])
            try saveStateUnlocked(state)
        }
    }

    private func loadStateUnlocked() throws -> VaultState {
        try AntigravityAtomicIO.readJSON(VaultState.self, from: accountsURL) ?? VaultState()
    }

    private func saveStateUnlocked(_ state: VaultState) throws {
        try AntigravityAtomicIO.writeJSON(state, to: accountsURL)
    }

    private func nextAvailableSlot(in accounts: [StoredAccount]) -> Int {
        let used = Set(accounts.map(\.number))
        var n = 1
        while used.contains(n) { n += 1 }
        return n
    }

    private func stashUnclaimedUnlocked(
        raw: String,
        email: String?,
        fingerprint: String?,
        reason: String
    ) throws -> AntigravityUnclaimedEntry {
        let id = UUID().uuidString.lowercased()
        let fileName = "\(id).cred"
        let fileURL = unclaimedDirectoryURL.appendingPathComponent(fileName)
        try AntigravityAtomicIO.writePrivate(Data(raw.utf8), to: fileURL)

        var manifest = (try AntigravityAtomicIO.readJSON(UnclaimedManifest.self, from: unclaimedManifestURL))
            ?? UnclaimedManifest()
        let entry = AntigravityUnclaimedEntry(
            id: id,
            email: email,
            fingerprint: fingerprint,
            reason: reason,
            stashedAt: now(),
            fileName: fileName
        )
        manifest.entries.append(entry)
        try AntigravityAtomicIO.writeJSON(manifest, to: unclaimedManifestURL)
        return entry
    }

    private func appendLogUnlocked(level: String, message: String) {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let stamp = f.string(from: now())
        try? AntigravityAtomicIO.appendLine("\(stamp) - \(level) - \(message)", to: logURL)
    }

    private func appendSwitchRecordUnlocked(_ record: AntigravitySwitchRecord) {
        guard let data = try? AntigravityISO8601.makeEncoder(pretty: false).encode(record),
              let line = String(data: data, encoding: .utf8) else { return }
        try? AntigravityAtomicIO.appendLine(line, to: switchesURL)
    }

    private func makeAccount(
        from stored: StoredAccount,
        activeNumber: Int?,
        hasStoredCredential: Bool
    ) -> AntigravityAccount {
        AntigravityAccount(
            number: stored.number,
            email: stored.email,
            tier: stored.tier,
            alias: stored.alias,
            disabled: stored.disabled,
            threshold: stored.threshold,
            priority: stored.priority,
            addedAt: stored.addedAt,
            active: stored.number == activeNumber,
            loginExpiresAt: stored.loginExpiresAt,
            hasStoredCredential: hasStoredCredential
        )
    }

    private func acquireInProcessLock() async {
        if !lockHeld {
            lockHeld = true
            return
        }
        await withCheckedContinuation { cont in
            lockWaiters.append(cont)
        }
    }

    private func releaseInProcessLock() {
        if !lockWaiters.isEmpty {
            let next = lockWaiters.removeFirst()
            next.resume()
        } else {
            lockHeld = false
        }
    }

    private func acquireLockFD(timeout: TimeInterval = 30.0) async throws -> Int32 {
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let fd = open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw AntigravityError.ioFailed("Could not open vault lock: \(String(cString: strerror(errno)))")
        }
        let deadline = Date().addingTimeInterval(timeout)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let errCode = errno
            if errCode == EINTR { continue }
            if errCode == EWOULDBLOCK || errCode == EAGAIN {
                if Date() >= deadline {
                    close(fd)
                    throw AntigravityError.ioFailed("Timed out waiting for vault lock")
                }
                do {
                    try await Task.sleep(for: .milliseconds(25))
                } catch {
                    close(fd)
                    throw error
                }
                continue
            }
            let err = String(cString: strerror(errCode))
            close(fd)
            throw AntigravityError.ioFailed("flock failed: \(err)")
        }
        return fd
    }

    private func withFileLock<T>(_ body: () async throws -> T) async throws -> T {
        await acquireInProcessLock()
        var fd: Int32 = -1
        defer {
            if fd >= 0 {
                flock(fd, LOCK_UN)
                close(fd)
            }
            releaseInProcessLock()
        }
        fd = try await acquireLockFD()
        return try await body()
    }
}
