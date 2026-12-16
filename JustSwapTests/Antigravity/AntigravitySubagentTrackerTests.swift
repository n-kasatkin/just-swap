import Foundation
import Testing
@testable import JustSwapCore

@Suite("Antigravity subagent tracker")
struct AntigravitySubagentTrackerTests {
    @Test("Detects in-flight subagents with role pairing, active WAL retention, and revival continuation prompt")
    func detectsInFlightSubagentsAndBuildsRevivalPrompt() throws {
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("justswap-subagent-tracker-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let parentID = "parent-conv-1"
        let recentSubID = "sub-recent-1111"
        let walSubID = "sub-wal-2222"
        let revivedSubID = "sub-revived-3333"

        let logsDir = tempHome
            .appendingPathComponent(".gemini/antigravity-cli/brain/\(parentID)/.system_generated/logs", isDirectory: true)
        let convsDir = tempHome
            .appendingPathComponent(".gemini/antigravity-cli/conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: convsDir, withIntermediateDirectories: true)

        let now = try #require(AntigravityISO8601.parse("2026-12-16T12:00:00Z"))

        // Create an active non-empty .db-wal with recent mtime so the older subagent is retained.
        let walFile = convsDir.appendingPathComponent("\(walSubID).db-wal")
        try Data("wal-active".utf8).write(to: walFile)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-60)], ofItemAtPath: walFile.path)

        let recentTranscriptURI = "file:///Users/x/.gemini/antigravity-cli/brain/\(recentSubID)/.system_generated/logs/transcript.jsonl"
        let workspaceURI = "file:///Users/x/work/repo"

        let lines: [String] = [
            // Older subagent launched 3 hours ago, kept alive by its fresh non-empty .db-wal file.
            #"{"type":"PLANNER_RESPONSE","created_at":"2026-12-16T09:00:00Z","tool_calls":[{"name":"invoke_subagent","arguments":{"Role":"Long Worker","Workspace":"inherit"}}]}"#,
            #"{"type":"GENERIC","created_at":"2026-12-16T09:00:01Z","content":"Created At: 2026-12-16T09:00:01Z\nCompleted At: 2026-12-16T09:00:01Z\nCreated the following subagent:\n{\"conversationId\":\"\#(walSubID)\"}"}"#,
            // Subagent that replied, then was revived via send_message.
            #"{"type":"PLANNER_RESPONSE","created_at":"2026-12-16T11:40:00Z","tool_calls":[{"name":"invoke_subagent","arguments":{"Role":"Revived Helper"}}]}"#,
            #"{"type":"GENERIC","created_at":"2026-12-16T11:40:01Z","content":"Created the following subagent:\n{\"conversationId\":\"\#(revivedSubID)\"}"}"#,
            #"{"type":"SYSTEM_MESSAGE","created_at":"2026-12-16T11:45:00Z","content":"[Message] sender=\#(revivedSubID) content=First pass done"}"#,
            #"{"type":"PLANNER_RESPONSE","created_at":"2026-12-16T11:58:00Z","tool_calls":[{"name":"send_message","args":{"Recipient":"\"\#(revivedSubID)\"","Message":"\"Follow up\""}}]}"#,
            // Recent subagent launched alongside another tool call; real agy encodes arg strings as JSON strings inside `args`.
            #"{"type":"PLANNER_RESPONSE","created_at":"2026-12-16T11:55:00Z","tool_calls":[{"name":"read_file","args":{"Path":"\"/tmp/a.swift\""}},{"name":"invoke_subagent","args":{"Role":"\"Codebase Researcher\"","Workspace":"\"share\""}}]}"#,
            #"{"type":"GENERIC","created_at":"2026-12-16T11:55:01Z","content":"Showing lines 1-10 of 10\nlet x = 1"}"#,
            #"{"type":"GENERIC","created_at":"2026-12-16T11:55:02Z","content":"Created the following subagent:\n{\"conversationId\":\"\#(recentSubID)\",\"logAbsoluteUri\":\"\#(recentTranscriptURI)\",\"workspaceUris\":[\"\#(workspaceURI)\"]}"}"#
        ]
        try (lines.joined(separator: "\n") + "\n").write(
            to: logsDir.appendingPathComponent("transcript.jsonl"),
            atomically: true,
            encoding: .utf8
        )

        let tracker = AntigravitySubagentTracker(homeDirectory: tempHome)
        let inFlight = tracker.inFlightSubagents(parentConversationID: parentID, now: now, maxAge: 3600)

        #expect(inFlight.count == 3)

        #expect(inFlight[0].conversationID == walSubID)
        #expect(inFlight[0].role == "Long Worker")
        #expect(inFlight[0].transcriptPath == tempHome.appendingPathComponent(".gemini/antigravity-cli/brain/\(walSubID)/.system_generated/logs/transcript.jsonl").path)
        #expect(inFlight[0].workspacePaths.isEmpty)
        #expect(inFlight[0].launchedAt == AntigravityISO8601.parse("2026-12-16T09:00:01Z"))

        #expect(inFlight[1].conversationID == revivedSubID)
        #expect(inFlight[1].role == "Revived Helper")
        #expect(inFlight[1].launchedAt == AntigravityISO8601.parse("2026-12-16T11:58:00Z"))

        #expect(inFlight[2].conversationID == recentSubID)
        #expect(inFlight[2].role == "Codebase Researcher")
        #expect(inFlight[2].transcriptPath == "/Users/x/.gemini/antigravity-cli/brain/\(recentSubID)/.system_generated/logs/transcript.jsonl")
        #expect(inFlight[2].workspacePaths == ["/Users/x/work/repo"])
        #expect(inFlight[2].launchedAt == AntigravityISO8601.parse("2026-12-16T11:55:02Z"))

        let revivalPrompt = AntigravitySubagentTracker.buildContinuationPrompt(inFlightSubagents: inFlight)
        #expect(revivalPrompt.contains("Codebase Researcher"))
        #expect(revivalPrompt.contains(recentSubID))
        #expect(revivalPrompt.contains(inFlight[2].transcriptPath))
        #expect(revivalPrompt.contains("/Users/x/work/repo"))
        #expect(revivalPrompt.contains("send_message"))

        let emptyPrompt = AntigravitySubagentTracker.buildContinuationPrompt(inFlightSubagents: [])
        #expect(!emptyPrompt.isEmpty)
        #expect(!emptyPrompt.contains("\n"))
        #expect(emptyPrompt.lowercased().contains("quota"))
    }

    @Test("Returns empty when transcript is missing or subagents replied, were killed, or are stale orphans")
    func returnsEmptyWhenCompletedKilledStaleOrMissing() throws {
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("justswap-subagent-tracker-empty-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let tracker = AntigravitySubagentTracker(homeDirectory: tempHome)
        let now = try #require(AntigravityISO8601.parse("2026-12-16T12:00:00Z"))

        // Missing transcript returns cleanly.
        #expect(tracker.inFlightSubagents(parentConversationID: "nonexistent", now: now).isEmpty)

        let parentID = "parent-conv-done"
        let logsDir = tempHome
            .appendingPathComponent(".gemini/antigravity-cli/brain/\(parentID)/.system_generated/logs", isDirectory: true)
        let convsDir = tempHome
            .appendingPathComponent(".gemini/antigravity-cli/conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: convsDir, withIntermediateDirectories: true)

        // Stale non-empty .db-wal (older than maxAge) and 0-byte fresh .db-wal must NOT keep orphans alive.
        let staleWal = convsDir.appendingPathComponent("sub-stalewal-0005.db-wal")
        try Data("stale".utf8).write(to: staleWal)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-7200)], ofItemAtPath: staleWal.path)

        let emptyWal = convsDir.appendingPathComponent("sub-emptywal-0006.db-wal")
        try Data().write(to: emptyWal)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: emptyWal.path)

        let lines: [String] = [
            // Stale orphan older than maxAge with no .db-wal.
            #"{"type":"GENERIC","created_at":"2026-12-16T08:00:00Z","content":"Created the following subagent:\n{\"conversationId\":\"sub-stale-0001\"}"}"#,
            // Stale orphan with stale .db-wal.
            #"{"type":"GENERIC","created_at":"2026-12-16T08:00:00Z","content":"Created the following subagent:\n{\"conversationId\":\"sub-stalewal-0005\"}"}"#,
            // Stale orphan with 0-byte .db-wal.
            #"{"type":"GENERIC","created_at":"2026-12-16T08:00:00Z","content":"Created the following subagent:\n{\"conversationId\":\"sub-emptywal-0006\"}"}"#,
            // Untimestamped orphan with no subagent transcript or active WAL.
            #"{"type":"GENERIC","content":"Created the following subagent:\n{\"conversationId\":\"sub-notime-0007\"}"}"#,
            // File read fixture containing the marker mid-body must NOT false-positive.
            #"{"type":"GENERIC","created_at":"2026-12-16T11:58:00Z","content":"Showing lines 1-5 of 5\n1: Created the following subagent:\n2: {\"conversationId\":\"sub-fixture-0008\"}"}"#,
            // Completed via SYSTEM_MESSAGE reply.
            #"{"type":"GENERIC","created_at":"2026-12-16T11:50:00Z","content":"Created the following subagent:\n{\"conversationId\":\"sub-replied-0002\"}"}"#,
            #"{"type":"SYSTEM_MESSAGE","created_at":"2026-12-16T11:52:00Z","content":"[Message] timestamp=2026-12-16T11:52:00Z sender=sub-replied-0002 priority=MESSAGE_PRIORITY_HIGH content=Done"}"#,
            // Explicitly killed by conversation ID.
            #"{"type":"GENERIC","created_at":"2026-12-16T11:53:00Z","content":"Created the following subagent:\n{\"conversationId\":\"sub-killed-0003\"}"}"#,
            #"{"type":"PLANNER_RESPONSE","created_at":"2026-12-16T11:54:00Z","tool_calls":[{"name":"manage_subagents","arguments":{"Action":"kill","ConversationIds":["sub-killed-0003"]}}]}"#,
            // Terminated via kill_all.
            #"{"type":"GENERIC","created_at":"2026-12-16T11:55:00Z","content":"Created the following subagent:\n{\"conversationId\":\"sub-killall-0004\"}"}"#,
            #"{"type":"PLANNER_RESPONSE","created_at":"2026-12-16T11:56:00Z","tool_calls":[{"name":"manage_subagents","args":{"Action":"\"kill_all\""}}]}"#
        ]
        try (lines.joined(separator: "\n") + "\n").write(
            to: logsDir.appendingPathComponent("transcript.jsonl"),
            atomically: true,
            encoding: .utf8
        )

        #expect(tracker.inFlightSubagents(parentConversationID: parentID, now: now, maxAge: 3600).isEmpty)
    }
}
