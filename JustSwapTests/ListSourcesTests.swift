import Foundation
import Testing
@testable import JustSwapCore

@Suite("What the account list is read from")
struct ListSourcesTests {
    private final class Files {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sources-\(UUID().uuidString)", isDirectory: true)
        var sources: ListSources
        var list: ListPayload?

        init() throws {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            sources = ListSources(accounts: dir.appendingPathComponent("sequence.json").path,
                                  limits: dir.appendingPathComponent("usage.json").path,
                                  login: dir.appendingPathComponent("claude.json").path)
            list = try JSONDecoder().decode(ListPayload.self, from: fixture("list-no-fetch.json"))
            try write("sequence.json", "1")
            try write("usage.json", #"{"schemaVersion":2,"accounts":{}}"#)
            try signIn("account1@example.com")
            sources.coreReads()
        }

        deinit { try? FileManager.default.removeItem(at: dir) }

        func write(_ name: String, _ text: String) throws {
            try Data(text.utf8).write(to: dir.appendingPathComponent(name), options: .atomic)
        }

        func signIn(_ email: String) throws {
            try write("claude.json", #"{"oauthAccount":{"emailAddress":"\#(email)"},"note":"\#(UUID())"}"#)
        }

        /// The core's usage file with one reading for the account in `slot`.
        func writeLimits(slot: Int, email: String, organization: String, pct: Double, beingRead: Bool) throws {
            let until = beingRead ? Date().timeIntervalSince1970 + 90 : 0
            try write("usage.json", """
            {"schemaVersion":2,"accounts":{"\(slot)":{"email":"\(email)","organizationUuid":"\(organization)",
             "lastGood":{"five_hour":{"pct":\(pct),"resets_at":"2026-11-05T17:10:00+00:00"},"source":"headers"},
             "fetchedAt":1793871433,"lastAttemptAt":1793871433,"claimUntil":\(until)}}}
            """)
        }

        func update(shown: Bool) -> Bool { sources.update(&list, shown: shown) }
    }

    private let first = "00000000-0000-4000-8000-000000000001"

    @Test func aClosedWindowsListTakesNewLimitsWithoutTheCore() throws {
        let files = try Files()
        try files.writeLimits(slot: 1, email: "account1@example.com", organization: first, pct: 61, beingRead: true)
        #expect(!files.update(shown: false))
        try files.writeLimits(slot: 1, email: "account1@example.com", organization: first, pct: 62, beingRead: false)
        #expect(!files.update(shown: false))
        let row = try #require(files.list?.accounts.first)
        #expect(row.usage?.fiveHour?.pct == 62)
        #expect(row.usage?.fiveHour?.resetsAt == "2026-11-05T17:10:00+00:00")
        #expect(row.lastAttemptAt == Date(timeIntervalSince1970: 1_793_871_433))
        #expect(files.sources.coreIsBehind)

        // Another account's reading in the same slot stays out of the row.
        try files.writeLimits(slot: 1, email: "account1@example.com", organization: "other", pct: 5, beingRead: false)
        #expect(!files.update(shown: false))
        #expect(files.list?.accounts.first?.usage?.fiveHour?.pct == 62)
    }

    @Test func limitsItCannotReadAreAskedFromTheCore() throws {
        let files = try Files()
        try files.write("usage.json", #"{"schemaVersion":3}"#)
        #expect(files.update(shown: false))
    }

    @Test func eachChangeAsksTheCoreOnce() throws {
        let files = try Files()
        // One reading rewrites the file when it starts and when it ends.
        try files.writeLimits(slot: 1, email: "account1@example.com", organization: first, pct: 53, beingRead: true)
        #expect(!files.update(shown: true))
        try files.writeLimits(slot: 1, email: "account1@example.com", organization: first, pct: 62, beingRead: false)
        #expect(files.update(shown: true))
        files.sources.coreReads()
        #expect(!files.update(shown: true))

        // A switch changes the accounts and the login; Claude Code's other writes change neither.
        try files.write("sequence.json", "switched")
        try files.signIn("account2@example.com")
        #expect(files.update(shown: false))
        try files.signIn("account2@example.com")
        #expect(!files.update(shown: false))
    }
}
