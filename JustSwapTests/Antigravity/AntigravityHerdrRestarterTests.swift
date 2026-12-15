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
        // After ctrl+c x2, w1:p2 is still running agy (needs ctrl+d).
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

        let restarter = AntigravityHerdrRestarter(
            binaryResolver: { URL(fileURLWithPath: "/opt/homebrew/opt/herdr/bin/herdr") },
            commandRunner: { _, args, _ in
                let listCount = recorded.record(args)
                if args == ["agent", "list"] {
                    let payload = (listCount == 1) ? initialListJSON : postInterruptListJSON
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

        // Busy pane w3:p1 and missing-ID pane w2:p1 must NEVER receive ctrl+c or pane run.
        let calls = recorded.snapshot()
        #expect(calls == [
            ["agent", "list"],
            ["pane", "send-keys", "w1:p2", "ctrl+c"],
            ["pane", "send-keys", "w1:p2", "ctrl+c"],
            ["agent", "list"],
            ["pane", "send-keys", "w1:p2", "ctrl+d"],
            ["pane", "run", "w1:p2", "agy --resume bf840ed8-be66-4b03-9240-2cd222cd2123f"],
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
}
