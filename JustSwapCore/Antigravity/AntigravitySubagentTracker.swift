import Foundation

/// Metadata describing an Antigravity (`agy`) subagent that was launched by a parent
/// conversation and has not yet completed or been terminated on disk.
public struct AntigravityInFlightSubagent: Codable, Sendable, Equatable {
    public let conversationID: String
    public let role: String?
    public let transcriptPath: String
    public let workspacePaths: [String]
    public let launchedAt: Date?

    public init(
        conversationID: String,
        role: String? = nil,
        transcriptPath: String,
        workspacePaths: [String] = [],
        launchedAt: Date? = nil
    ) {
        self.conversationID = conversationID
        self.role = role
        self.transcriptPath = transcriptPath
        self.workspacePaths = workspacePaths
        self.launchedAt = launchedAt
    }
}

/// Inspects an Antigravity (`agy`) parent conversation's persisted transcript and SQLite WAL
/// files to detect in-flight subagents and build a post-switch continuation prompt.
public struct AntigravitySubagentTracker: Sendable {
    public let homeDirectory: URL

    public init(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.homeDirectory = homeDirectory
    }

    /// Returns subagents launched by `parentConversationID` that have neither delivered a reply
    /// nor been killed, filtering out stale orphans older than `maxAge` without an active `.db-wal`.
    public func inFlightSubagents(
        parentConversationID: String,
        now: Date = Date(),
        maxAge: TimeInterval = 3600
    ) -> [AntigravityInFlightSubagent] {
        let trimmedID = parentConversationID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isSafeConversationID(trimmedID) else { return [] }

        let transcriptURL = transcriptURL(for: trimmedID)
        guard let data = try? Data(contentsOf: transcriptURL),
              !data.isEmpty,
              let text = String(data: data, encoding: .utf8) else {
            return []
        }

        var pendingLaunchRoles: [String?] = []
        var orderedIDs: [String] = []
        var knownByID: [String: AntigravityInFlightSubagent] = [:]
        var activeByID: [String: AntigravityInFlightSubagent] = [:]

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty,
                  let lineData = line.data(using: .utf8),
                  let object = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any] else {
                continue
            }

            let entryType = (object["type"] as? String) ?? ""
            let entryDate = parseTimestamp(from: object)

            switch entryType {
            case "PLANNER_RESPONSE":
                // Roles only pair with the tool results immediately following this planner turn.
                pendingLaunchRoles.removeAll(keepingCapacity: true)
                let toolCalls = (object["tool_calls"] as? [[String: Any]]) ?? []
                for call in toolCalls {
                    guard let name = call["name"] as? String else { continue }
                    let args = extractToolArguments(from: call)
                    if name == "invoke_subagent" {
                        let role = unwrapString(args["Role"] ?? args["role"])
                        pendingLaunchRoles.append(role)
                    } else if name == "manage_subagents" {
                        applyManageSubagents(args: args, activeByID: &activeByID, knownByID: &knownByID)
                    } else if name == "send_message" {
                        if let recipient = unwrapString(args["Recipient"] ?? args["recipient"]),
                           let existing = knownByID[recipient] {
                            let revived = AntigravityInFlightSubagent(
                                conversationID: existing.conversationID,
                                role: existing.role,
                                transcriptPath: existing.transcriptPath,
                                workspacePaths: existing.workspacePaths,
                                launchedAt: entryDate ?? existing.launchedAt
                            )
                            knownByID[recipient] = revived
                            activeByID[recipient] = revived
                            if !orderedIDs.contains(recipient) {
                                orderedIDs.append(recipient)
                            }
                        }
                    }
                }

            case "GENERIC":
                guard let content = object["content"] as? String, !content.isEmpty else { continue }
                if let created = parseCreatedSubagent(
                    content: content,
                    role: pendingLaunchRoles.first ?? nil,
                    fallbackDate: entryDate
                ) {
                    if !pendingLaunchRoles.isEmpty {
                        pendingLaunchRoles.removeFirst()
                    }
                    if !orderedIDs.contains(created.conversationID) {
                        orderedIDs.append(created.conversationID)
                    }
                    knownByID[created.conversationID] = created
                    activeByID[created.conversationID] = created
                } else {
                    applyGenericKillConfirmation(content: content, activeByID: &activeByID, knownByID: &knownByID)
                }

            case "SYSTEM_MESSAGE":
                guard let content = object["content"] as? String, !content.isEmpty else { continue }
                for senderID in extractSenderIDs(from: content) {
                    activeByID.removeValue(forKey: senderID)
                }

            default:
                continue
            }
        }

        return orderedIDs.compactMap { id in
            guard let subagent = activeByID[id] else { return nil }
            let hasActiveWal = hasFreshActiveWal(for: subagent.conversationID, now: now, maxAge: maxAge)
            if !hasActiveWal {
                let transcriptFileMtime = (try? URL(fileURLWithPath: subagent.transcriptPath)
                    .resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                guard let refDate = subagent.launchedAt ?? transcriptFileMtime,
                      now.timeIntervalSince(refDate) <= maxAge else {
                    return nil
                }
            }
            return subagent
        }
    }

    public static func buildContinuationPrompt(
        inFlightSubagents: [AntigravityInFlightSubagent], commands: [String] = []
    ) -> String {
        if inFlightSubagents.isEmpty && commands.isEmpty { return "Continue" }

        var lines = ["Continue."]
        if !commands.isEmpty {
            lines.append("""
            Before reviving subagents, check the status, logs and outputs of these background tasks from the account switch:
            \(commands.joined(separator: ", "))
            Monitor running tasks, keep completed results and resume only unfinished work. Never start duplicate commands or repeat side effects.
            """)
        }
        guard !inFlightSubagents.isEmpty else { return lines.joined(separator: "\n") }
        lines.append("The following subagents were in flight when the switch interrupted them.")
        for subagent in inFlightSubagents {
            let roleLabel = subagent.role.flatMap { $0.isEmpty ? nil : $0 } ?? "Subagent"
            var parts: [String] = [
                "Role: \(roleLabel)",
                "conversationId: \(subagent.conversationID)",
                "transcriptPath: \(subagent.transcriptPath)"
            ]
            if !subagent.workspacePaths.isEmpty {
                parts.append("workspacePaths: \(subagent.workspacePaths.joined(separator: ", "))")
            }
            lines.append("- " + parts.joined(separator: " | "))
        }

        lines.append(
            "For unfinished work, use `send_message` to revive the persisted session by `conversationId`. If any subagent cannot be revived, read its `transcriptPath` and check its workspace edits, then continue the task without repeating completed work."
        )
        return lines.joined(separator: "\n")
    }

    // MARK: - Helpers

    private func hasFreshActiveWal(for conversationID: String, now: Date, maxAge: TimeInterval) -> Bool {
        let walURL = homeDirectory
            .appendingPathComponent(".gemini/antigravity-cli/conversations", isDirectory: true)
            .appendingPathComponent("\(conversationID).db-wal")
        guard let values = try? walURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
              values.isRegularFile == true,
              let fileSize = values.fileSize, fileSize > 0,
              let mtime = values.contentModificationDate else {
            return false
        }
        return now.timeIntervalSince(mtime) <= maxAge
    }

    private func isSafeConversationID(_ id: String) -> Bool {
        !id.isEmpty && !id.contains("/") && !id.contains("\\") && !id.contains("..")
    }

    private func transcriptURL(for conversationID: String) -> URL {
        homeDirectory
            .appendingPathComponent(".gemini/antigravity-cli/brain", isDirectory: true)
            .appendingPathComponent(conversationID, isDirectory: true)
            .appendingPathComponent(".system_generated/logs/transcript.jsonl")
    }

    private func parseTimestamp(from object: [String: Any]) -> Date? {
        for key in ["created_at", "timestamp", "createdAt"] {
            if let raw = object[key] as? String, let parsed = AntigravityISO8601.parse(raw) {
                return parsed
            }
        }
        return nil
    }

    private func extractToolArguments(from call: [String: Any]) -> [String: Any] {
        for key in ["arguments", "args"] {
            if let dict = call[key] as? [String: Any] {
                return dict
            }
            if let jsonString = call[key] as? String,
               let data = jsonString.data(using: .utf8),
               let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                return dict
            }
        }
        return [:]
    }

    /// Unwraps either a plain string or a JSON-encoded string literal (e.g. `"\"Researcher\""`),
    /// matching how `agy` serializes tool arguments in `transcript.jsonl`.
    private func unwrapString(_ value: Any?) -> String? {
        guard let raw = value as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("\""), trimmed.hasSuffix("\""),
           let data = trimmed.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(String.self, from: data) {
            let cleaned = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
            return cleaned.isEmpty ? nil : cleaned
        }
        return trimmed
    }

    private func unwrapStringArray(_ value: Any?) -> [String] {
        if let arr = value as? [String] {
            return arr.compactMap { unwrapString($0) }
        }
        if let raw = value as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("["),
               let data = trimmed.data(using: .utf8),
               let decoded = try? JSONDecoder().decode([String].self, from: data) {
                return decoded.compactMap { unwrapString($0) }
            }
            if let single = unwrapString(trimmed) {
                return [single]
            }
        }
        return []
    }

    private func applyManageSubagents(
        args: [String: Any],
        activeByID: inout [String: AntigravityInFlightSubagent],
        knownByID: inout [String: AntigravityInFlightSubagent]
    ) {
        guard let action = unwrapString(args["Action"] ?? args["action"])?.lowercased() else {
            return
        }
        if action == "kill_all" {
            activeByID.removeAll()
            knownByID.removeAll()
        } else if action == "kill" {
            let ids = unwrapStringArray(
                args["ConversationIds"]
                    ?? args["conversationIds"]
                    ?? args["ConversationId"]
                    ?? args["conversationId"]
            )
            for id in ids {
                activeByID.removeValue(forKey: id)
                knownByID.removeValue(forKey: id)
            }
        }
    }

    private func applyGenericKillConfirmation(
        content: String,
        activeByID: inout [String: AntigravityInFlightSubagent],
        knownByID: inout [String: AntigravityInFlightSubagent]
    ) {
        guard !activeByID.isEmpty else { return }
        let lower = content.lowercased()
        if lower.contains("killed all subagent") || lower.contains("terminated all subagent") {
            activeByID.removeAll()
            knownByID.removeAll()
            return
        }
        if lower.contains("killed subagent")
            || lower.contains("terminated subagent")
            || lower.contains("killed the following subagent") {
            for id in Array(activeByID.keys) where content.contains(id) {
                activeByID.removeValue(forKey: id)
                knownByID.removeValue(forKey: id)
            }
        }
    }

    private func parseCreatedSubagent(
        content: String,
        role: String?,
        fallbackDate: Date?
    ) -> AntigravityInFlightSubagent? {
        let marker = "Created the following subagent:"
        var cursor = content.startIndex
        var markerEnd: String.Index?

        while cursor < content.endIndex {
            let lineEnd = content[cursor...].firstIndex(where: \.isNewline) ?? content.endIndex
            let trimmed = content[cursor..<lineEnd].trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty
                || trimmed.lowercased().hasPrefix("created at:")
                || trimmed.lowercased().hasPrefix("completed at:") {
                cursor = lineEnd < content.endIndex ? content.index(after: lineEnd) : content.endIndex
                continue
            }
            if let range = content[cursor..<lineEnd].range(of: marker),
               content[cursor..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                markerEnd = range.upperBound
            }
            break
        }

        guard let markerEnd,
              let jsonBlock = extractFirstJSONObject(in: content[markerEnd...]),
              let data = jsonBlock.data(using: .utf8),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let rawConvID = dict["conversationId"] as? String else {
            return nil
        }

        let convID = rawConvID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isSafeConversationID(convID) else { return nil }

        let transcriptPath: String
        if let rawURI = (dict["logAbsoluteUri"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawURI.isEmpty {
            transcriptPath = normalizeFilePath(rawURI)
        } else {
            transcriptPath = transcriptURL(for: convID).path
        }

        let workspaceUris = (dict["workspaceUris"] as? [String]) ?? []
        let workspacePaths = workspaceUris
            .map { normalizeFilePath($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .filter { !$0.isEmpty }

        return AntigravityInFlightSubagent(
            conversationID: convID,
            role: role,
            transcriptPath: transcriptPath,
            workspacePaths: workspacePaths,
            launchedAt: fallbackDate
        )
    }

    private func normalizeFilePath(_ uriOrPath: String) -> String {
        if uriOrPath.hasPrefix("file://") {
            if let url = URL(string: uriOrPath), url.isFileURL {
                return url.path
            }
            return String(uriOrPath.dropFirst("file://".count))
        }
        return uriOrPath
    }

    private func extractFirstJSONObject(in slice: Substring) -> String? {
        guard let start = slice.firstIndex(of: "{") else { return nil }
        var depth = 0
        var inString = false
        var escaped = false
        var idx = start

        while idx < slice.endIndex {
            let ch = slice[idx]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                if ch == "\"" {
                    inString = true
                } else if ch == "{" {
                    depth += 1
                } else if ch == "}" {
                    depth -= 1
                    if depth == 0 {
                        return String(slice[start...idx])
                    }
                }
            }
            idx = slice.index(after: idx)
        }
        return nil
    }

    private func extractSenderIDs(from content: String) -> [String] {
        var result: [String] = []
        var searchStart = content.startIndex
        let token = "sender="
        let stopChars = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "[]<>,;\"'"))

        while let range = content.range(of: token, range: searchStart..<content.endIndex) {
            var end = range.upperBound
            while end < content.endIndex {
                let scalars = content[end].unicodeScalars
                if scalars.allSatisfy({ !stopChars.contains($0) }) {
                    end = content.index(after: end)
                } else {
                    break
                }
            }
            let senderID = String(content[range.upperBound..<end])
            if !senderID.isEmpty {
                result.append(senderID)
            }
            searchStart = end
        }
        return result
    }
}
