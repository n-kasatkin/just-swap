import Foundation
import os
import Testing
@testable import JustSwapCore

private final class SilentCLI: AntigravityCLIProtocol {
    func usageJSON() async throws -> AntigravityUsage { throw AntigravityError.cliNotFound("not run in tests") }
    func loginStatus() async throws -> String? { nil }
    func loginInteractive() async throws {}
    func startLoginNoBrowser() async throws -> AntigravityNoBrowserSession {
        AntigravityNoBrowserSession(authURL: nil, initialOutput: "", submitCode: { _ in "" }, cancel: {})
    }
    func runningAgyPIDs() -> [Int32] { [] }
}

private struct ControlHarness {
    let dir: URL
    let keychain = InMemoryAntigravityKeychain()
    let herdr = MockHerdrRestarter {}
    let vault: AntigravityVault
    let automatic = OSAllocatedUnfairLock(initialState: true)

    init() async throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agy-control-\(UUID().uuidString)", isDirectory: true)
        vault = AntigravityVault(directory: dir, keychain: keychain, homeDirectory: dir)
        for email in ["a@ex.com", "b@ex.com"] {
            let credential = AntigravityCredentialPayload(token: .init(accessToken: "access", refreshToken: email),
                                                          idTokenEmail: email)
            try await keychain.write(service: vault.liveKeychainService, account: vault.liveKeychainAccount,
                                     value: credential.encodedForKeychain())
            _ = try await vault.addCurrent()
        }
        _ = try await vault.switchTo(slot: 1, recordHistory: false)
        try await vault.setAlias(slot: 1, alias: "work@home")
        try await vault.setAlias(slot: 2, alias: "Studio")
    }

    /// As the app has it after a start.
    func control() async -> AntigravityControl {
        let cli = SilentCLI()
        let usageService = AntigravityUsageService(vault: vault, cli: cli)
        let coordinator = AntigravitySwitchCoordinator(vault: vault, cli: cli, herdrRestarter: herdr,
                                                       exitGraceInterval: .zero)
        let engine = AntigravityAutoSwitchEngine(vault: vault, usageService: usageService, cli: cli, herdrRestarter: herdr,
                                                 coordinator: coordinator, logWatchdog: .init(homeDirectory: dir))
        let control = AntigravityControl(
            app: "1.5.0", usageService: usageService, engine: engine, coordinator: coordinator,
            host: .init(automaticSwitching: { [automatic] in automatic.withLock { $0 } },
                        setAutomaticSwitching: { [automatic] on in automatic.withLock { $0 = on } },
                        show: {}, reload: {})
        )
        await coordinator.reconcileOnStartup()
        await control.load()
        return control
    }

    func ask(_ control: AntigravityControl, _ request: String) async throws -> [String: Any] {
        let answer = await control.answer(Data(request.utf8))
        return try #require(try JSONSerialization.jsonObject(with: answer) as? [String: Any])
    }

    func accountIDs(_ control: AntigravityControl) async throws -> [String] {
        let accounts = try await ask(control, #"{"v":1,"op":"state"}"#)["accounts"] as? [[String: Any]]
        return try #require(accounts).compactMap { $0["id"] as? String }
    }

    /// Asks for the switch and, under the same id, until it ends.
    func switchTo(_ account: String, id: UUID, _ control: AntigravityControl) async throws -> [String: Any] {
        for _ in 0..<500 {
            let answer = try await ask(control, #"{"v":1,"op":"switch","id":"\#(id)","account":"\#(account)"}"#)
            if answer["outcome"] as? String != "accepted" { return answer }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("The switch never ended")
        return [:]
    }

    func liveEmail() async throws -> String? { try await vault.liveCredentialPayload()?.canonicalEmail }

    func cleanup() { try? FileManager.default.removeItem(at: dir) }
}

@Suite("Antigravity control socket")
struct AntigravityControlTests {
    @Test func stateNamesNoEMail() async throws {
        let h = try await ControlHarness()
        defer { h.cleanup() }
        let conversation = UUID().uuidString.lowercased()
        await h.herdr.setInspection(.init(available: true, panes: [
            AntigravityHerdrPane(paneID: "p1", conversationID: conversation, status: "working", accountEmail: "a@ex.com")
        ]))
        await h.herdr.setPostResumeEmail("b@ex.com")
        let control = await h.control()
        let ids = try await h.accountIDs(control)
        _ = try await h.switchTo(ids[1], id: UUID(), control)

        let line = await control.answer(Data(#"{"v":1,"op":"state"}"#.utf8))
        #expect(!line.contains(UInt8(ascii: "@")))
        let state = try #require(try JSONSerialization.jsonObject(with: line) as? [String: Any])
        let accounts = try #require(state["accounts"] as? [[String: Any]])
        #expect(accounts.map { $0["name"] as? String } == ["Account 1", "Studio"])
        #expect(accounts.map { $0["active"] as? Bool } == [false, true])
        #expect((state["change"] as? [String: Any])?["phase"] as? String == "done")
        let session = try #require((state["sessions"] as? [[String: Any]])?.first)
        #expect(session["conversation"] as? String == conversation)
        #expect(session["account"] as? String == ids[1])
        #expect(session["state"] as? String == "moved")
    }

    @Test func repeatedIDSwitchesOnceAcrossRestart() async throws {
        let h = try await ControlHarness()
        defer { h.cleanup() }
        let control = await h.control()
        let ids = try await h.accountIDs(control)
        let first = UUID()
        #expect(try await h.switchTo(ids[1], id: first, control)["outcome"] as? String == "done")
        #expect(try await h.switchTo(ids[0], id: UUID(), control)["outcome"] as? String == "done")

        #expect(try await h.switchTo(ids[1], id: first, control)["outcome"] as? String == "done")
        #expect(try await h.switchTo(ids[1], id: first, await h.control())["outcome"] as? String == "done")
        #expect(try await h.liveEmail() == "a@ex.com")
        #expect(h.vault.readSwitchHistory().count == 2)
    }

    @Test func refusedSwitchLeavesTheActiveAccount() async throws {
        let h = try await ControlHarness()
        defer { h.cleanup() }
        let control = await h.control()
        let ids = try await h.accountIDs(control)
        try await h.keychain.delete(service: AntigravityLiveSlot.backupService,
                                    account: AntigravityLiveSlot.backupAccount(slot: 2, email: "b@ex.com"))
        #expect(try await h.switchTo(ids[1], id: UUID(), control)["refusal"] as? String == "noSignIn")
        #expect(try await h.liveEmail() == "a@ex.com")
    }

    @Test func rotationAndAutomaticSwitchingChange() async throws {
        let h = try await ControlHarness()
        defer { h.cleanup() }
        let control = await h.control()
        let ids = try await h.accountIDs(control)
        let rotation = try await h.ask(control, #"{"v":1,"op":"rotation","id":"\#(UUID())","account":"\#(ids[1])","on":false}"#)
        #expect(rotation["outcome"] as? String == "done")
        #expect(try await h.vault.loadState().accounts.map(\.disabled) == [false, true])
        let auto = try await h.ask(control, #"{"v":1,"op":"auto","id":"\#(UUID())","on":false}"#)
        #expect(auto["outcome"] as? String == "done")
        #expect(h.automatic.withLock { $0 } == false)
    }

    @Test func socketAnswersItsOwner() async throws {
        let url = Self.socketURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let socket = try AntigravityControlSocket(url: url) { Data("answer to ".utf8) + $0 }
        defer { socket.stop() }
        #expect(try await Self.exchange(url) == "answer to hello\n")
        let rights = try [url.deletingLastPathComponent(), url].map {
            try FileManager.default.attributesOfItem(atPath: $0.path)[.posixPermissions] as? Int
        }
        #expect(rights == [0o700, 0o600])
    }

    @Test func socketRefusesAnotherUser() async throws {
        let url = Self.socketURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let asked = OSAllocatedUnfairLock(initialState: false)
        let socket = try AntigravityControlSocket(url: url, owner: getuid() + 1) { line in
            asked.withLock { $0 = true }
            return line
        }
        defer { socket.stop() }
        #expect(try await Self.exchange(url) == "")
        #expect(asked.withLock { $0 } == false)
    }

    /// A socket's path holds at most 103 bytes.
    private static func socketURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("js-\(UUID().uuidString.prefix(8))/control.sock")
    }

    private static func exchange(_ url: URL) async throws -> String {
        let result = try await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/nc"), ["-U", url.path],
                                                 environment: [:], timeout: 10, stdin: "hello\n")
        return String(decoding: result.stdout, as: UTF8.self)
    }
}
