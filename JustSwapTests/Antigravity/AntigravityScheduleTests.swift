import Foundation
import SQLite3
import Testing
@testable import JustSwapCore

@Suite("Antigravity schedules")
struct AntigravityScheduleTests {
    private let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let id = UUID().uuidString
    private var cli: URL { home.appendingPathComponent(".gemini/antigravity-cli") }

    private func metadata(_ json: String) -> String {
        var call: [UInt8] = [0x12, 8]
        call += "schedule".utf8
        call += [0x1A, UInt8(json.utf8.count)]
        call += json.utf8
        return ([0x22, UInt8(call.count)] + call).map { String(format: "%02x", $0) }.joined()
    }

    @Test("Only undelivered ticks survive a switch, and a later completed replacement prevents replay")
    func preservesRemainingWork() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        try createConversationDatabase(id, home: home)
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        try #require(sqlite3_open(cli.appendingPathComponent("conversations/\(id).db").path, &db) == SQLITE_OK)
        let cron = metadata(#"{"CronExpression":"*/5 * * * *","MaxIterations":3,"Prompt":"Check"}"#)
        let timer = metadata(#"{"DurationSeconds":120,"Prompt":"Check"}"#)
        // The task IDs are a and b. Both timestamps are 123 seconds since the epoch.
        let sql = """
        PRAGMA journal_mode=WAL;
        INSERT INTO steps VALUES
          (1,132,2,X'\(cron)',X'0A01614202087B',NULL),
          (2,132,2,X'\(timer)',X'0A01624202087B',NULL),
          (3,101,3,NULL,NULL,CAST('sender=a tick' AS BLOB)),
          (4,101,3,NULL,NULL,CAST('sender=aa tick' AS BLOB)),
          (5,132,2,NULL,X'01',NULL);
        """
        try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        let result = try AntigravitySchedule.inspect(cliDirectory: cli, conversationID: id)
        #expect(result.commands == ["\(id)/task-5"])
        #expect(result.schedules.count == 2)
        let first = try #require(result.schedules.first)
        #expect(first == AntigravitySchedule(
            conversationID: id, step: 1, startedAt: Date(timeIntervalSince1970: 123),
            cron: "*/5 * * * *", durationSeconds: nil, remainingIterations: 2, prompt: "Check", capturedThrough: 5
        ))
        #expect(result.schedules.last?.durationSeconds == 120)
        #expect(try !AntigravitySchedule.hasReplacement(for: first, cliDirectory: cli))

        let finish = """
        INSERT INTO steps VALUES (6,101,3,NULL,NULL,CAST('sender=b tick' AS BLOB));
        INSERT INTO steps VALUES (7,132,3,X'\(cron)',X'0A01634202087B',NULL);
        """
        try #require(sqlite3_exec(db, finish, nil, nil, nil) == SQLITE_OK)
        #expect(try AntigravitySchedule.inspect(cliDirectory: cli, conversationID: id).schedules.map(\.step) == [first.step])
        #expect(try AntigravitySchedule.hasReplacement(for: first, cliDirectory: cli))
    }

    @Test func unrelatedStepDoesNotBlockTimerHandoff() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        try createConversationDatabase(id, home: home)
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        try #require(sqlite3_open(cli.appendingPathComponent("conversations/\(id).db").path, &db) == SQLITE_OK)
        let timer = metadata(#"{"DurationSeconds":120,"Prompt":"Check"}"#)
        let sql = """
        INSERT INTO steps VALUES
          (1,132,2,X'\(timer)',X'0A01614202087B',NULL)
        """
        try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        let restarter = AntigravityHerdrRestarter(homeDirectory: home)
        var pane = AntigravityHerdrPane(paneID: "p1", conversationID: id)
        pane.schedules = restarter.backgroundWork(in: pane).schedules
        try #require(pane.schedules?.count == 1)
        try #require(sqlite3_exec(db, "INSERT INTO steps VALUES (2,101,3,NULL,NULL,NULL)", nil, nil, nil) == SQLITE_OK)
        #expect(restarter.backgroundWorkBlockReason(&pane, beforeStop: true) == nil)
    }

    @Test("An unknown background task status prevents interruption")
    func rejectsUnknownStatus() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        try createConversationDatabase(id, home: home)
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        try #require(sqlite3_open(cli.appendingPathComponent("conversations/\(id).db").path, &db) == SQLITE_OK)
        let sql = "INSERT INTO steps(status, task_details) VALUES (NULL, X'01')"
        try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        #expect(throws: CocoaError.self) {
            try AntigravitySchedule.inspect(cliDirectory: cli, conversationID: id)
        }
    }

    @Test("Missing conversation DB throws fileReadNoSuchFile, terminal or unknown statuses are skipped, and pending/waiting stay tracked")
    func missingDBAndNonRunningStatuses() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        do {
            _ = try AntigravitySchedule.inspect(cliDirectory: cli, conversationID: id)
            Issue.record("Expected CocoaError.fileReadNoSuchFile")
        } catch let error as CocoaError {
            #expect(error.code == .fileReadNoSuchFile)
        }

        try createConversationDatabase(id, home: home)
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        try #require(sqlite3_open(cli.appendingPathComponent("conversations/\(id).db").path, &db) == SQLITE_OK)
        let sql = "INSERT INTO steps(idx, status, task_details) VALUES (1,0,X'01'),(2,1,X'01'),(3,4,X'01'),(4,5,X'01'),(5,7,X'01'),(6,9,X'01'),(7,10,X'01'),(8,12,X'01'),(9,99,X'01')"
        try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        let result = try AntigravitySchedule.inspect(cliDirectory: cli, conversationID: id)
        #expect(result.schedules.isEmpty)
        #expect(result.commands == ["\(id)/task-2", "\(id)/task-6"])
    }
}
