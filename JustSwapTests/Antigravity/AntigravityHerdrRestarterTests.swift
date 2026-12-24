import Foundation
import os
import SQLite3
import Testing
@testable import JustSwapCore

func createConversationDatabase(_ id: String, home: URL) throws {
    let directory = home.appendingPathComponent(".gemini/antigravity-cli/conversations")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    try #require(sqlite3_open(directory.appendingPathComponent("\(id).db").path, &db) == SQLITE_OK)
    let sql = "CREATE TABLE steps(idx INTEGER PRIMARY KEY, step_type INTEGER, status INTEGER, metadata BLOB, task_details BLOB, step_payload BLOB)"
    try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
}

private let agyHelp = ProcessResult(status: 0, stdout: Data(), stderr: Data("--conversation   Resume by ID".utf8))

private let foregroundAgyProcess = ProcessResult(
    status: 0,
    stdout: Data(#"{"result":{"process_info":{"foreground_processes":[{"name":"agy","pid":77}]}}}"#.utf8),
    stderr: Data()
)

/// agy's screen: the end of the answer, the prompt box and the status lines under it.
private func agyScreen(_ status: String, answer: String = "  Done.", input: String = "") -> String {
    let rule = String(repeating: "─", count: 80)
    return "\(answer)\n\(rule)\n> \(input)\n\(rule)\n\(status)"
}

private final class HerdrListCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var listCallCount = 0

    func record(_ args: [String]) -> Int {
        lock.lock()
        defer { lock.unlock() }
        if args == ["agent", "list"] {
            listCallCount += 1
            return listCallCount
        }
        return listCallCount
    }
}

@Suite("Antigravity Herdr restarter")
struct AntigravityHerdrRestarterTests {
    @Test("A coordinated switch carries nested commands, including work started during shutdown")
    func capturesNestedBackgroundCommands() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let parent = UUID().uuidString
        let child = UUID().uuidString
        let nested = UUID().uuidString
        for id in [parent, child, nested] {
            try createConversationDatabase(id, home: home)
        }
        let cli = home.appendingPathComponent(".gemini/antigravity-cli")
        for (root, agent) in [(parent, child), (child, nested)] {
            let directory = cli.appendingPathComponent("brain/\(root)/.system_generated/subagents")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(#"{"conversationId":"\#(agent)"}"#.utf8).write(to: directory.appendingPathComponent("\(agent).json"))
        }

        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        try #require(sqlite3_open(cli.appendingPathComponent("conversations/\(nested).db").path, &db) == SQLITE_OK)
        let sql = "PRAGMA journal_mode=WAL; INSERT INTO steps(status, task_details) VALUES (1,NULL),(6,X'01'),(2,X'02')"
        try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        let restarter = AntigravityHerdrRestarter(homeDirectory: home)
        var pane = AntigravityHerdrPane(paneID: "p1", conversationID: parent)
        #expect(restarter.backgroundWorkBlockReason(&pane) != nil)
        let work = restarter.backgroundWork(in: pane)
        #expect(work.blockReason == nil)
        #expect(work.commands == ["\(nested)/task-3"])
        pane.interruptedCommands = work.commands
        #expect(restarter.backgroundWorkBlockReason(&pane, beforeStop: true) == nil)
        try #require(sqlite3_exec(db, "UPDATE steps SET status=3 WHERE status=2", nil, nil, nil) == SQLITE_OK)
        try #require(sqlite3_exec(db, "INSERT INTO steps(status, task_details) VALUES (2,X'03')", nil, nil, nil) == SQLITE_OK)
        #expect(restarter.backgroundWorkBlockReason(&pane) == nil)
        #expect(pane.interruptedCommands == ["\(nested)/task-3", "\(nested)/task-4"])
    }

    @Test("An unverifiable conversation leaves every session running even on emergency switches")
    func missingDatabaseBlocksEmergencySwitch() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let first = UUID().uuidString
        let missing = UUID().uuidString
        try createConversationDatabase(first, home: home)
        let running = OSAllocatedUnfairLock(initialState: true)
        let restarter = AntigravityHerdrRestarter(
            environment: ["AGY_PATH": "/bin/echo"],
            homeDirectory: home,
            binaryResolver: { URL(fileURLWithPath: "/tmp/herdr") },
            commandRunner: { _, args, _ in
                if args == ["--help"] { return agyHelp }
                if args.starts(with: ["pane", "process-info"]) { return foregroundAgyProcess }
                var output = "auto mode"
                if args == ["agent", "list"] {
                    output = running.withLock { $0 } ? """
                        {"result":{"agents":[
                            {"pane_id":"p1","agent":"agy","status":"idle","agent_session":{"value":"\(first)"}},
                            {"pane_id":"p2","agent":"agy","status":"working","agent_session":{"value":"\(missing)"}}
                        ]}}
                        """ : #"{"result":{"agents":[]}}"#
                } else if args.starts(with: ["pane", "send-keys"]) {
                    running.withLock { $0 = false }
                }
                return ProcessResult(status: 0, stdout: Data(output.utf8), stderr: Data())
            },
            sleepHandler: { _ in }
        )
        let inspection = await restarter.inspectAgyPanes()
        let result = await restarter.stopAgyPanes(inspection.panes, allowInterruptWorking: true)
        #expect(result.blockedPanes.contains { $0.pane.paneID == "p2" })
        let remaining = await restarter.inspectAgyPanes()
        #expect(remaining.panes.map(\.conversationID) == [first, missing])
    }

    @Test("Resumes only verified-idle agy panes with exact conversation ID and blocks busy or missing-ID panes")
    func resumesVerifiedIdleAndBlocksUnsafePanes() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        try createConversationDatabase("bf840ed8-be66-4b03-9240-2cd222cd2123f", home: home)
        let recorded = HerdrListCounter()
        let initialListJSON = """
        {
          "result": {
            "agents": [
              {
                "pane_id": "w1:p2",
                "agent": "agy",
                "cwd": "/Users/x/work/repo",
                "status": "idle",
                "agent_session": { "value": "bf840ed8-be66-4b03-9240-2cd222cd2123f" }
              },
              {
                "pane_id": "w1:p3",
                "agent": "claude",
                "cwd": "/Users/x/work/other",
                "status": "idle",
                "agent_session": { "value": "claude-sess-1" }
              },
              {
                "pane_id": "w2:p1",
                "agent": "agy",
                "cwd": "/Users/x/work/app",
                "status": "idle",
                "agent_session": { "value": "" }
              },
              {
                "pane_id": "w3:p1",
                "agent": "agy",
                "cwd": "/Users/x/work/busy",
                "status": "running",
                "agent_session": { "value": "busy-conv-id" }
              }
            ]
          }
        }
        """
        // Herdr can briefly keep a terminating process in the agent list.
        let postInterruptListJSON = """
        {
          "result": {
            "agents": [
              {
                "pane_id": "w1:p2",
                "agent": "agy",
                "status": "idle",
                "agent_session": { "value": "bf840ed8-be66-4b03-9240-2cd222cd2123f" }
              }
            ]
          }
        }
        """
        let emptyListJSON = #"{"result":{"agents":[]}}"#

        let restarter = AntigravityHerdrRestarter(
            environment: ["AGY_PATH": "/bin/echo"],
            homeDirectory: home,
            binaryResolver: { URL(fileURLWithPath: "/opt/homebrew/opt/herdr/bin/herdr") },
            commandRunner: { _, args, _ in
                if args == ["--help"] { return agyHelp }
                let listCount = recorded.record(args)
                if args == ["agent", "list"] {
                    let payload: String
                    switch listCount {
                    case 1, 2: payload = initialListJSON
                    case 3: payload = postInterruptListJSON
                    default: payload = emptyListJSON
                    }
                    return ProcessResult(status: 0, stdout: Data(payload.utf8), stderr: Data())
                }
                if args.starts(with: ["pane", "process-info"]) {
                    return foregroundAgyProcess
                }
                if args.starts(with: ["pane", "read"]) {
                    return ProcessResult(status: 0, stdout: Data(agyScreen("auto mode").utf8), stderr: Data())
                }
                return ProcessResult(status: 0, stdout: Data("{\"ok\":true}".utf8), stderr: Data())
            },
            sleepHandler: { _ in }
        )

        let result = await restarter.restartAgySessions()

        #expect(result.restartedCount == 1)
        #expect(result.restartedPanes.map(\.paneID) == ["w1:p2"])
        #expect(result.restartedPanes[0].conversationID == "bf840ed8-be66-4b03-9240-2cd222cd2123f")
        #expect(result.blockedPanes.map(\.pane.paneID) == ["w2:p1", "w3:p1"])
        #expect(result.warnings.count == 2)
        #expect(AntigravityHerdrRestarter.resumeArguments(conversationID: nil) == nil)
        #expect(AntigravityHerdrRestarter.resumeArguments(conversationID: "   ") == nil)
    }

    @Test("Gracefully no-ops when herdr is unavailable, not running, or has no agy panes")
    func gracefulNoOpWhenUnavailableOrEmpty() async {
        let missingBinary = AntigravityHerdrRestarter(
            binaryResolver: { nil },
            commandRunner: { _, _, _ in
                Issue.record("commandRunner should not be invoked when herdr binary is missing")
                return ProcessResult(status: 1, stdout: Data(), stderr: Data())
            },
            sleepHandler: { _ in }
        )
        let missingResult = await missingBinary.restartAgySessions()
        #expect(missingResult.restartedCount == 0)
        #expect(missingResult.warnings.isEmpty)

        let serverDown = AntigravityHerdrRestarter(
            binaryResolver: { URL(fileURLWithPath: "/opt/homebrew/bin/herdr") },
            commandRunner: { _, args, _ in
                #expect(args == ["agent", "list"])
                return ProcessResult(status: 1, stdout: Data(), stderr: Data("server not running".utf8))
            },
            sleepHandler: { _ in }
        )
        let downResult = await serverDown.restartAgySessions()
        #expect(downResult.restartedCount == 0)
        #expect(downResult.warnings.isEmpty)

        let noAgy = AntigravityHerdrRestarter(
            binaryResolver: { URL(fileURLWithPath: "/opt/homebrew/bin/herdr") },
            commandRunner: { _, args, _ in
                #expect(args == ["agent", "list"])
                let json = #"{"result":{"agents":[{"pane_id":"w1:p1","agent":"claude"}]}}"#
                return ProcessResult(status: 0, stdout: Data(json.utf8), stderr: Data())
            },
            sleepHandler: { _ in }
        )
        let noAgyResult = await noAgy.restartAgySessions()
        #expect(noAgyResult.restartedCount == 0)
        #expect(noAgyResult.warnings.isEmpty)
    }

    @Test("Streaming marks idle sessions as working while preserving blocked sessions and pending input")
    func parsesLiveAgentStatusValues() {
        let json = """
        {
          "result": {
            "agents": [
              {
                "pane_id": "w1:p1",
                "agent": "agy",
                "cwd": "/Users/x/work/done",
                "agent_status": "done",
                "agent_session": { "value": "conv-done-1" }
              },
              {
                "pane_id": "w1:p2",
                "agent": "agy",
                "cwd": "/Users/x/work/working",
                "agent_status": "idle",
                "streaming": true,
                "agent_session": { "value": "conv-working-2" }
              },
              {
                "pane_id": "w1:p3",
                "agent": "agy",
                "cwd": "/Users/x/work/blocked",
                "agent_status": "blocked",
                "streaming": true,
                "agent_session": { "value": "conv-blocked-3" }
              },
              {
                "pane_id": "w1:p4",
                "agent": "agy",
                "cwd": "/Users/x/work/unknown",
                "agent_status": "unknown",
                "agent_session": { "value": "conv-unknown-4" }
              },
              {
                "pane_id": "w1:p5",
                "agent": "agy",
                "cwd": "/Users/x/work/fallback",
                "agent_status": "",
                "status": "idle",
                "agent_session": { "value": "conv-fallback-5" }
              },
              {
                "pane_id": "w1:p6",
                "agent": "agy",
                "cwd": "/Users/x/work/pending",
                "agent_status": "done",
                "has_pending_input": true,
                "streaming": true,
                "agent_session": { "value": "conv-pending-6" }
              }
            ]
          }
        }
        """

        let panes = AntigravityHerdrRestarter.parseAgyPanes(from: Data(json.utf8))
        #expect(panes.count == 6)

        let donePane = panes.first { $0.paneID == "w1:p1" }
        #expect(donePane?.status == "done")
        #expect(donePane?.isVerifiedIdle == true)
        #expect(donePane?.blockReason == nil)

        let workingPane = panes.first { $0.paneID == "w1:p2" }
        #expect(workingPane?.status == "working")
        #expect(workingPane?.isVerifiedIdle == false)
        #expect(workingPane?.hasPendingInput == false)

        let blockedPane = panes.first { $0.paneID == "w1:p3" }
        #expect(blockedPane?.status == "blocked")
        #expect(blockedPane?.isVerifiedIdle == false)
        #expect(blockedPane?.blockReason == "Herdr pane w1:p3 is not verified idle (blocked)")

        let unknownPane = panes.first { $0.paneID == "w1:p4" }
        #expect(unknownPane?.status == "unknown")
        #expect(unknownPane?.isVerifiedIdle == false)
        #expect(unknownPane?.blockReason == "Herdr pane w1:p4 is not verified idle (unknown)")

        let fallbackPane = panes.first { $0.paneID == "w1:p5" }
        #expect(fallbackPane?.status == "idle")
        #expect(fallbackPane?.isVerifiedIdle == true)
        #expect(fallbackPane?.blockReason == nil)

        let pendingPane = panes.first { $0.paneID == "w1:p6" }
        #expect(pendingPane?.status == "done")
        #expect(pendingPane?.hasPendingInput == true)
        #expect(pendingPane?.isVerifiedIdle == false)
        #expect(pendingPane?.blockReason != nil)
    }

    @Test("Preserves execution mode from pane snapshot, blocks on approval prompt, and skips relaunch if agy does not exit")
    func preservesModeBlocksApprovalAndVerifiesExitBeforeRelaunch() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        for id in ["conv-auto-1", "conv-manual-4", "conv-stuck-9"] {
            try createConversationDatabase(id, home: home)
        }
        // 1. Snapshot parsing across all execution modes, ANSI escapes, JSON envelope,
        // bracketed badges, agy's own places, Unicode case-folding, and approval prompt.
        let autoSnap = AntigravityHerdrRestarter.parsePaneStatusSnapshot(
            agyScreen("\u{1B}[32mauto mode\u{1B}[0m · gemini-3-pro · \u{1B}[36maccount: alice.dev\u{1B}[0m (84% left)")
        )
        #expect(autoSnap.mode == "auto")
        #expect(autoSnap.modeFound == true)
        #expect(autoSnap.accountShortName == "alice.dev")
        #expect(autoSnap.approvalPending == false)

        let acceptSnap = AntigravityHerdrRestarter.parsePaneStatusSnapshot(agyScreen("accept edits · claude-opus · account: alice (50%)"))
        #expect(acceptSnap.mode == "accept-edits")
        #expect(acceptSnap.modeFound == true)
        #expect(acceptSnap.accountShortName == "alice")

        let planSnap = AntigravityHerdrRestarter.parsePaneStatusSnapshot(agyScreen("ExampleCity · plan [no sandbox] · account: alice.dev (80%)"))
        #expect(planSnap.mode == "plan")
        #expect(planSnap.modeFound == true)
        #expect(planSnap.accountShortName == "alice.dev")

        let autoNoSandboxSnap = AntigravityHerdrRestarter.parsePaneStatusSnapshot(agyScreen("auto mode [no sandbox]"))
        #expect(autoNoSandboxSnap.mode == "auto")
        #expect(autoNoSandboxSnap.modeFound == true)

        let proseSnap = AntigravityHerdrRestarter.parsePaneStatusSnapshot(agyScreen("use auto mode to run tests · gemini-3-pro"))
        #expect(proseSnap.mode == nil)
        #expect(proseSnap.modeFound == false)

        let bypassSnap = AntigravityHerdrRestarter.parsePaneStatusSnapshot(agyScreen("bypass! · gemini-3-pro"))
        #expect(bypassSnap.mode == "bypass")
        #expect(bypassSnap.modeFound == true)

        let manualSnap = AntigravityHerdrRestarter.parsePaneStatusSnapshot(agyScreen("manual review · gemini-3-pro", answer: "auto mode"))
        #expect(manualSnap.mode == nil)
        #expect(manualSnap.modeFound == true)

        let scrollbackNoiseSnap = AntigravityHerdrRestarter.parsePaneStatusSnapshot(
            "[Approval required] old prompt\nauto mode · account: stale\nline1\nline2\nline3\nline4\nline5\nline6"
        )
        #expect(scrollbackNoiseSnap.mode == nil)
        #expect(scrollbackNoiseSnap.modeFound == false)
        #expect(scrollbackNoiseSnap.approvalPending == false)
        #expect(scrollbackNoiseSnap.accountShortName == nil)

        let approvalSnap = AntigravityHerdrRestarter.parsePaneStatusSnapshot(
            agyScreen("[Approval required] Allow shell command?\nauto mode · account: bob (70%)")
        )
        #expect(approvalSnap.approvalPending == true)
        #expect(approvalSnap.mode == "auto")
        #expect(approvalSnap.modeFound == true)
        #expect(approvalSnap.accountShortName == "bob")

        let escapedScreen = agyScreen("auto mode · account: carol (90% left)").replacingOccurrences(of: "\n", with: "\\n")
        let jsonEnvelopeSnap = AntigravityHerdrRestarter.parsePaneStatusSnapshot(
            #"{"result":{"type":"pane_read","read":{"text":"\#(escapedScreen)"}}}"#
        )
        #expect(jsonEnvelopeSnap.mode == "auto")
        #expect(jsonEnvelopeSnap.modeFound == true)
        #expect(jsonEnvelopeSnap.accountShortName == "carol")

        #expect(AntigravityHerdrRestarter.resumeArguments(conversationID: "c1", executionMode: "auto") == ["--conversation=c1", "--mode", "auto"])
        #expect(AntigravityHerdrRestarter.resumeArguments(conversationID: "c1", executionMode: "accept-edits") == ["--conversation=c1", "--mode", "accept-edits"])
        #expect(AntigravityHerdrRestarter.resumeArguments(conversationID: "c1", executionMode: "plan") == ["--conversation=c1", "--mode", "plan"])
        #expect(AntigravityHerdrRestarter.resumeArguments(conversationID: "c1", executionMode: "bypass") == ["--conversation=c1", "--dangerously-skip-permissions"])

        // 2. resumeAgyPanes always captures a fresh pre-exit snapshot: preserves auto mode,
        // clears stale auto mode when toggled back to manual review, and blocks on fresh
        // [Approval required] even when executionMode was already set to "auto".
        let modeRecorder = HerdrListCounter()
        let modeRestarter = AntigravityHerdrRestarter(
            environment: ["AGY_PATH": "/bin/echo"],
            homeDirectory: home,
            binaryResolver: { URL(fileURLWithPath: "/opt/homebrew/opt/herdr/bin/herdr") },
            commandRunner: { _, args, _ in
                if args == ["--help"] { return agyHelp }
                let count = modeRecorder.record(args)
                if args == ["agent", "list"] {
                    if count <= 3 {
                        let live = """
                        {"result":{"agents":[
                          {"pane_id":"w1:p2","agent":"agy","status":"idle","agent_session":{"value":"conv-auto-1"}},
                          {"pane_id":"w1:p3","agent":"agy","status":"idle","agent_session":{"value":"conv-approval-2"}},
                          {"pane_id":"w1:p4","agent":"agy","status":"idle","agent_session":{"value":"conv-manual-4"}}
                        ]}}
                        """
                        return ProcessResult(status: 0, stdout: Data(live.utf8), stderr: Data())
                    }
                    return ProcessResult(status: 0, stdout: Data(#"{"result":{"agents":[]}}"#.utf8), stderr: Data())
                }
                if args.prefix(2) == ["pane", "read"] {
                    let paneID = args.last ?? ""
                    switch paneID {
                    case "w1:p2":
                        return ProcessResult(
                            status: 0,
                            stdout: Data(agyScreen("auto mode · gemini-3-pro · account: alice.dev (84% left)").utf8),
                            stderr: Data()
                        )
                    case "w1:p4":
                        return ProcessResult(
                            status: 0,
                            stdout: Data(agyScreen("manual review · gemini-3-pro · account: alice.dev (84% left)").utf8),
                            stderr: Data()
                        )
                    default:
                        return ProcessResult(
                            status: 0,
                            stdout: Data("[Approval required] Run tool?\nauto mode · account: alice.dev".utf8),
                            stderr: Data()
                        )
                    }
                }
                if args.starts(with: ["pane", "process-info"]) {
                    return foregroundAgyProcess
                }
                return ProcessResult(status: 0, stdout: Data("{\"ok\":true}".utf8), stderr: Data())
            },
            sleepHandler: { _ in }
        )

        let modeResult = await modeRestarter.resumeAgyPanes([
            AntigravityHerdrPane(paneID: "w1:p2", conversationID: "conv-auto-1", status: "done"),
            AntigravityHerdrPane(paneID: "w1:p3", conversationID: "conv-approval-2", status: "done", executionMode: "auto"),
            AntigravityHerdrPane(paneID: "w1:p4", conversationID: "conv-manual-4", status: "done", executionMode: "auto"),
        ])
        #expect(modeResult.restartedPanes.map(\.paneID) == ["w1:p2", "w1:p4"])
        #expect(modeResult.restartedPanes.first(where: { $0.paneID == "w1:p2" })?.executionMode == "auto")
        #expect(modeResult.restartedPanes.first(where: { $0.paneID == "w1:p4" })?.executionMode == nil)
        #expect(modeResult.blockedPanes.map(\.pane.paneID) == ["w1:p3"])

        // An agy process still present after exit attempts cannot be resumed.
        let stuckListJSON = #"{"result":{"agents":[{"pane_id":"w1:p9","agent":"agy","status":"idle","agent_session":{"value":"conv-stuck-9"}}]}}"#
        let stuckRestarter = AntigravityHerdrRestarter(
            environment: ["AGY_PATH": "/bin/echo"],
            homeDirectory: home,
            binaryResolver: { URL(fileURLWithPath: "/opt/homebrew/opt/herdr/bin/herdr") },
            commandRunner: { _, args, _ in
                if args == ["--help"] { return agyHelp }
                if args == ["agent", "list"] {
                    return ProcessResult(status: 0, stdout: Data(stuckListJSON.utf8), stderr: Data())
                }
                if args.starts(with: ["pane", "process-info"]) {
                    return foregroundAgyProcess
                }
                return ProcessResult(status: 0, stdout: Data("{\"ok\":true}".utf8), stderr: Data())
            },
            sleepHandler: { _ in },
            exitPollAttempts: 2
        )

        let stuckResult = await stuckRestarter.resumeAgyPanes([
            AntigravityHerdrPane(paneID: "w1:p9", conversationID: "conv-stuck-9", status: "idle", executionMode: "auto")
        ])
        #expect(stuckResult.restartedCount == 0)
        #expect(stuckResult.failedPanes.count == 1)
        #expect(stuckResult.failedPanes[0].reason.contains("did not exit cleanly"))
    }

    @Test("A session comes back in the mode its screen shows, or in manual review with a warning", arguments: [
        (agyScreen("manual review · gemini-3-pro"),
         ["--settings", #"{"agentMode":"","verbosity":"low"}"#], false),
        (agyScreen("gemini-3-pro · ~/work"),
         ["--settings", #"{"agentMode":"","verbosity":"low"}"#], true),
        (agyScreen("gemini-3-pro · ~/work", answer: "  Such a session shows\n  bypass!"),
         ["--settings", #"{"agentMode":"","verbosity":"low"}"#], true),
        (agyScreen("gemini-3-pro · ~/work", input: "Auto mode: edits & safe commands auto-approved (shift+tab to cycle)"),
         ["--mode", "auto", "--settings", #"{"verbosity":"low"}"#], false),
    ])
    func comesBackInTheModeOnScreen(screen: String, flags: [String], warned: Bool) async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        try createConversationDatabase("c1", home: home)
        let interrupted = OSAllocatedUnfairLock(initialState: false)
        let started = OSAllocatedUnfairLock(initialState: [String]())
        let restarter = AntigravityHerdrRestarter(
            environment: ["AGY_PATH": "/bin/echo"],
            homeDirectory: home,
            binaryResolver: { URL(fileURLWithPath: "/tmp/herdr") },
            commandRunner: { _, args, _ in
                var output = screen
                if args == ["--help"] { return agyHelp }
                if args == ["agent", "list"] {
                    output = interrupted.withLock { $0 } ? #"{"result":{"agents":[]}}"#
                        : #"{"result":{"agents":[{"pane_id":"p1","agent":"agy","cwd":"/nowhere","status":"idle","agent_session":{"value":"c1"}}]}}"#
                } else if args.starts(with: ["pane", "process-info"]) {
                    output = #"{"result":{"process_info":{"foreground_processes":[{"name":"agy","pid":77,"argv":["agy","--dangerously-skip-permissions","--settings","{\"agentMode\":\"\",\"verbosity\":\"low\"}"]}]}}}"#
                } else if args.starts(with: ["pane", "send-keys"]) {
                    interrupted.withLock { $0 = true }
                } else if args.starts(with: ["agent", "start"]) {
                    started.withLock { $0 = args }
                }
                return ProcessResult(status: 0, stdout: Data(output.utf8), stderr: Data())
            },
            sleepHandler: { _ in }
        )
        let result = await restarter.resumeAgyPanes([
            AntigravityHerdrPane(paneID: "p1", conversationID: "c1", status: "idle")
        ])
        #expect(Array(started.withLock { $0 }.suffix(flags.count + 1)) == ["--conversation=c1"] + flags)
        #expect(result.warnings.contains { $0.contains("p1") } == warned)
    }

    @Test("A manual review session started with a settings file stays open")
    func settingsFileKeepsManualReviewOpen() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        try createConversationDatabase("c1", home: home)
        let interrupted = OSAllocatedUnfairLock(initialState: false)
        let restarter = AntigravityHerdrRestarter(
            environment: ["AGY_PATH": "/bin/echo"],
            homeDirectory: home,
            binaryResolver: { URL(fileURLWithPath: "/tmp/herdr") },
            commandRunner: { _, args, _ in
                var output = agyScreen("manual review · gemini-3-pro")
                if args == ["--help"] { return agyHelp }
                if args == ["agent", "list"] {
                    output = interrupted.withLock { $0 } ? #"{"result":{"agents":[]}}"#
                        : #"{"result":{"agents":[{"pane_id":"p1","agent":"agy","cwd":"/nowhere","status":"idle","agent_session":{"value":"c1"}}]}}"#
                } else if args.starts(with: ["pane", "process-info"]) {
                    output = #"{"result":{"process_info":{"foreground_processes":[{"name":"agy","pid":77,"argv":["agy","--conversation","c1","--settings","own.json"]}]}}}"#
                } else if args.starts(with: ["pane", "send-keys"]) {
                    interrupted.withLock { $0 = true }
                }
                return ProcessResult(status: 0, stdout: Data(output.utf8), stderr: Data())
            },
            sleepHandler: { _ in }
        )
        let result = await restarter.stopAgyPanes(
            [AntigravityHerdrPane(paneID: "p1", conversationID: "c1", status: "idle")], allowInterruptWorking: true
        )
        #expect(result.blockedPanes.first?.reason.contains("settings") == true)
        #expect(interrupted.withLock { $0 } == false)
    }

    @Test("Preserves flags and recreates a missing tab when resuming")
    func preservesExtraFlagsAndRecreatesMissingTab() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        try createConversationDatabase("conv-work-5", home: home)
        let extracted = AntigravityHerdrRestarter.extractPreservedFlags(
            fromCommandLine: #"agy --conversation old-conv -r other --mode auto --dangerously-skip-permissions --model gemini-3-pro --effort=high --add-dir /tmp/one --add-dir "/tmp/two dir""#
        )
        #expect(extracted == ["--model", "gemini-3-pro", "--effort", "high", "--add-dir", "/tmp/one", "--add-dir", "/tmp/two dir"])

        let resumeArgs = AntigravityHerdrRestarter.resumeArguments(
            conversationID: "conv-new",
            executionMode: "auto",
            extraArgs: extracted + ["--resume", "ignored", "--mode", "plan"]
        )
        #expect(resumeArgs == [
            "--conversation=conv-new",
            "--mode", "auto",
            "--model", "gemini-3-pro",
            "--effort", "high",
            "--add-dir", "/tmp/one",
            "--add-dir", "/tmp/two dir",
        ])

        let log = HerdrListCounter()
        let initialWorkingJSON = #"{"result":{"agents":[{"pane_id":"w1:p5","agent":"agy","cwd":"/tmp/work","workspace_id":"ws-42","terminal_title_stripped":"my-tab","agent_status":"working","streaming":true,"agent_session":{"value":"conv-work-5"}}]}}"#
        let shiftedStatusJSON = #"{"result":{"agents":[{"pane_id":"w1:p5","agent":"agy","agent_status":"unknown","agent_session":{"value":"conv-work-5"}}]}}"#
        let emptyJSON = #"{"result":{"agents":[]}}"#
        let agyProcessInfoJSON = #"{"id":"cli:pane:process_info","result":{"process_info":{"foreground_process_group_id":1676,"foreground_processes":[{"argv":["/Users/x/.gemini/antigravity-cli/bin/agy","--conversation","conv-work-5","--model","gemini-3-pro","--effort","medium","--add-dir","/tmp/a","--add-dir","/tmp/b"],"argv0":"agy","cmdline":"agy --model gemini-3-pro","cwd":"/tmp/work","name":"agy","pid":1676}],"pane_id":"w1:p5","shell_pid":1550}},"type":"pane_process_info"}"#
        let paneNotFoundErr = #"{"error":{"code":"agent_pane_not_found","message":"agent target pane w1:p5 not found"}}"#
        let tabCreateJSON = #"{"result":{"root_pane":{"pane_id":"w1:p99"}}}"#

        let restarter = AntigravityHerdrRestarter(
            environment: ["AGY_PATH": "/bin/echo"],
            homeDirectory: home,
            binaryResolver: { URL(fileURLWithPath: "/opt/homebrew/opt/herdr/bin/herdr") },
            commandRunner: { _, args, _ in
                if args == ["--help"] { return agyHelp }
                let listCount = log.record(args)
                if args == ["agent", "list"] {
                    let payload = listCount <= 2 ? initialWorkingJSON : (listCount == 3 ? shiftedStatusJSON : emptyJSON)
                    return ProcessResult(status: 0, stdout: Data(payload.utf8), stderr: Data())
                }
                if args == ["pane", "process-info", "--pane", "w1:p5"] {
                    return ProcessResult(status: 0, stdout: Data(agyProcessInfoJSON.utf8), stderr: Data())
                }
                if args.prefix(2) == ["pane", "read"] {
                    return ProcessResult(status: 0, stdout: Data(agyScreen("auto mode · gemini-3-pro").utf8), stderr: Data())
                }
                if args.prefix(2) == ["agent", "start"] && args.contains("w1:p5") {
                    return ProcessResult(status: 1, stdout: Data(paneNotFoundErr.utf8), stderr: Data())
                }
                if args.prefix(2) == ["tab", "create"] {
                    return ProcessResult(status: 0, stdout: Data(tabCreateJSON.utf8), stderr: Data())
                }
                return ProcessResult(status: 0, stdout: Data("{\"ok\":true}".utf8), stderr: Data())
            },
            sleepHandler: { _ in }
        )

        let stopped = await restarter.stopAgyPanes(
            [AntigravityHerdrPane(paneID: "w1:p5", conversationID: "conv-work-5", status: "working")],
            allowInterruptWorking: true
        )
        let pane = try #require(stopped.restartedPanes.first)
        #expect(pane.extraArgs == ["--model", "gemini-3-pro", "--effort", "medium", "--add-dir", "/tmp/a", "--add-dir", "/tmp/b"])
        #expect(pane.workspaceID == "ws-42")
        #expect(pane.tabLabel == "my-tab")
        #expect(pane.cwd == "/tmp/work")

        let launched = await restarter.launchAgyPanes(stopped.restartedPanes)
        var recreated = pane
        recreated.paneID = "w1:p99"
        #expect(launched.restartedPanes == [recreated])
    }

    @Test("Failed launch in a replacement tab retains the new pane for recovery")
    func failedLaunchRetainsRecreatedPane() async {
        let restarter = AntigravityHerdrRestarter(
            environment: ["AGY_PATH": "/bin/echo"],
            binaryResolver: { URL(fileURLWithPath: "/opt/homebrew/bin/herdr") },
            commandRunner: { _, args, _ in
                if args == ["--help"] { return agyHelp }
                if args == ["agent", "list"] {
                    return ProcessResult(status: 0, stdout: Data(#"{"result":{"agents":[]}}"#.utf8), stderr: Data())
                }
                if args.prefix(2) == ["tab", "create"] {
                    let tab = #"{"result":{"root_pane":{"pane_id":"w1:p99"}}}"#
                    return ProcessResult(status: 0, stdout: Data(tab.utf8), stderr: Data())
                }
                let error = args.contains("w1:p5") ? "agent_pane_not_found" : "agent unavailable"
                return ProcessResult(status: 1, stdout: Data(), stderr: Data(error.utf8))
            },
            sleepHandler: { _ in }
        )
        let original = AntigravityHerdrPane(paneID: "w1:p5", conversationID: "conv-work-5", executionMode: "auto")
        let launch = await restarter.launchAgyPanes([original])
        var replacement = original
        replacement.paneID = "w1:p99"
        #expect(launch.failedPanes.map(\.pane) == [replacement])
    }

    @Test("Unknown agy help cannot authorize interruption of a running conversation")
    func blocksUnsupportedResume() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        try createConversationDatabase("original", home: home)
        let running = OSAllocatedUnfairLock(initialState: true)
        let restarter = AntigravityHerdrRestarter(
            environment: ["AGY_PATH": "/bin/echo"],
            homeDirectory: home,
            binaryResolver: { URL(fileURLWithPath: "/tmp/herdr") },
            commandRunner: { _, args, _ in
                var output = "auto mode"
                if args == ["--help"] {
                    output = "  --history   Read saved sessions. No --resume available."
                } else if args == ["agent", "list"] {
                    output = #"{"result":{"agents":[{"pane_id":"p1","agent":"agy","status":"working","agent_session":{"value":"original"}}]}}"#
                } else if args.starts(with: ["pane", "process-info"]) {
                    return foregroundAgyProcess
                } else if args.starts(with: ["pane", "send-keys"]) {
                    running.withLock { $0 = false }
                }
                return ProcessResult(status: 0, stdout: Data(output.utf8), stderr: Data())
            },
            sleepHandler: { _ in }
        )
        let pane = AntigravityHerdrPane(paneID: "p1", conversationID: "original", status: "working")
        #expect(await restarter.supportsExactResume() == false)
        let result = await restarter.stopAgyPanes([pane], allowInterruptWorking: true)
        #expect(result.blockedPanes.map(\.pane) == [pane])
        #expect(running.withLock { $0 })
    }

    @Test("An exact conversation survives the disappearance of its entire Herdr workspace")
    func restoresMissingWorkspace() async {
        let restarter = AntigravityHerdrRestarter(
            environment: ["AGY_PATH": "/bin/echo"],
            binaryResolver: { URL(fileURLWithPath: "/opt/homebrew/bin/herdr") },
            commandRunner: { _, args, _ in
                let data: String
                if args == ["--help"] {
                    data = "  --continue    Most recent\n  -r, --resume    Resume by ID"
                } else if args == ["agent", "list"] {
                    data = #"{"result":{"agents":[]}}"#
                } else if args.starts(with: ["agent", "start"]), args.contains("wG:p10") {
                    let error = #"{"error":{"code":"agent_pane_not_found","message":"agent target pane wG:p10 not found"}}"#
                    return ProcessResult(status: 1, stdout: Data(error.utf8), stderr: Data())
                } else if args.starts(with: ["tab", "create"]) {
                    let error = #"{"error":{"code":"workspace_not_found"}}"#
                    return ProcessResult(status: 1, stdout: Data(), stderr: Data(error.utf8))
                } else if args.starts(with: ["workspace", "create"]), args.contains("/tmp/work") {
                    data = #"{"result":{"root_pane":{"pane_id":"wH:p1"}}}"#
                } else if args.starts(with: ["agent", "start"]), args.contains("wH:p1"),
                          args.contains("--resume=original") {
                    data = "{}"
                } else {
                    return ProcessResult(status: 1, stdout: Data(), stderr: Data())
                }
                return ProcessResult(status: 0, stdout: Data(data.utf8), stderr: Data())
            },
            sleepHandler: { _ in }
        )
        let pane = AntigravityHerdrPane(paneID: "wG:p10", conversationID: "original", cwd: "/tmp/work", workspaceID: "wG")
        let result = await restarter.launchAgyPanes([pane])
        #expect(result.restartedPanes.map(\.paneID) == ["wH:p1"])
        #expect(result.restartedPanes.first?.conversationID == "original")
    }

    @Test("A manual restart or in-process conversation change leaves the new session running", arguments: [false, true])
    func protectsManualRestartBeforeInterrupt(sameProcess: Bool) async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        try createConversationDatabase("original", home: home)
        let pid = OSAllocatedUnfairLock(initialState: 77)
        let conversation = OSAllocatedUnfairLock(initialState: "original")
        var restarter = AntigravityHerdrRestarter(
            environment: ["AGY_PATH": "/bin/echo"],
            homeDirectory: home,
            binaryResolver: { URL(fileURLWithPath: "/opt/homebrew/bin/herdr") },
            commandRunner: { _, args, _ in
                if args == ["--help"] { return agyHelp }
                let data: String
                if args == ["agent", "list"] {
                    let id = conversation.withLock { $0 }
                    data = #"{"result":{"agents":[{"pane_id":"p1","agent":"agy","status":"working","agent_session":{"value":"\#(id)"}}]}}"#
                } else if args.starts(with: ["pane", "process-info"]) {
                    let current = pid.withLock { $0 }
                    data = #"{"result":{"process_info":{"foreground_processes":[{"name":"agy","pid":\#(current)}]}}}"#
                } else {
                    if args.starts(with: ["pane", "send-keys"]) { pid.withLock { $0 = 0 } }
                    data = "auto mode"
                }
                return ProcessResult(status: 0, stdout: Data(data.utf8), stderr: Data())
            },
            sleepHandler: { _ in }
        )
        restarter.processIdentity = { _ in .running(path: "/bin/agy", seconds: 100, microseconds: 1) }
        restarter.sendSignal = { _, _ in pid.withLock { $0 = 0 }; return true }
        let pane = AntigravityHerdrPane(paneID: "p1", conversationID: "original", pid: 77, status: "working")
        let result = await restarter.stopAgyPanes([pane], allowInterruptWorking: true, shouldEscalate: {
            if sameProcess {
                conversation.withLock { $0 = "replacement" }
            } else {
                pid.withLock { if $0 == 77 { $0 = 88 } }
            }
            return true
        })
        #expect(result.blockedPanes.map(\.pane.paneID) == ["p1"])
        #expect(pid.withLock { $0 } == (sameProcess ? 77 : 88))
    }

    @Test("A slow agy exit leaves the original shell available for resume")
    func resumesInOriginalPaneAfterSlowExit() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        try createConversationDatabase("slow", home: home)
        actor Terminal {
            var elapsed: Duration?
            var shellOpen = true

            func advance(_ duration: Duration) {
                if let elapsed { self.elapsed = elapsed + duration }
            }

            func run(_ args: [String]) -> ProcessResult {
                if args == ["--help"] { return agyHelp }
                let exited = (elapsed ?? .zero) >= .milliseconds(5240)
                let output: String
                if args == ["agent", "list"] {
                    output = exited
                        ? #"{"result":{"agents":[]}}"#
                        : #"{"result":{"agents":[{"pane_id":"p1","agent":"agy","status":"idle","agent_session":{"value":"slow"}}]}}"#
                } else if args.prefix(2) == ["pane", "process-info"] {
                    output = #"{"result":{"process_info":{"foreground_processes":[{"name":"agy","pid":77}]}}}"#
                } else if args.prefix(2) == ["agent", "start"] {
                    return ProcessResult(status: exited && shellOpen ? 0 : 1, stdout: Data(), stderr: Data())
                } else {
                    if args == ["pane", "send-keys", "p1", "ctrl+c"] { elapsed = .zero }
                    if args == ["pane", "send-keys", "p1", "ctrl+d"] { shellOpen = false }
                    output = "auto mode"
                }
                return ProcessResult(status: 0, stdout: Data(output.utf8), stderr: Data())
            }
        }

        let terminal = Terminal()
        let restarter = AntigravityHerdrRestarter(
            environment: ["AGY_PATH": "/bin/echo"],
            homeDirectory: home,
            binaryResolver: { URL(fileURLWithPath: "/opt/homebrew/bin/herdr") },
            commandRunner: { _, args, _ in await terminal.run(args) },
            sleepHandler: { await terminal.advance($0) }
        )
        let result = await restarter.resumeAgyPanes([
            AntigravityHerdrPane(paneID: "p1", conversationID: "slow", status: "idle")
        ])
        #expect(result.restartedPanes.map(\.paneID) == ["p1"])
        #expect(result.restartedPanes.first?.conversationID == "slow")
    }

    private func stopHungPane(reusePID: Bool) async throws -> AntigravityHerdrRestartResult {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        try createConversationDatabase("stuck", home: home)
        struct Session {
            var elapsed: Duration = .zero
            var terminatingSince: Duration?
            var exited = false
        }
        let session = OSAllocatedUnfairLock(initialState: Session())
        var restarter = AntigravityHerdrRestarter(
            environment: ["AGY_PATH": "/bin/echo"],
            homeDirectory: home,
            binaryResolver: { URL(fileURLWithPath: "/opt/homebrew/bin/herdr") },
            commandRunner: { _, args, _ in
                if args == ["--help"] { return agyHelp }
                if args.starts(with: ["pane", "process-info"]) { return foregroundAgyProcess }
                let output: String
                if args == ["agent", "list"] {
                    output = session.withLock { $0.exited }
                        ? #"{"result":{"agents":[]}}"#
                        : #"{"result":{"agents":[{"pane_id":"p1","agent":"agy","status":"idle","pid":77,"agent_session":{"value":"stuck"}}]}}"#
                } else {
                    output = "auto mode"
                }
                return ProcessResult(status: 0, stdout: Data(output.utf8), stderr: Data())
            },
            sleepHandler: { duration in session.withLock { $0.elapsed += duration } }
        )
        restarter.processIdentity = { pid in
            guard pid == 77 else { return .unknown }
            return session.withLock { state in
                if state.exited { return .exited }
                let replaced = reusePID && state.terminatingSince != nil
                return .running(path: "/bin/agy", seconds: 100, microseconds: replaced ? 2 : 1)
            }
        }
        restarter.sendSignal = { pid, signal in
            guard pid == 77 else { return false }
            return session.withLock { state in
                if signal == SIGTERM, state.elapsed >= .seconds(13) {
                    state.terminatingSince = state.elapsed
                    return true
                }
                guard signal == SIGKILL, let start = state.terminatingSince,
                      state.elapsed - start >= .seconds(7) else { return false }
                state.exited = true
                return true
            }
        }
        return await restarter.stopAgyPanes(
            [AntigravityHerdrPane(paneID: "p1", conversationID: "stuck", status: "idle")],
            allowInterruptWorking: false, shouldEscalate: { true }
        )
    }

    @Test("Smart switching can resume a hung session after both shutdown grace periods")
    func stopsHungSessionForSmartSwitch() async throws {
        let result = try await stopHungPane(reusePID: false)
        #expect(result.restartedPanes.map(\.conversationID) == ["stuck"])
        #expect(result.failedPanes.isEmpty)
    }

    @Test("A new agy process reusing the same PID after termination keeps the pane occupied")
    func protectsReusedPIDDuringSmartSwitch() async throws {
        let result = try await stopHungPane(reusePID: true)
        #expect(result.restartedPanes.isEmpty)
        #expect(result.failedPanes.map(\.pane.paneID) == ["p1"])
    }

    @Test("A shell or unknown foreground process blocks the switch before any session is interrupted")
    func blockedSwitchLeavesOtherSessionsRunning() async {
        actor Sessions {
            var running = true

            func run(_ args: [String]) -> ProcessResult {
                if args == ["--help"] { return agyHelp }
                let output: String
                if args == ["agent", "list"] {
                    output = running ? """
                        {"result":{"agents":[
                            {"pane_id":"p1","agent":"agy","status":"idle","agent_session":{"value":"one"}},
                            {"pane_id":"p2","agent":"agy","status":"idle","agent_session":{"value":"two"}},
                            {"pane_id":"p3","agent":"agy","status":"idle","pid":99,"agent_session":{"value":"three"}}
                        ]}}
                        """ : #"{"result":{"agents":[]}}"#
                } else if args.prefix(2) == ["pane", "process-info"] {
                    switch args.last {
                    case "p1": output = #"{"result":{"process_info":{"foreground_processes":[{"name":"agy","pid":77}]}}}"#
                    case "p2": output = #"{"result":{"process_info":{"foreground_processes":[{"name":"zsh","pid":88}]}}}"#
                    default: output = "{}"
                    }
                } else {
                    if args.prefix(2) == ["pane", "send-keys"] { running = false }
                    output = "auto mode"
                }
                return ProcessResult(status: 0, stdout: Data(output.utf8), stderr: Data())
            }
        }
        let sessions = Sessions()
        let restarter = AntigravityHerdrRestarter(
            environment: ["AGY_PATH": "/bin/echo"],
            binaryResolver: { URL(fileURLWithPath: "/opt/homebrew/bin/herdr") },
            commandRunner: { _, args, _ in await sessions.run(args) },
            sleepHandler: { _ in }
        )
        let result = await restarter.stopAgyPanes([
            AntigravityHerdrPane(paneID: "p1", conversationID: "one", status: "idle"),
            AntigravityHerdrPane(paneID: "p2", conversationID: "two", status: "idle"),
            AntigravityHerdrPane(paneID: "p3", conversationID: "three", status: "idle")
        ])
        #expect(result.restartedPanes.isEmpty)
        #expect(result.failedPanes.isEmpty)
        #expect(result.blockedPanes.map(\.pane.paneID) == ["p2", "p3"])
        let remaining = await restarter.inspectAgyPanes()
        #expect(remaining.panes.first?.conversationID == "one")
    }

    @Test("Preserves extended flags, ignores values of skipped flags and stops at --")
    func preservesExtendedFlags() {
        let extracted = AntigravityHerdrRestarter.extractPreservedFlags(
            fromArguments: [
                "agy", "--agent", "coder", "--project", "p1", "--sandbox", "--no-server",
                "--settings", "/tmp/s.json", "--disable-slash-commands",
                "-p", "--model injected --effort max",
                "--model", "gemini-3-pro", "--add-dir", "/tmp/d1",
                "--", "--effort", "low",
            ]
        )
        #expect(extracted == [
            "--model", "gemini-3-pro", "--agent", "coder", "--project", "p1",
            "--settings", "/tmp/s.json", "--add-dir", "/tmp/d1",
            "--sandbox", "--no-server", "--disable-slash-commands",
        ])
    }

    @Test("Snapshot details detect quota menus without matching benign statusline or inline prose")
    func snapshotQuotaMenuAndAccountParsing() {
        let quotaMenu = """
        Quota limit reached
        Upgrade to keep going
          ↑/↓ Navigate · enter Select · esc Close
        account: alice (Google AI Pro) · ctx 40%
        """
        let q = AntigravityHerdrRestarter.parsePaneSnapshotDetails(quotaMenu)
        #expect(q.quotaBlocked)
        #expect(q.accountShortName == "alice")

        let benign = """
        See account: decoy in the docs above
        auto mode · AI: Out of credits
        """
        let b = AntigravityHerdrRestarter.parsePaneSnapshotDetails(benign)
        #expect(!b.quotaBlocked)
        #expect(b.accountShortName == nil)
    }

    @Test("Stop updates pane status when session transitions from idle to working before ctrl+c")
    func stopCapturesLateWorkingTransition() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        try createConversationDatabase("conv-race", home: home)
        let listCalls = OSAllocatedUnfairLock(initialState: 0)
        let restarter = AntigravityHerdrRestarter(
            environment: ["AGY_PATH": "/bin/echo"],
            homeDirectory: home,
            binaryResolver: { URL(fileURLWithPath: "/opt/homebrew/bin/herdr") },
            commandRunner: { _, args, _ in
                if args == ["--help"] { return agyHelp }
                if args == ["agent", "list"] {
                    let count = listCalls.withLock { $0 += 1; return $0 }
                    let body: String
                    if count == 1 {
                        body = #"{"result":{"agents":[{"pane_id":"p1","agent":"agy","status":"idle","agent_session":{"value":"conv-race"}}]}}"#
                    } else if count == 2 {
                        body = #"{"result":{"agents":[{"pane_id":"p1","agent":"agy","status":"working","agent_session":{"value":"conv-race"}}]}}"#
                    } else {
                        body = #"{"result":{"agents":[]}}"#
                    }
                    return ProcessResult(status: 0, stdout: Data(body.utf8), stderr: Data())
                }
                if args == ["pane", "process-info", "--pane", "p1"] { return foregroundAgyProcess }
                return ProcessResult(status: 0, stdout: Data("auto mode".utf8), stderr: Data())
            },
            sleepHandler: { _ in }
        )
        let result = await restarter.stopAgyPanes(
            [AntigravityHerdrPane(paneID: "p1", conversationID: "conv-race", status: "idle")],
            allowInterruptWorking: true
        )
        #expect(result.restartedPanes.first?.status == "working")
    }

    @Test("Stop allows verified quota-menu panes and rejects drafts, approvals, or dismissed menus")
    func stopAllowsQuotaBlockedMenuAndRejectsDraftOrApproval() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        try createConversationDatabase("conv-q", home: home)

        // (a) Real quota-blocked menu pane is stopped through listAgyPanes -> snapshot -> stillOriginal.
        let listCalls = OSAllocatedUnfairLock(initialState: 0)
        let allowed = AntigravityHerdrRestarter(
            environment: ["AGY_PATH": "/bin/echo"],
            homeDirectory: home,
            binaryResolver: { URL(fileURLWithPath: "/opt/homebrew/bin/herdr") },
            commandRunner: { _, args, _ in
                if args == ["--help"] { return agyHelp }
                if args == ["agent", "list"] {
                    let count = listCalls.withLock { $0 += 1; return $0 }
                    let body = count <= 3
                        ? #"{"result":{"agents":[{"pane_id":"p1","agent":"agy","status":"blocked","has_pending_input":true,"agent_session":{"value":"conv-q"}}]}}"#
                        : #"{"result":{"agents":[]}}"#
                    return ProcessResult(status: 0, stdout: Data(body.utf8), stderr: Data())
                }
                if args == ["pane", "process-info", "--pane", "p1"] { return foregroundAgyProcess }
                if args.prefix(2) == ["pane", "read"] {
                    return ProcessResult(status: 0, stdout: Data("Quota limit reached\nUpgrade to keep going".utf8), stderr: Data())
                }
                return ProcessResult(status: 0, stdout: Data(), stderr: Data())
            },
            sleepHandler: { _ in }
        )
        let stopped = await allowed.stopAgyPanes(
            [AntigravityHerdrPane(paneID: "p1", conversationID: "conv-q", status: "blocked", hasPendingInput: true, isQuotaBlocked: true)],
            allowInterruptWorking: true
        )
        #expect(stopped.restartedPanes.map(\.paneID) == ["p1"])

        // (b) Dismissed quota menu (now non-quota pending input) must NOT receive ctrl+c.
        let readCalls = OSAllocatedUnfairLock(initialState: 0)
        let ctrlCSent = OSAllocatedUnfairLock(initialState: false)
        let dismissed = AntigravityHerdrRestarter(
            environment: ["AGY_PATH": "/bin/echo"],
            homeDirectory: home,
            binaryResolver: { URL(fileURLWithPath: "/opt/homebrew/bin/herdr") },
            commandRunner: { _, args, _ in
                if args == ["--help"] { return agyHelp }
                if args == ["agent", "list"] {
                    let body = #"{"result":{"agents":[{"pane_id":"p1","agent":"agy","status":"blocked","has_pending_input":true,"agent_session":{"value":"conv-q"}}]}}"#
                    return ProcessResult(status: 0, stdout: Data(body.utf8), stderr: Data())
                }
                if args == ["pane", "process-info", "--pane", "p1"] { return foregroundAgyProcess }
                if args.prefix(2) == ["pane", "read"] {
                    let count = readCalls.withLock { $0 += 1; return $0 }
                    let text = count == 1 ? "Quota limit reached\nUpgrade to keep going" : "Choose option 1 or 2"
                    return ProcessResult(status: 0, stdout: Data(text.utf8), stderr: Data())
                }
                if args.contains("ctrl+c") { ctrlCSent.withLock { $0 = true } }
                return ProcessResult(status: 0, stdout: Data(), stderr: Data())
            },
            sleepHandler: { _ in }
        )
        let rejectedDismissed = await dismissed.stopAgyPanes(
            [AntigravityHerdrPane(paneID: "p1", conversationID: "conv-q", status: "blocked", hasPendingInput: true, isQuotaBlocked: true)],
            allowInterruptWorking: true
        )
        #expect(rejectedDismissed.restartedPanes.isEmpty)
        #expect(!ctrlCSent.withLock { $0 })

        // (c) Idle draft and (d) [Approval required] must NOT be treated as quota-blocked.
        let draftOrApproval = AntigravityHerdrRestarter(
            environment: ["AGY_PATH": "/bin/echo"],
            homeDirectory: home,
            binaryResolver: { URL(fileURLWithPath: "/opt/homebrew/bin/herdr") },
            commandRunner: { _, args, _ in
                if args == ["--help"] { return agyHelp }
                if args == ["agent", "list"] {
                    let body = #"{"result":{"agents":[{"pane_id":"p1","agent":"agy","status":"idle","has_pending_input":true,"agent_session":{"value":"conv-q"}},{"pane_id":"p2","agent":"agy","status":"blocked","has_pending_input":true,"agent_session":{"value":"conv-q"}}]}}"#
                    return ProcessResult(status: 0, stdout: Data(body.utf8), stderr: Data())
                }
                if args.prefix(2) == ["pane", "read"] {
                    let text = args.last == "p2"
                        ? "[Approval required] Edit file containing Quota limit reached"
                        : "Quota limit reached\n> draft"
                    return ProcessResult(status: 0, stdout: Data(text.utf8), stderr: Data())
                }
                return ProcessResult(status: 0, stdout: Data(), stderr: Data())
            },
            sleepHandler: { _ in }
        )
        let inspected = await draftOrApproval.inspectAgyPanes()
        #expect(inspected.panes.allSatisfy { !$0.isQuotaBlocked })
    }

    @Test("submitPrompt classifies real herdr 0.9.5 retryable and post-delivery error codes")
    func submitPromptClassifiesRealHerdrRetryableAndPostDeliveryCodes() async throws {
        for code in ["agent_pane_busy", "agent_pane_unavailable", "agent_not_ready"] {
            let restarter = AntigravityHerdrRestarter(
                binaryResolver: { URL(fileURLWithPath: "/opt/homebrew/bin/herdr") },
                commandRunner: { _, _, _ in
                    ProcessResult(status: 1, stdout: Data(), stderr: Data(#"{"error":{"code":"\#(code)","message":"busy"}}"#.utf8))
                }
            )
            do {
                try await restarter.submitPrompt(paneID: "p1", text: "Continue")
                Issue.record("Expected retryable error for \(code)")
            } catch HerdrPromptError.retryable {
                // Expected.
            }
        }

        for code in ["agent_prompt_stalled", "agent_launch_pending", "server_unavailable"] {
            let nonRetryable = AntigravityHerdrRestarter(
                binaryResolver: { URL(fileURLWithPath: "/opt/homebrew/bin/herdr") },
                commandRunner: { _, _, _ in
                    ProcessResult(status: 1, stdout: Data(), stderr: Data(#"{"error":{"code":"\#(code)","message":"agent_pane_busy agent_blocked"}}"#.utf8))
                }
            )
            do {
                try await nonRetryable.submitPrompt(paneID: "p1", text: "Continue")
                Issue.record("Expected non-retryable error for \(code)")
            } catch HerdrPromptError.retryable {
                Issue.record("\(code) must not be retried")
            } catch HerdrPromptError.blocked {
                Issue.record("\(code) must not be classified as blocked")
            } catch AntigravityError.cliFailed {
                // Expected.
            }
        }

        // Pre-delivery spawn failures map to cliLaunch; timeouts stay non-retried.
        let launchFailure = AntigravityHerdrRestarter(
            binaryResolver: { URL(fileURLWithPath: "/opt/homebrew/bin/herdr") },
            commandRunner: { _, _, _ in throw CoreError.launch("spawn failed") }
        )
        do {
            try await launchFailure.submitPrompt(paneID: "p1", text: "Continue")
            Issue.record("Expected AntigravityError.cliLaunch")
        } catch AntigravityError.cliLaunch {
            // Expected.
        }

        let timeoutFailure = AntigravityHerdrRestarter(
            binaryResolver: { URL(fileURLWithPath: "/opt/homebrew/bin/herdr") },
            commandRunner: { _, _, _ in throw CoreError.timeout(seconds: 15) }
        )
        do {
            try await timeoutFailure.submitPrompt(paneID: "p1", text: "Continue")
            Issue.record("Expected CoreError.timeout")
        } catch CoreError.timeout {
            // Expected.
        }
    }

    @Test("Quota guard rejects drafts in idle/done/error states and non-quota prose/diff lines")
    func quotaGuardRejectsDraftsAndProseLines() async throws {
        let prose = """
        + Quota limit reached
        - account: decoy
        • account: bullet-decoy
        See docs: quota limit reached
        error: note about resource_exhausted port 4290
        error: discussing resource_exhausted in docs, status 429
        {"note":"saw resource_exhausted code 429"}
        see resource_exhausted: code 429
        """
        let snap = AntigravityHerdrRestarter.parsePaneSnapshotDetails(prose)
        #expect(!snap.quotaBlocked)
        #expect(snap.accountShortName == nil)

        let agy16Approval = AntigravityHerdrRestarter.parsePaneSnapshotDetails("⚠ Approval Required\n> Yes, grant permission for bash\nQuota limit reached")
        #expect(agy16Approval.approvalPending)

        let anchoredError = AntigravityHerdrRestarter.parsePaneSnapshotDetails("rpc error: RESOURCE_EXHAUSTED, code = 429")
        #expect(anchoredError.quotaBlocked)
        let apiError = AntigravityHerdrRestarter.parsePaneSnapshotDetails("api error: code = 429, status = RESOURCE_EXHAUSTED")
        #expect(apiError.quotaBlocked)

        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        try createConversationDatabase("conv-draft", home: home)
        let agentsJSON = #"{"result":{"agents":[{"pane_id":"p1","agent":"agy","status":"done","has_pending_input":true,"agent_session":{"value":"conv-draft"}},{"pane_id":"p2","agent":"agy","status":"waiting_for_input","has_pending_input":true,"agent_session":{"value":"conv-draft"}},{"pane_id":"p3","agent":"agy","status":"error","has_pending_input":true,"agent_session":{"value":"conv-draft"}},{"pane_id":"p4","agent":"agy","status":"working","has_pending_input":true,"agent_session":{"value":"conv-draft"}}]}}"#
        let ctrlCSent = OSAllocatedUnfairLock(initialState: false)
        let restarter = AntigravityHerdrRestarter(
            environment: ["AGY_PATH": "/bin/echo"],
            homeDirectory: home,
            binaryResolver: { URL(fileURLWithPath: "/opt/homebrew/bin/herdr") },
            commandRunner: { _, args, _ in
                if args == ["--help"] { return agyHelp }
                if args == ["agent", "list"] { return ProcessResult(status: 0, stdout: Data(agentsJSON.utf8), stderr: Data()) }
                if args.prefix(2) == ["pane", "read"] {
                    return ProcessResult(status: 0, stdout: Data("Quota limit reached\nUpgrade to keep going".utf8), stderr: Data())
                }
                if args.starts(with: ["pane", "process-info"]) { return foregroundAgyProcess }
                if args.contains("ctrl+c") { ctrlCSent.withLock { $0 = true } }
                return ProcessResult(status: 0, stdout: Data(), stderr: Data())
            },
            sleepHandler: { _ in }
        )
        let inspected = await restarter.inspectAgyPanes()
        #expect(inspected.panes.count == 4)
        #expect(inspected.panes.allSatisfy { !$0.isQuotaBlocked })

        // Even with a stale isQuotaBlocked flag, stopAgyPanes refuses panes with pending input/drafts.
        let stopped = await restarter.stopAgyPanes(
            [AntigravityHerdrPane(paneID: "p1", conversationID: "conv-draft", status: "done", hasPendingInput: true, isQuotaBlocked: true)],
            allowInterruptWorking: true
        )
        #expect(stopped.restartedPanes.isEmpty)
        #expect(!ctrlCSent.withLock { $0 })
    }

    @Test("SIGTERM escalation updates status to working, and the last look before the first key decides the mode")
    func sigtermUpdatesStatusAndLastLookDecidesMode() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        try createConversationDatabase("conv-sig", home: home)
        let signaled = OSAllocatedUnfairLock(initialState: false)
        let listCalls = OSAllocatedUnfairLock(initialState: 0)
        var restarter = AntigravityHerdrRestarter(
            environment: ["AGY_PATH": "/bin/echo"],
            homeDirectory: home,
            binaryResolver: { URL(fileURLWithPath: "/opt/homebrew/bin/herdr") },
            commandRunner: { _, args, _ in
                if args == ["--help"] { return agyHelp }
                if args == ["agent", "list"] {
                    let count = listCalls.withLock { $0 += 1; return $0 }
                    if signaled.withLock({ $0 }) {
                        return ProcessResult(status: 0, stdout: Data(#"{"result":{"agents":[]}}"#.utf8), stderr: Data())
                    }
                    // Transition idle -> working only at SIGTERM escalation (after initial + 2 ctrl+c checks + waitForExit poll).
                    let status = count >= 5 ? "working" : "idle"
                    let body = #"{"result":{"agents":[{"pane_id":"p1","agent":"agy","status":"\#(status)","agent_session":{"value":"conv-sig"}}]}}"#
                    return ProcessResult(status: 0, stdout: Data(body.utf8), stderr: Data())
                }
                if args.starts(with: ["pane", "process-info"]) {
                    let json = #"{"result":{"process_info":{"pane_id":"p1","foreground_processes":[{"pid":4242,"argv0":"agy","argv":["agy","--mode","plan"]}]}}}"#
                    return ProcessResult(status: 0, stdout: Data(json.utf8), stderr: Data())
                }
                if args.prefix(2) == ["pane", "read"] {
                    return ProcessResult(status: 0, stdout: Data("some output without mode badge".utf8), stderr: Data())
                }
                return ProcessResult(status: 0, stdout: Data(), stderr: Data())
            },
            sleepHandler: { _ in },
            exitPollAttempts: 1
        )
        restarter.processIdentity = { _ in
            signaled.withLock { $0 } ? .exited : .running(path: "/Users/x/.local/bin/agy", seconds: 1, microseconds: 1)
        }
        restarter.sendSignal = { _, _ in
            signaled.withLock { $0 = true }
            return true
        }
        let result = await restarter.stopAgyPanes(
            [AntigravityHerdrPane(paneID: "p1", conversationID: "conv-sig", status: "idle", executionMode: "auto")],
            allowInterruptWorking: true,
            shouldEscalate: { true }
        )
        #expect(result.restartedPanes.first?.status == "working")
        #expect(result.restartedPanes.first?.executionMode == nil)
        #expect(result.restartedPanes.first?.modeExplicitlyManual == false)

        // The user turns to manual review between the stop's first look and its first key.
        let manualReads = OSAllocatedUnfairLock(initialState: 0)
        let manualCalls = OSAllocatedUnfairLock(initialState: 0)
        var manualRestarter = AntigravityHerdrRestarter(
            environment: ["AGY_PATH": "/bin/echo"],
            homeDirectory: home,
            binaryResolver: { URL(fileURLWithPath: "/opt/homebrew/bin/herdr") },
            commandRunner: { _, args, _ in
                if args == ["--help"] { return agyHelp }
                if args == ["agent", "list"] {
                    let count = manualCalls.withLock { $0 += 1; return $0 }
                    let body = count <= 4
                        ? #"{"result":{"agents":[{"pane_id":"p1","agent":"agy","status":"idle","agent_session":{"value":"conv-sig"}}]}}"#
                        : #"{"result":{"agents":[]}}"#
                    return ProcessResult(status: 0, stdout: Data(body.utf8), stderr: Data())
                }
                if args.starts(with: ["pane", "process-info"]) {
                    let json = #"{"result":{"process_info":{"pane_id":"p1","foreground_processes":[{"pid":4243,"argv0":"agy","argv":["agy","--dangerously-skip-permissions"]}]}}}"#
                    return ProcessResult(status: 0, stdout: Data(json.utf8), stderr: Data())
                }
                if args.prefix(2) == ["pane", "read"] {
                    let count = manualReads.withLock { $0 += 1; return $0 }
                    let text = agyScreen(count <= 2 ? "auto mode · gemini-3-pro" : "manual review · gemini-3-pro")
                    return ProcessResult(status: 0, stdout: Data(text.utf8), stderr: Data())
                }
                return ProcessResult(status: 0, stdout: Data(), stderr: Data())
            },
            sleepHandler: { _ in },
            exitPollAttempts: 1
        )
        manualRestarter.processIdentity = { _ in .running(path: "/Users/x/.local/bin/agy", seconds: 1, microseconds: 1) }
        let inspectedManual = await manualRestarter.inspectAgyPanes()
        #expect(inspectedManual.panes.first?.executionMode == "auto")
        let stoppedManual = await manualRestarter.stopAgyPanes(inspectedManual.panes, allowInterruptWorking: true)
        #expect(stoppedManual.restartedPanes.first?.executionMode == nil)
        #expect(stoppedManual.restartedPanes.first?.modeExplicitlyManual == true)
    }

    @Test("Missing child conversation DB does not block restarting the root pane")
    func missingChildDatabaseIsIgnored() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let root = UUID().uuidString
        let missingChild = UUID().uuidString
        try createConversationDatabase(root, home: home)
        let dir = home.appendingPathComponent(".gemini/antigravity-cli/brain/\(root)/.system_generated/subagents")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"conversationId":"\#(missingChild)"}"#.utf8).write(to: dir.appendingPathComponent("\(missingChild).json"))
        let restarter = AntigravityHerdrRestarter(homeDirectory: home)
        let work = restarter.backgroundWork(in: AntigravityHerdrPane(paneID: "p1", conversationID: root))
        #expect(work.blockReason == nil)
    }
}
