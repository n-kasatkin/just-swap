import Foundation
import Testing
@testable import JustSwapCore

private func makeTempDir(_ prefix: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func makeCredential(email: String, refresh: String, access: String = "acc") -> AntigravityCredentialPayload {
    AntigravityCredentialPayload(
        token: .init(accessToken: access, tokenType: "Bearer", refreshToken: refresh, expiry: "2026-12-20T00:00:00Z"),
        authMethod: "oauth",
        unified: true,
        idTokenEmail: email
    )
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
}
