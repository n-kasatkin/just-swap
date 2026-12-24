import Foundation
import Testing
@testable import JustSwapCore

private func makeTempDir(_ prefix: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func makeCredential(
    email: String,
    refresh: String,
    access: String = "acc",
    expiry: String = "2026-12-20T00:00:00Z"
) -> AntigravityCredentialPayload {
    AntigravityCredentialPayload(
        token: .init(accessToken: access, tokenType: "Bearer", refreshToken: refresh, expiry: expiry),
        authMethod: "oauth",
        unified: true,
        idTokenEmail: email
    )
}

private func makeCredentialJSON(
    email: String,
    refresh: String,
    access: String = "acc",
    expiry: String = "2026-12-20T00:00:00Z"
) throws -> Data {
    let payload = makeCredential(email: email, refresh: refresh, access: access, expiry: expiry)
    return try AntigravityVault.decodeBackupJSON(from: payload.encodedForKeychain())
}

@Suite("Antigravity vault & transactional safety")
struct AntigravityVaultTests {
    @Test func addAndSwitchPreservesRotatedToken() async throws {
        let dir = try makeTempDir("agy-vault-happy")
        defer { try? FileManager.default.removeItem(at: dir) }

        let keychain = InMemoryAntigravityKeychain()
        let vault = AntigravityVault(directory: dir, keychain: keychain, homeDirectory: dir)

        let cred1 = makeCredential(email: "one@example.com", refresh: "ref-1-v1")
        try await keychain.write(service: vault.liveKeychainService, account: vault.liveKeychainAccount, value: cred1.encodedForKeychain())
        let acct1 = try await vault.addCurrent()
        #expect(acct1.number == 1)
        #expect(acct1.email == "one@example.com")

        let cred2 = makeCredential(email: "two@example.com", refresh: "ref-2-v1")
        try await keychain.write(service: vault.liveKeychainService, account: vault.liveKeychainAccount, value: cred2.encodedForKeychain())
        let acct2 = try await vault.addCurrent()
        #expect(acct2.number == 2)

        // Simulate agy rotating slot 2's live token while active.
        let cred2Rotated = makeCredential(email: "two@example.com", refresh: "ref-2-rotated", access: "acc-new")
        try await keychain.write(service: vault.liveKeychainService, account: vault.liveKeychainAccount, value: cred2Rotated.encodedForKeychain())

        let result = try await vault.switchTo(slot: 1, trigger: "manual")
        #expect(result.fromSlot == 2)
        #expect(result.toSlot == 1)
        #expect(result.stashedUnclaimedID == nil)

        // Live Keychain now holds slot 1.
        let liveAfter = try #require(await vault.liveCredentialPayload())
        #expect(liveAfter.email == "one@example.com")

        // Outgoing slot 2 backup preserved the rotated token!
        let backup2 = try #require(await vault.backupPayload(for: 2))
        #expect(backup2.refreshTokenFingerprint == cred2Rotated.refreshTokenFingerprint)

        // Switch history recorded.
        let history = vault.readSwitchHistory()
        #expect(history.first?.fromSlot == 2)
        #expect(history.first?.toSlot == 1)
    }

    private func makeSwitchVault(in dir: URL) async throws -> AntigravityVault {
        let vault = AntigravityVault(directory: dir, keychain: InMemoryAntigravityKeychain(), homeDirectory: dir)
        for email in ["target@example.com", "source@example.com"] {
            let credential = makeCredential(email: email, refresh: "ref-\(email)")
            try await vault.keychain.write(
                service: vault.liveKeychainService, account: vault.liveKeychainAccount, value: credential.encodedForKeychain()
            )
            try await vault.addCurrent()
        }
        return vault
    }

    @Test func staleAutoswitchPreservesManualLogin() async throws {
        let dir = try makeTempDir("agy-stale")
        defer { try? FileManager.default.removeItem(at: dir) }
        let vault = try await makeSwitchVault(in: dir)
        let login = makeCredential(email: "target@example.com", refresh: "manual-login")
        try await vault.keychain.write(
            service: vault.liveKeychainService, account: vault.liveKeychainAccount, value: login.encodedForKeychain()
        )
        await #expect(throws: AntigravityError.self) {
            _ = try await vault.switchTo(slot: 1, expectedSourceEmail: "source@example.com")
        }
        try await vault.switchTo(slot: 1)
        #expect(try await vault.liveCredentialPayload()?.refreshTokenFingerprint == login.refreshTokenFingerprint)
        #expect(try await vault.loadState().activeAccountNumber == 1)
    }

    @Test func loginKeepsRotatedDefaultUntilSwitch() async throws {
        let dir = try makeTempDir("agy-login")
        defer { try? FileManager.default.removeItem(at: dir) }
        let vault = try await makeSwitchVault(in: dir)
        let source = makeCredential(email: "source@example.com", refresh: "rotated")
        let added = makeCredential(email: "added@example.com", refresh: "new")
        let service = vault.liveKeychainService
        let account = vault.liveKeychainAccount
        try await vault.keychain.write(service: service, account: account, value: source.encodedForKeychain())

        let captured = try await vault.captureLoggedInAccount(restorePrevious: true) {
            try await vault.keychain.write(service: service, account: account, value: added.encodedForKeychain())
        }
        #expect(!captured.active)
        #expect((try await vault.loadState()).activeAccountNumber == 2)
        #expect(try await vault.liveCredentialPayload()?.refreshTokenFingerprint == source.refreshTokenFingerprint)

        let switched = try await vault.switchTo(slot: captured.number, expectedEmail: captured.email)
        #expect(switched.fromSlot == 2)
        #expect(try await vault.liveCredentialPayload()?.canonicalEmail == added.canonicalEmail)
        #expect(try await vault.backupPayload(for: 2)?.refreshTokenFingerprint == source.refreshTokenFingerprint)
    }

    @Test func addCurrentCannotReplaceDefaultWhenItsBackupIsMissing() async throws {
        let dir = try makeTempDir("agy-add-no-backup")
        defer { try? FileManager.default.removeItem(at: dir) }
        let vault = try await makeSwitchVault(in: dir)
        let key = AntigravityLiveSlot.backupAccount(slot: 2, email: "source@example.com")
        try await vault.keychain.delete(service: AntigravityLiveSlot.backupService, account: key)
        let added = makeCredential(email: "added@example.com", refresh: "new")
        try await vault.keychain.write(
            service: vault.liveKeychainService, account: vault.liveKeychainAccount, value: added.encodedForKeychain()
        )

        await #expect(throws: AntigravityError.missingBackupCredential(slot: 2)) {
            try await vault.captureLoggedInAccount(restorePrevious: true)
        }
        #expect((try await vault.loadState()).activeAccountNumber == 2)
        #expect(try await vault.liveCredentialPayload()?.canonicalEmail == added.canonicalEmail)
    }

    @Test func interruptedSwitchCompletesAfterKeychainCommit() async throws {
        let dir = try makeTempDir("agy-switch-commit")
        defer { try? FileManager.default.removeItem(at: dir) }
        let vault = try await makeSwitchVault(in: dir)
        let initial = try await vault.loadState()
        let rotated = makeCredential(email: "source@example.com", refresh: "rotated")
        try await vault.keychain.write(
            service: vault.liveKeychainService, account: vault.liveKeychainAccount, value: rotated.encodedForKeychain()
        )
        try await vault.switchTo(slot: 1, recordHistory: false, expectedEmail: "target@example.com")
        // Simulate process death before the new accounts.json became visible.
        try AntigravityAtomicIO.writeJSON(initial, to: vault.accountsURL)

        let committed = try await vault.reconcileInterruptedSwitch(
            fromSlot: 2, fromEmail: "source@example.com", toSlot: 1, toEmail: "target@example.com"
        )
        #expect(committed)
        let state = try await vault.loadState()
        #expect(state.activeAccountNumber == 1)
        #expect(state.accounts.first { $0.number == 2 }?.lastFingerprint == rotated.refreshTokenFingerprint)
        let live = try await vault.liveCredentialPayload()
        #expect(live?.email == "target@example.com")
    }

    @Test func interruptedSwitchRejectsUnrelatedSignInWithSameEmail() async throws {
        let dir = try makeTempDir("agy-switch-drift")
        defer { try? FileManager.default.removeItem(at: dir) }
        let vault = try await makeSwitchVault(in: dir)
        let initial = try await vault.loadState()
        let other = makeCredential(email: "target@example.com", refresh: "external-login")
        try await vault.keychain.write(
            service: vault.liveKeychainService, account: vault.liveKeychainAccount, value: other.encodedForKeychain()
        )

        await #expect(throws: AntigravityError.self) {
            _ = try await vault.reconcileInterruptedSwitch(
                fromSlot: 2, fromEmail: "source@example.com", toSlot: 1, toEmail: "target@example.com"
            )
        }
        let state = try await vault.loadState()
        #expect(state == initial)
        let live = try await vault.liveCredentialPayload()
        #expect(live?.refreshTokenFingerprint == other.refreshTokenFingerprint)
    }

    @Test func switchRollsBackOnLiveKeychainWriteFailure() async throws {
        let dir = try makeTempDir("agy-vault-rollback")
        defer { try? FileManager.default.removeItem(at: dir) }

        let keychain = InMemoryAntigravityKeychain()
        let vault = AntigravityVault(directory: dir, keychain: keychain, homeDirectory: dir)

        let cred1 = makeCredential(email: "one@example.com", refresh: "ref-1-orig")
        try await keychain.write(service: vault.liveKeychainService, account: vault.liveKeychainAccount, value: cred1.encodedForKeychain())
        _ = try await vault.addCurrent()

        let cred2 = makeCredential(email: "two@example.com", refresh: "ref-2-orig")
        try await keychain.write(service: vault.liveKeychainService, account: vault.liveKeychainAccount, value: cred2.encodedForKeychain())
        _ = try await vault.addCurrent()

        // Mutate live cred2 slightly, then fail writes to the live service.
        let cred2Live = makeCredential(email: "two@example.com", refresh: "ref-2-live")
        try await keychain.write(service: vault.liveKeychainService, account: vault.liveKeychainAccount, value: cred2Live.encodedForKeychain())
        await keychain.setWriteFailure(
            service: vault.liveKeychainService,
            account: vault.liveKeychainAccount,
            error: .keychainLocked("simulated lock")
        )

        await #expect(throws: AntigravityError.self) {
            _ = try await vault.switchTo(slot: 1)
        }

        // State & outgoing backup must be rolled back intact.
        await keychain.setWriteFailure(error: nil)
        let state = try await vault.loadState()
        #expect(state.activeAccountNumber == 2)
        let backup2 = try #require(await vault.backupPayload(for: 2))
        #expect(backup2.refreshTokenFingerprint == cred2.refreshTokenFingerprint)
        let liveAfter = try #require(await vault.liveCredentialPayload())
        #expect(liveAfter.refreshTokenFingerprint == cred2Live.refreshTokenFingerprint)
    }

    @Test func foreignLiveCredentialStashedToUnclaimed() async throws {
        let dir = try makeTempDir("agy-vault-unclaimed")
        defer { try? FileManager.default.removeItem(at: dir) }

        let keychain = InMemoryAntigravityKeychain()
        let vault = AntigravityVault(directory: dir, keychain: keychain, homeDirectory: dir)

        let cred1 = makeCredential(email: "one@example.com", refresh: "ref-1")
        try await keychain.write(service: vault.liveKeychainService, account: vault.liveKeychainAccount, value: cred1.encodedForKeychain())
        _ = try await vault.addCurrent()

        let cred2 = makeCredential(email: "two@example.com", refresh: "ref-2")
        try await keychain.write(service: vault.liveKeychainService, account: vault.liveKeychainAccount, value: cred2.encodedForKeychain())
        _ = try await vault.addCurrent()

        // External tool replaced live Keychain with an unmanaged account.
        let stranger = makeCredential(email: "stranger@example.com", refresh: "ref-stranger")
        try await keychain.write(service: vault.liveKeychainService, account: vault.liveKeychainAccount, value: stranger.encodedForKeychain())

        let res = try await vault.switchTo(slot: 1)
        let stashedID = try #require(res.stashedUnclaimedID)
        let entries = try await vault.unclaimedEntries()
        #expect(entries.count == 1)
        #expect(entries[0].id == stashedID)
        #expect(entries[0].email == "stranger@example.com")

        // Outgoing slot 2 backup was NOT corrupted by stranger's token.
        let backup2 = try #require(await vault.backupPayload(for: 2))
        #expect(backup2.email == "two@example.com")
        #expect(backup2.refreshTokenFingerprint == cred2.refreshTokenFingerprint)

        // Unclaimed file has 0600 permissions.
        let fileURL = vault.unclaimedDirectoryURL.appendingPathComponent(entries[0].fileName)
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let perms = attrs[.posixPermissions] as? NSNumber
        #expect(perms?.intValue == 0o600)
    }

    @Test func crashRecoveryRestoresInterruptedProbeJournal() async throws {
        let dir = try makeTempDir("agy-vault-journal")
        defer { try? FileManager.default.removeItem(at: dir) }

        let keychain = InMemoryAntigravityKeychain()
        let vault = AntigravityVault(directory: dir, keychain: keychain, homeDirectory: dir)

        let cred1 = makeCredential(email: "active@example.com", refresh: "ref-active")
        let cred2 = makeCredential(email: "probed@example.com", refresh: "ref-probed")

        // Simulate crash mid-probe: live Keychain still holds probed slot 2, journal holds active slot 1.
        try await keychain.write(service: vault.liveKeychainService, account: vault.liveKeychainAccount, value: cred2.encodedForKeychain())
        let journal = AntigravityVault.ProbeRestoreJournal(
            service: vault.liveKeychainService,
            account: vault.liveKeychainAccount,
            originalRawEncoded: cred1.encodedForKeychain(),
            probingSlot: 2,
            probingEmail: "probed@example.com",
            createdAt: Date()
        )
        try AntigravityAtomicIO.writeJSON(journal, to: vault.probeJournalURL)

        let recovered = try await vault.recoverInterruptedProbeIfNeeded()
        #expect(recovered == true)
        #expect(!FileManager.default.fileExists(atPath: vault.probeJournalURL.path))

        let live = try #require(await vault.liveCredentialPayload())
        #expect(live.email == "active@example.com")
        #expect(live.refreshTokenFingerprint == cred1.refreshTokenFingerprint)
    }

    @Test func keychainDriftDetectedAndReasserted() async throws {
        let dir = try makeTempDir("agy-vault-drift")
        defer { try? FileManager.default.removeItem(at: dir) }

        let keychain = InMemoryAntigravityKeychain()
        let vault = AntigravityVault(directory: dir, keychain: keychain, homeDirectory: dir)

        let cred1 = makeCredential(email: "one@example.com", refresh: "ref-1")
        try await keychain.write(service: vault.liveKeychainService, account: vault.liveKeychainAccount, value: cred1.encodedForKeychain())
        _ = try await vault.addCurrent()

        let foreign = makeCredential(email: "other@example.com", refresh: "ref-other")
        try await keychain.write(service: vault.liveKeychainService, account: vault.liveKeychainAccount, value: foreign.encodedForKeychain())

        let detectOnly = try await vault.checkAndGuardKeychainDrift(reassert: false)
        #expect(detectOnly.drifted == true)
        #expect(detectOnly.expectedEmail == "one@example.com")
        #expect(detectOnly.actualEmail == "other@example.com")
        #expect(detectOnly.reasserted == false)

        let reasserted = try await vault.checkAndGuardKeychainDrift(reassert: true)
        #expect(reasserted.drifted == true)
        #expect(reasserted.reasserted == true)
        #expect(reasserted.stashedUnclaimedID != nil)

        let liveAfter = try #require(await vault.liveCredentialPayload())
        #expect(liveAfter.email == "one@example.com")
        // Backup stayed uncorrupted.
        let backup1 = try #require(await vault.backupPayload(for: 1))
        #expect(backup1.refreshTokenFingerprint == cred1.refreshTokenFingerprint)
    }

    @Test func selfSwitchPreservesFresherLiveToken() async throws {
        let dir = try makeTempDir("agy-vault-self-switch")
        defer { try? FileManager.default.removeItem(at: dir) }

        let keychain = InMemoryAntigravityKeychain()
        let vault = AntigravityVault(directory: dir, keychain: keychain, homeDirectory: dir)

        let credOriginal = makeCredential(email: "one@example.com", refresh: "ref-1-v1", access: "acc-v1")
        try await keychain.write(
            service: vault.liveKeychainService,
            account: vault.liveKeychainAccount,
            value: credOriginal.encodedForKeychain()
        )
        _ = try await vault.addCurrent()

        // Simulate agy rotating slot 1's live token while slot 1 remains active.
        let credRotated = makeCredential(email: "one@example.com", refresh: "ref-1-rotated", access: "acc-rotated")
        try await keychain.write(
            service: vault.liveKeychainService,
            account: vault.liveKeychainAccount,
            value: credRotated.encodedForKeychain()
        )

        let result = try await vault.switchTo(slot: 1, trigger: "manual")
        #expect(result.fromSlot == 1)
        #expect(result.toSlot == 1)
        #expect(result.stashedUnclaimedID == nil)

        // Live Keychain and backup must both hold the fresher rotated token, not the older backup.
        let liveAfter = try #require(await vault.liveCredentialPayload())
        #expect(liveAfter.token.accessToken == "acc-rotated")
        #expect(liveAfter.refreshTokenFingerprint == credRotated.refreshTokenFingerprint)

        let backupAfter = try #require(await vault.backupPayload(for: 1))
        #expect(backupAfter.token.accessToken == "acc-rotated")
        #expect(backupAfter.refreshTokenFingerprint == credRotated.refreshTokenFingerprint)
    }

    @Test func isolatedProbePassesEnvWritesTokenRefreshesAndCleansUp() async throws {
        let dir = try makeTempDir("agy-cli-isolated-ok")
        defer { try? FileManager.default.removeItem(at: dir) }

        let inputJSON = try makeCredentialJSON(email: "one@example.com", refresh: "ref-old", access: "acc-old")
        let refreshedJSON = try makeCredentialJSON(
            email: "one@example.com",
            refresh: "ref-new",
            access: "acc-new",
            expiry: "2026-12-22T00:00:00Z"
        )
        let refreshedPath = dir.appendingPathComponent("refreshed.json")
        try refreshedJSON.write(to: refreshedPath)

        let seenRootPath = dir.appendingPathComponent("seen-root.txt")
        let seenTokenPath = dir.appendingPathComponent("seen-token.json")
        let fakeAgy = dir.appendingPathComponent("fake-agy")
        let script = """
        #!/bin/sh
        set -eu
        [ "$1" = "usage" ] && [ "$2" = "--json" ]
        [ "$AGY_CLI_FORCE_FILE_TOKEN_STORAGE" = "1" ]
        [ "$SSH_CONNECTION" = "127.0.0.1 0 127.0.0.1 0" ]
        [ "$BROWSER" = "/usr/bin/false" ]
        [ -z "${ANTIGRAVITY_CONFIG_DIR:-}" ]
        case "$(command -v open)" in */nobrowser/open) ;; *) exit 90 ;; esac
        case "$(command -v xdg-open)" in */nobrowser/xdg-open) ;; *) exit 90 ;; esac
        if open https://example.com >/dev/null 2>&1; then exit 91; fi
        if xdg-open https://example.com >/dev/null 2>&1; then exit 92; fi
        TOKEN="$HOME/.gemini/antigravity-cli/antigravity-oauth-token"
        [ -f "$TOKEN" ]
        [ "$(stat -f %Lp "$TOKEN")" = "600" ]
        pwd > "\(seenRootPath.path)"
        cp "$TOKEN" "\(seenTokenPath.path)"
        cp "\(refreshedPath.path)" "$TOKEN"
        cat <<'EOF'
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.75}]}]}}}
        EOF
        """
        try Data(script.utf8).write(to: fakeAgy)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeAgy.path)

        let cli = AntigravityCLI(
            binaryURL: fakeAgy,
            environment: ["PATH": "/usr/bin:/bin", "ANTIGRAVITY_CONFIG_DIR": "/tmp/must-be-cleared"],
            homeDirectory: dir
        )
        let (usage, updated) = try await cli.fetchUsageIsolated(credentialJSON: inputJSON)

        #expect(usage.gemini.fiveHour?.usedPct == 25.0)
        let seenToken = try Data(contentsOf: seenTokenPath)
        #expect(seenToken == inputJSON)
        let updatedData = try #require(updated)
        let decodedUpdated = try AntigravityCredentialPayload.decode(raw: String(decoding: updatedData, as: UTF8.self))
        #expect(decodedUpdated.token.accessToken == "acc-new")
        #expect(decodedUpdated.token.refreshToken == "ref-new")

        let tempRoot = try String(contentsOf: seenRootPath, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(!tempRoot.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: tempRoot))
    }

    @Test func isolatedProbeFailsOnCliErrorAndCleansUpTempDir() async throws {
        let dir = try makeTempDir("agy-cli-isolated-fail")
        defer { try? FileManager.default.removeItem(at: dir) }

        let seenRootPath = dir.appendingPathComponent("seen-root.txt")
        let fakeAgy = dir.appendingPathComponent("fake-agy")
        let verifyURL = "https://accounts.google.com/v3/signin/identifier?flowName=Test"
        let script = """
        #!/bin/sh
        pwd > "\(seenRootPath.path)"
        echo "Verification required: \(verifyURL)" >&2
        exit 1
        """
        try Data(script.utf8).write(to: fakeAgy)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeAgy.path)

        let cli = AntigravityCLI(binaryURL: fakeAgy, environment: ["PATH": "/usr/bin:/bin"], homeDirectory: dir)
        let inputJSON = try makeCredentialJSON(email: "one@example.com", refresh: "ref-1")

        do {
            _ = try await cli.fetchUsageIsolated(credentialJSON: inputJSON)
            Issue.record("Expected cliFailed error")
        } catch AntigravityError.cliFailed(let status, let message) {
            #expect(status == 1)
            #expect(message == verifyURL)
        }

        let tempRoot = try String(contentsOf: seenRootPath, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(!tempRoot.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: tempRoot))
    }

    @Test func updateSlotBackupIfFresherPersistsRefreshedTokenWithoutTouchingLiveKeychain() async throws {
        let dir = try makeTempDir("agy-vault-backup-refresh")
        defer { try? FileManager.default.removeItem(at: dir) }

        let keychain = InMemoryAntigravityKeychain()
        let vault = AntigravityVault(directory: dir, keychain: keychain, homeDirectory: dir)

        let cred1 = makeCredential(email: "one@example.com", refresh: "ref-1-v1", access: "acc-1-v1", expiry: "2026-12-20T00:00:00Z")
        try await keychain.write(service: vault.liveKeychainService, account: vault.liveKeychainAccount, value: cred1.encodedForKeychain())
        _ = try await vault.addCurrent()

        let cred2 = makeCredential(email: "two@example.com", refresh: "ref-2-v1", access: "acc-2-v1", expiry: "2026-12-20T00:00:00Z")
        try await keychain.write(service: vault.liveKeychainService, account: vault.liveKeychainAccount, value: cred2.encodedForKeychain())
        _ = try await vault.addCurrent()

        let liveBefore = try await keychain.read(service: vault.liveKeychainService, account: vault.liveKeychainAccount)
        let backup1 = try await vault.readSlotBackupRaw(slot: 1)
        #expect(backup1.email == "one@example.com")
        #expect(backup1.fingerprint == cred1.refreshTokenFingerprint)

        let refreshedJSON = try makeCredentialJSON(
            email: "one@example.com",
            refresh: "ref-1-v2",
            access: "acc-1-v2",
            expiry: "2026-12-22T12:00:00Z"
        )
        try await vault.updateSlotBackupIfFresher(
            slot: 1,
            email: "one@example.com",
            updatedPayloadJSON: refreshedJSON,
            originalRaw: backup1.raw
        )

        // Live Keychain stayed completely untouched.
        let liveAfter = try await keychain.read(service: vault.liveKeychainService, account: vault.liveKeychainAccount)
        #expect(liveAfter == liveBefore)

        // Slot 1 backup updated with go-keyring-base64:, .prev preserved, accounts.json synced.
        let updatedBackup = try #require(await vault.backupPayload(for: 1))
        #expect(updatedBackup.rawEncoded.hasPrefix(AntigravityCredentialPayload.goKeyringPrefix))
        #expect(updatedBackup.token.accessToken == "acc-1-v2")
        #expect(updatedBackup.token.refreshToken == "ref-1-v2")

        let prevKey = AntigravityLiveSlot.previousBackupAccount(slot: 1, email: "one@example.com")
        let prevRaw = try await keychain.read(service: AntigravityLiveSlot.backupService, account: prevKey)
        #expect(prevRaw == backup1.raw)

        let state = try await vault.loadState()
        let stored1 = try #require(state.accounts.first { $0.number == 1 })
        #expect(stored1.lastFingerprint == updatedBackup.refreshTokenFingerprint)
        #expect(stored1.loginExpiresAt == AntigravityISO8601.parse("2026-12-22T12:00:00Z"))
    }

    @Test func updateSlotBackupIfFresherRejectsEmailMismatchAndSkipsStaleConcurrentWrite() async throws {
        let dir = try makeTempDir("agy-vault-backup-guards")
        defer { try? FileManager.default.removeItem(at: dir) }

        let keychain = InMemoryAntigravityKeychain()
        let vault = AntigravityVault(directory: dir, keychain: keychain, homeDirectory: dir)

        let cred1 = makeCredential(email: "one@example.com", refresh: "ref-1-v1", access: "acc-1-v1", expiry: "2026-12-20T00:00:00Z")
        try await keychain.write(service: vault.liveKeychainService, account: vault.liveKeychainAccount, value: cred1.encodedForKeychain())
        _ = try await vault.addCurrent()

        let original = try await vault.readSlotBackupRaw(slot: 1)

        // Email mismatch must throw and leave backup unchanged.
        let wrongEmailJSON = try makeCredentialJSON(email: "other@example.com", refresh: "ref-other", access: "acc-other")
        await #expect(throws: AntigravityError.accountMismatch(expected: "one@example.com", actual: "other@example.com")) {
            try await vault.updateSlotBackupIfFresher(
                slot: 1,
                email: "one@example.com",
                updatedPayloadJSON: wrongEmailJSON,
                originalRaw: original.raw
            )
        }

        // Concurrent re-auth replaces slot 1 with a new refresh token; stale probe write must not clobber it.
        let newerReauth = makeCredential(email: "one@example.com", refresh: "ref-1-reauth", access: "acc-reauth", expiry: "2026-12-25T00:00:00Z")
        let backupKey = AntigravityLiveSlot.backupAccount(slot: 1, email: "one@example.com")
        try await keychain.write(service: AntigravityLiveSlot.backupService, account: backupKey, value: newerReauth.encodedForKeychain())

        let staleProbeJSON = try makeCredentialJSON(email: "one@example.com", refresh: "ref-1-v1", access: "acc-stale", expiry: "2026-12-21T00:00:00Z")
        try await vault.updateSlotBackupIfFresher(
            slot: 1,
            email: "one@example.com",
            updatedPayloadJSON: staleProbeJSON,
            originalRaw: original.raw
        )

        let afterBackup = try #require(await vault.backupPayload(for: 1))
        #expect(afterBackup.token.refreshToken == "ref-1-reauth")
        #expect(afterBackup.token.accessToken == "acc-reauth")
    }

    @Test func refreshAllProbesInactiveAndDriftedSlotsWhileAgyIsRunningWithoutTouchingLiveKeychain() async throws {
        let dir = try makeTempDir("agy-usage-isolated-all")
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = AntigravityISO8601.parse("2026-12-16T12:00:00Z")!
        let keychain = InMemoryAntigravityKeychain()
        let vault = AntigravityVault(directory: dir, keychain: keychain, homeDirectory: dir, now: { now })

        let cred1 = makeCredential(email: "one@example.com", refresh: "ref-1", access: "acc-1")
        try await keychain.write(service: vault.liveKeychainService, account: vault.liveKeychainAccount, value: cred1.encodedForKeychain())
        _ = try await vault.addCurrent()

        let cred2 = makeCredential(email: "two@example.com", refresh: "ref-2", access: "acc-2")
        try await keychain.write(service: vault.liveKeychainService, account: vault.liveKeychainAccount, value: cred2.encodedForKeychain())
        _ = try await vault.addCurrent()
        _ = try await vault.switchTo(slot: 1)

        // Drift the live Keychain to an unmanaged account while an interactive agy session is running.
        let stranger = makeCredential(email: "stranger@example.com", refresh: "ref-stranger", access: "acc-stranger")
        let strangerRaw = stranger.encodedForKeychain()
        try await keychain.write(service: vault.liveKeychainService, account: vault.liveKeychainAccount, value: strangerRaw)

        let refreshedSlot2JSON = try makeCredentialJSON(
            email: "two@example.com",
            refresh: "ref-2",
            access: "acc-2-refreshed",
            expiry: "2026-12-23T00:00:00Z"
        )
        let cli = IsolatedMockCLI(runningPIDs: [4242]) { credentialJSON in
            let payload = try AntigravityCredentialPayload.decode(raw: String(decoding: credentialJSON, as: UTF8.self))
            let pct = payload.canonicalEmail == "one@example.com" ? 20.0 : 45.0
            let usage = AntigravityUsage(
                gemini: AntigravityPoolUsage(
                    fiveHour: AntigravityQuotaBucket(id: "gemini-5h", window: "5h", remainingFraction: 1.0 - pct / 100.0, resetAt: now.addingTimeInterval(3600))
                ),
                fetchedAt: now,
                source: "agy-cli"
            )
            let updated = payload.canonicalEmail == "two@example.com" ? refreshedSlot2JSON : nil
            return (usage, updated)
        }
        let service = AntigravityUsageService(vault: vault, cli: cli, now: { now })

        let roster = try await service.refreshAll(force: true)
        #expect(cli.isolatedEmails == ["one@example.com", "two@example.com"])
        #expect(cli.liveUsageCallCount == 0)

        let acct1 = try #require(roster.accounts.first { $0.number == 1 })
        let acct2 = try #require(roster.accounts.first { $0.number == 2 })
        #expect(abs((acct1.usage?.gemini.fiveHour?.usedPct ?? -1) - 20.0) < 0.001)
        #expect(abs((acct2.usage?.gemini.fiveHour?.usedPct ?? -1) - 45.0) < 0.001)
        #expect(acct1.usageError == nil)
        #expect(acct2.usageError == nil)

        // Live Keychain was never touched during isolated refresh.
        let liveAfter = try await keychain.read(service: vault.liveKeychainService, account: vault.liveKeychainAccount)
        #expect(liveAfter == strangerRaw)

        // Refreshed token for inactive slot 2 was persisted to its backup.
        let backup2 = try #require(await vault.backupPayload(for: 2))
        #expect(backup2.token.accessToken == "acc-2-refreshed")
    }

    @Test func verifyFlaggedInactiveSlotReprobesWhenDueOrForcedAndClearsOnSuccess() async throws {
        let dir = try makeTempDir("agy-usage-verify-reprobe")
        defer { try? FileManager.default.removeItem(at: dir) }

        final class ClockBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Date
            init(_ d: Date) { self.value = d }
            func now() -> Date { lock.lock(); defer { lock.unlock() }; return value }
            func advance(_ seconds: TimeInterval) { lock.lock(); value = value.addingTimeInterval(seconds); lock.unlock() }
        }

        let clock = ClockBox(AntigravityISO8601.parse("2026-12-16T12:00:00Z")!)
        let keychain = InMemoryAntigravityKeychain()
        let vault = AntigravityVault(directory: dir, keychain: keychain, homeDirectory: dir, now: { clock.now() })

        let cred1 = makeCredential(email: "one@example.com", refresh: "ref-1")
        try await keychain.write(service: vault.liveKeychainService, account: vault.liveKeychainAccount, value: cred1.encodedForKeychain())
        _ = try await vault.addCurrent()
        let cred2 = makeCredential(email: "two@example.com", refresh: "ref-2")
        try await keychain.write(service: vault.liveKeychainService, account: vault.liveKeychainAccount, value: cred2.encodedForKeychain())
        _ = try await vault.addCurrent()
        _ = try await vault.switchTo(slot: 1)

        let verifyURL = "https://accounts.google.com/v3/signin/challenge?id=abc"
        final class ModeBox: @unchecked Sendable {
            private let lock = NSLock()
            var requireVerify = true
            func get() -> Bool { lock.lock(); defer { lock.unlock() }; return requireVerify }
            func set(_ v: Bool) { lock.lock(); requireVerify = v; lock.unlock() }
        }
        let mode = ModeBox()

        let cli = IsolatedMockCLI(runningPIDs: [5555]) { _ in
            if mode.get() {
                throw AntigravityError.cliFailed(status: 1, message: verifyURL)
            }
            let now = clock.now()
            return (
                AntigravityUsage(
                    gemini: AntigravityPoolUsage(
                        fiveHour: AntigravityQuotaBucket(id: "gemini-5h", window: "5h", remainingFraction: 0.9, resetAt: now.addingTimeInterval(3600))
                    ),
                    fetchedAt: now,
                    source: "agy-cli"
                ),
                nil
            )
        }
        let service = AntigravityUsageService(vault: vault, cli: cli, now: { clock.now() })

        // First probe fails with verification URL while agy is running.
        await #expect(throws: AntigravityError.self) {
            _ = try await service.refreshSlot(2, force: true)
        }
        #expect(cli.isolatedEmails.count == 1)
        let afterFail = await service.store.entry(for: "two@example.com")
        #expect(afterFail.lastError == verifyURL)
        #expect(afterFail.quarantine == nil)
        #expect(afterFail.retryAt == clock.now().addingTimeInterval(120))

        // Before retryAt, non-forced refresh respects retryAt and does not re-probe.
        mode.set(false)
        clock.advance(30)
        _ = try await service.refreshSlot(2, force: false)
        #expect(cli.isolatedEmails.count == 1)

        // Once retryAt is due, non-forced refresh re-probes and clears the verification badge.
        clock.advance(100)
        let recovered = try await service.refreshSlot(2, force: false)
        #expect(cli.isolatedEmails.count == 2)
        #expect(recovered.usageError == nil)
        #expect(recovered.health(for: .gemini).verificationURL == nil)
        #expect(abs((recovered.usage?.gemini.fiveHour?.usedPct ?? -1) - 10.0) < 0.001)
    }

    @Test func macOSKeychainRetriesOnDuplicateItemExit45AndStderr25299() async throws {
        let calls = NSLockBox(0)
        let keychain = MacOSAntigravityKeychain(securityRunner: { _, _ in
            let n = calls.increment()
            if n == 1 {
                return ProcessResult(status: 45, stdout: Data(), stderr: Data("errSecDuplicateItem".utf8))
            }
            if n == 2 {
                return ProcessResult(
                    status: 0,
                    stdout: Data(),
                    stderr: Data("security: SecKeychainItemCreateFromContent (<default>): The specified item already exists in the keychain.".utf8)
                )
            }
            return ProcessResult(status: 0, stdout: Data(), stderr: Data())
        })
        try await keychain.write(service: "gemini", account: "antigravity", value: "go-keyring-base64:e30=")
        #expect(calls.value == 3)
    }

    @Test func anUnchangedKeychainIsAskedOnce() async throws {
        let dir = try makeTempDir("agy-vault-seen")
        defer { try? FileManager.default.removeItem(at: dir) }
        let keychain = CountingKeychain(file: dir.appendingPathComponent("keychain"))
        let service = try await twoAccounts(in: dir, keychain)
        _ = try await service.listAccounts()
        let asked = await keychain.asked
        _ = try await service.listAccounts()
        #expect(await keychain.asked == asked)
    }

    @Test func aSignInFromOutsideIsSeen() async throws {
        let dir = try makeTempDir("agy-vault-outside")
        defer { try? FileManager.default.removeItem(at: dir) }
        let keychain = CountingKeychain(file: dir.appendingPathComponent("keychain"))
        let service = try await twoAccounts(in: dir, keychain)
        #expect(try await service.listAccounts().driftedLiveEmail == nil)
        try await keychain.write(service: service.vault.liveKeychainService, account: service.vault.liveKeychainAccount,
                                 value: makeCredential(email: "two@example.com", refresh: "ref-2").encodedForKeychain())
        #expect(try await service.listAccounts().driftedLiveEmail == "two@example.com")
    }

    @Test func aSwitchKeepsASignInTheStampDoesNotShow() async throws {
        let dir = try makeTempDir("agy-vault-unseen")
        defer { try? FileManager.default.removeItem(at: dir) }
        let keychain = CountingKeychain(file: dir.appendingPathComponent("keychain"))
        let service = try await twoAccounts(in: dir, keychain)
        let vault = service.vault
        #expect(try await service.listAccounts().driftedLiveEmail == nil)
        await keychain.signIn(service: vault.liveKeychainService, account: vault.liveKeychainAccount,
                              value: makeCredential(email: "three@example.com", refresh: "ref-3").encodedForKeychain())
        #expect(try await vault.checkAndGuardKeychainDrift(fresh: true).drifted)
        #expect(try await service.listAccounts().driftedLiveEmail == "three@example.com")
        _ = try await vault.switchTo(slot: 2)
        #expect(try await vault.unclaimedEntries().map(\.email) == ["three@example.com"])
        #expect(try await vault.liveCredentialPayload()?.canonicalEmail == "two@example.com")
    }

    /// Two saved accounts, the first one active.
    private func twoAccounts(in dir: URL, _ keychain: CountingKeychain) async throws -> AntigravityUsageService {
        let vault = AntigravityVault(directory: dir, keychain: keychain, homeDirectory: dir)
        for name in ["one", "two"] {
            try await keychain.write(service: vault.liveKeychainService, account: vault.liveKeychainAccount,
                                     value: makeCredential(email: "\(name)@example.com", refresh: "ref-\(name)").encodedForKeychain())
            _ = try await vault.addCurrent()
        }
        _ = try await vault.switchTo(slot: 1)
        return AntigravityUsageService(vault: vault, cli: IsolatedMockCLI(runningPIDs: []) { _ in throw AntigravityError.noLiveCredential })
    }
}

/// Counts how often it is asked and, like the login Keychain, rewrites its file for every change.
private actor CountingKeychain: AntigravityKeychainStore {
    private let items = InMemoryAntigravityKeychain()
    private let file: URL
    private(set) var asked = 0

    init(file: URL) { self.file = file }

    nonisolated var stamp: FileStamp? { FileStamp(file.path) }

    func read(service: String, account: String) async throws -> String? {
        asked += 1
        return try await items.read(service: service, account: account)
    }

    func exists(service: String, account: String) async throws -> Bool {
        asked += 1
        return try await items.exists(service: service, account: account)
    }

    func write(service: String, account: String, value: String) async throws {
        try await items.write(service: service, account: account, value: value)
        try Data().write(to: file, options: .atomic)
    }

    func delete(service: String, account: String) async throws {
        try await items.delete(service: service, account: account)
        try Data().write(to: file, options: .atomic)
    }

    /// A sign-in that leaves the file as it is.
    func signIn(service: String, account: String, value: String) async {
        try? await items.write(service: service, account: account, value: value)
    }
}

private final class NSLockBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T
    init(_ value: T) { self.storage = value }
    var value: T { lock.lock(); defer { lock.unlock() }; return storage }
    func increment() -> Int where T == Int {
        lock.lock()
        defer { lock.unlock() }
        storage += 1
        return storage
    }
}

private final class IsolatedMockCLI: AntigravityCLIProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private let pids: [Int32]
    private let isolatedHandler: @Sendable (Data) async throws -> (AntigravityUsage, Data?)
    private var _isolatedEmails: [String] = []
    private var _liveUsageCallCount = 0

    init(
        runningPIDs: [Int32],
        isolatedHandler: @escaping @Sendable (Data) async throws -> (AntigravityUsage, Data?)
    ) {
        self.pids = runningPIDs
        self.isolatedHandler = isolatedHandler
    }

    var isolatedEmails: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _isolatedEmails
    }

    var liveUsageCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _liveUsageCallCount
    }

    func usageJSON() async throws -> AntigravityUsage {
        lock.withLock { _liveUsageCallCount += 1 }
        throw AntigravityError.cliFailed(status: 1, message: "unexpected live usageJSON call")
    }

    func fetchUsageIsolated(credentialJSON: Data) async throws -> (usage: AntigravityUsage, updatedCredentialJSON: Data?) {
        let email = (try? AntigravityCredentialPayload.decode(raw: String(decoding: credentialJSON, as: UTF8.self)))?.canonicalEmail ?? "unknown"
        lock.withLock { _isolatedEmails.append(email) }
        return try await isolatedHandler(credentialJSON)
    }

    func loginStatus() async throws -> String? { nil }
    func loginInteractive() async throws {}
    func startLoginNoBrowser() async throws -> AntigravityNoBrowserSession {
        AntigravityNoBrowserSession(authURL: nil, initialOutput: "", submitCode: { _ in "" }, cancel: {})
    }

    func runningAgyPIDs() -> [Int32] { pids }
}
