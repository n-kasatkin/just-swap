import Foundation
import Testing
@testable import JustSwapCore

private final class RecordedHerdrCommands: @unchecked Sendable {
    private let lock = NSLock()
    private var commands: [[String]] = []
    private var listCallCount = 0

    func record(_ args: [String]) -> Int {
        lock.lock()
        defer { lock.unlock() }
        commands.append(args)
        if args == ["agent", "list"] {
            listCallCount += 1
            return listCallCount
        }
        return listCallCount
    }

    func snapshot() -> [[String]] {
        lock.lock()
        defer { lock.unlock() }
        return commands
    }
}

@Suite("Antigravity Herdr restarter")
struct AntigravityHerdrRestarterTests {
    @Test("Resumes only verified-idle agy panes with exact conversation ID and blocks busy or missing-ID panes")
    func resumesVerifiedIdleAndBlocksUnsafePanes() async {
        let recorded = RecordedHerdrCommands()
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
        // After ctrl+c x2, w1:p2 is still running agy (needs ctrl+d);
        // after ctrl+d, the exit verification poll sees no remaining agy panes.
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
            binaryResolver: { URL(fileURLWithPath: "/opt/homebrew/opt/herdr/bin/herdr") },
            commandRunner: { _, args, _ in
                let listCount = recorded.record(args)
                if args == ["agent", "list"] {
                    let payload: String
                    switch listCount {
                    case 1: payload = initialListJSON
                    case 2: payload = postInterruptListJSON
                    default: payload = emptyListJSON
                    }
                    return ProcessResult(status: 0, stdout: Data(payload.utf8), stderr: Data())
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
        #expect(AntigravityHerdrRestarter.resumeCommand(conversationID: nil) == nil)
        #expect(AntigravityHerdrRestarter.resumeCommand(conversationID: "   ") == nil)

        // Busy pane w3:p1 and missing-ID pane w2:p1 must NEVER receive ctrl+c, ctrl+d, or pane run.
        let calls = recorded.snapshot()
        #expect(calls == [
            ["agent", "list"],
            ["pane", "read", "--source", "visible", "--lines", "10", "w1:p2"],
            ["pane", "read", "--source", "visible", "--lines", "10", "w2:p1"],
            ["pane", "read", "--source", "visible", "--lines", "10", "w3:p1"],
            ["pane", "read", "--source", "visible", "--lines", "10", "w1:p2"],
            ["pane", "send-keys", "w1:p2", "ctrl+c"],
            ["pane", "send-keys", "w1:p2", "ctrl+c"],
            ["agent", "list"],
            ["pane", "send-keys", "w1:p2", "ctrl+d"],
            ["agent", "list"],
            ["pane", "run", "w1:p2", "agy --conversation=bf840ed8-be66-4b03-9240-2cd222cd2123f"],
        ])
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

    @Test("Parses live herdr agent_status values: done is verified idle, working and blocked are blocked with exact status")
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
                "agent_status": "working",
                "agent_session": { "value": "conv-working-2" }
              },
              {
                "pane_id": "w1:p3",
                "agent": "agy",
                "cwd": "/Users/x/work/blocked",
                "agent_status": "blocked",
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
        #expect(workingPane?.blockReason == "Herdr pane w1:p2 is not verified idle (working)")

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
        #expect(pendingPane?.blockReason == "Herdr pane w1:p6 has pending input, tool execution, or approval")
    }

    @Test("Preserves execution mode from pane snapshot, blocks on approval prompt, and skips relaunch if agy does not exit")
    func preservesModeBlocksApprovalAndVerifiesExitBeforeRelaunch() async {
        // 1. Snapshot parsing across all execution modes, ANSI escapes, JSON envelope,
        // bracketed badges, bottom-4-line window, Unicode case-folding, and approval prompt.
        let autoSnap = AntigravityHerdrRestarter.parsePaneStatusSnapshot(
            "\u{1B}[32mauto mode\u{1B}[0m · gemini-3-pro · \u{1B}[36maccount: alice.dev\u{1B}[0m (84% left)"
        )
        #expect(autoSnap.mode == "auto")
        #expect(autoSnap.modeFound == true)
        #expect(autoSnap.accountShortName == "alice.dev")
        #expect(autoSnap.approvalPending == false)

        let acceptSnap = AntigravityHerdrRestarter.parsePaneStatusSnapshot("accept edits · claude-opus · account: alice (50%)")
        #expect(acceptSnap.mode == "accept-edits")
        #expect(acceptSnap.modeFound == true)
        #expect(acceptSnap.accountShortName == "alice")

        let planSnap = AntigravityHerdrRestarter.parsePaneStatusSnapshot("ExampleCity · plan [no sandbox] · account: alice.dev (80%)")
        #expect(planSnap.mode == "plan")
        #expect(planSnap.modeFound == true)
        #expect(planSnap.accountShortName == "alice.dev")

        let autoNoSandboxSnap = AntigravityHerdrRestarter.parsePaneStatusSnapshot("auto mode [no sandbox]")
        #expect(autoNoSandboxSnap.mode == "auto")
        #expect(autoNoSandboxSnap.modeFound == true)

        let proseSnap = AntigravityHerdrRestarter.parsePaneStatusSnapshot("use auto mode to run tests · gemini-3-pro")
        #expect(proseSnap.mode == nil)
        #expect(proseSnap.modeFound == false)

        let bypassSnap = AntigravityHerdrRestarter.parsePaneStatusSnapshot("bypass! · gemini-3-pro")
        #expect(bypassSnap.mode == "bypass")
        #expect(bypassSnap.modeFound == true)

        let manualSnap = AntigravityHerdrRestarter.parsePaneStatusSnapshot("auto mode\nmanual review · gemini-3-pro")
        #expect(manualSnap.mode == nil)
        #expect(manualSnap.modeFound == true)

        let scrollbackNoiseSnap = AntigravityHerdrRestarter.parsePaneStatusSnapshot(
            "[Approval required] old prompt\nauto mode · account: stale\nline1\nline2\nline3\nline4"
        )
        #expect(scrollbackNoiseSnap.mode == nil)
        #expect(scrollbackNoiseSnap.modeFound == false)
        #expect(scrollbackNoiseSnap.approvalPending == false)
        #expect(scrollbackNoiseSnap.accountShortName == nil)

        let approvalSnap = AntigravityHerdrRestarter.parsePaneStatusSnapshot(
            "[Approval required] Allow shell command?\nauto mode · account: bob (70%)"
        )
        #expect(approvalSnap.approvalPending == true)
        #expect(approvalSnap.mode == "auto")
        #expect(approvalSnap.modeFound == true)
        #expect(approvalSnap.accountShortName == "bob")

        let jsonEnvelopeSnap = AntigravityHerdrRestarter.parsePaneStatusSnapshot(
            #"{"result":{"type":"pane_read","read":{"text":"auto mode · account: carol (90% left)"}}}"#
        )
        #expect(jsonEnvelopeSnap.mode == "auto")
        #expect(jsonEnvelopeSnap.modeFound == true)
        #expect(jsonEnvelopeSnap.accountShortName == "carol")

        #expect(AntigravityHerdrRestarter.resumeCommand(conversationID: "c1", executionMode: "auto") == "agy --conversation=c1 --mode auto")
        #expect(AntigravityHerdrRestarter.resumeCommand(conversationID: "c1", executionMode: "accept-edits") == "agy --conversation=c1 --mode accept-edits")
        #expect(AntigravityHerdrRestarter.resumeCommand(conversationID: "c1", executionMode: "plan") == "agy --conversation=c1 --mode plan")
        #expect(AntigravityHerdrRestarter.resumeCommand(conversationID: "c1", executionMode: "bypass") == "agy --conversation=c1 --dangerously-skip-permissions")

        // 2. resumeAgyPanes always captures a fresh pre-exit snapshot: preserves auto mode,
        // clears stale auto mode when toggled back to manual review, and blocks on fresh
        // [Approval required] even when executionMode was already set to "auto".
        let modeRecorder = RecordedHerdrCommands()
        let modeRestarter = AntigravityHerdrRestarter(
            binaryResolver: { URL(fileURLWithPath: "/opt/homebrew/opt/herdr/bin/herdr") },
            commandRunner: { _, args, _ in
                _ = modeRecorder.record(args)
                if args == ["agent", "list"] {
                    return ProcessResult(status: 0, stdout: Data(#"{"result":{"agents":[]}}"#.utf8), stderr: Data())
                }
                if args.prefix(2) == ["pane", "read"] {
                    let paneID = args.last ?? ""
                    switch paneID {
                    case "w1:p2":
                        return ProcessResult(
                            status: 0,
                            stdout: Data("auto mode · gemini-3-pro · account: alice.dev (84% left)".utf8),
                            stderr: Data()
                        )
                    case "w1:p4":
                        return ProcessResult(
                            status: 0,
                            stdout: Data("manual review · gemini-3-pro · account: alice.dev (84% left)".utf8),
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
        let modeCalls = modeRecorder.snapshot()
        #expect(modeCalls.contains(["pane", "run", "w1:p2", "agy --conversation=conv-auto-1 --mode auto"]))
        #expect(modeCalls.contains(["pane", "run", "w1:p4", "agy --conversation=conv-manual-4"]))
        #expect(!modeCalls.contains(where: { $0.contains("w1:p3") && $0.prefix(2) == ["pane", "send-keys"] }))

        // 3. When agy remains listed in `herdr agent list` after all exit attempts,
        // `herdr pane run` must NEVER be called.
        let stuckRecorder = RecordedHerdrCommands()
        let stuckListJSON = #"{"result":{"agents":[{"pane_id":"w1:p9","agent":"agy","status":"idle","agent_session":{"value":"conv-stuck-9"}}]}}"#
        let stuckRestarter = AntigravityHerdrRestarter(
            binaryResolver: { URL(fileURLWithPath: "/opt/homebrew/opt/herdr/bin/herdr") },
            commandRunner: { _, args, _ in
                _ = stuckRecorder.record(args)
                if args == ["agent", "list"] {
                    return ProcessResult(status: 0, stdout: Data(stuckListJSON.utf8), stderr: Data())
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
        #expect(!stuckRecorder.snapshot().contains(where: { $0.prefix(2) == ["pane", "run"] }))
    }
}
