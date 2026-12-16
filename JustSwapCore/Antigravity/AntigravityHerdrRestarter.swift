import Foundation

// MARK: - Types & Protocol

public struct AntigravityHerdrPane: Sendable, Equatable {
    public var paneID: String
    public var conversationID: String?
    public var cwd: String?
    public var pid: Int32?
    public var status: String?
    public var hasPendingInput: Bool
    public var accountEmail: String?
    public var accountShortName: String?
    public var executionMode: String?

    public init(
        paneID: String,
        conversationID: String? = nil,
        cwd: String? = nil,
        pid: Int32? = nil,
        status: String? = nil,
        hasPendingInput: Bool = false,
        accountEmail: String? = nil,
        accountShortName: String? = nil,
        executionMode: String? = nil
    ) {
        self.paneID = paneID
        self.conversationID = conversationID
        self.cwd = cwd
        self.pid = pid
        self.status = status
        self.hasPendingInput = hasPendingInput
        self.accountEmail = accountEmail
        self.accountShortName = accountShortName
        self.executionMode = executionMode
    }

    /// True only when Herdr reports an explicit idle state and no pending input, draft, tool, or approval.
    public var isVerifiedIdle: Bool {
        guard !hasPendingInput else { return false }
        guard let normalized = status?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty else {
            return false
        }
        switch normalized {
        case "idle", "done", "waiting_for_input", "waiting-for-input", "ready":
            return true
        default:
            return false
        }
    }

    public var hasExactConversationID: Bool {
        conversationID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    /// Non-nil when this pane cannot be safely resumed automatically.
    public var blockReason: String? {
        if hasPendingInput {
            return "Herdr pane \(paneID) has pending input, tool execution, or approval"
        }
        if !isVerifiedIdle {
            let stateLabel = status?.trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = stateLabel.flatMap { $0.isEmpty ? nil : $0 } ?? "unverified activity"
            return "Herdr pane \(paneID) is not verified idle (\(detail))"
        }
        if !hasExactConversationID {
            return "Herdr pane \(paneID) is missing an exact conversation ID"
        }
        return nil
    }
}

public struct AntigravityHerdrInspection: Sendable, Equatable {
    public var available: Bool
    public var panes: [AntigravityHerdrPane]
    public var error: String?

    public init(available: Bool = false, panes: [AntigravityHerdrPane] = [], error: String? = nil) {
        self.available = available
        self.panes = panes
        self.error = error
    }
}

public struct AntigravityHerdrPaneFailure: Sendable, Equatable {
    public var pane: AntigravityHerdrPane
    public var reason: String

    public init(pane: AntigravityHerdrPane, reason: String) {
        self.pane = pane
        self.reason = reason
    }
}

public struct AntigravityHerdrRestartResult: Sendable, Equatable {
    public var restartedPanes: [AntigravityHerdrPane]
    public var failedPanes: [AntigravityHerdrPaneFailure]
    public var blockedPanes: [AntigravityHerdrPaneFailure]
    public var warnings: [String]

    public var restartedCount: Int { restartedPanes.count }

    public var summaryMessage: String? {
        guard !restartedPanes.isEmpty else { return nil }
        let ids = restartedPanes.map(\.paneID).joined(separator: ", ")
        if restartedPanes.count == 1 {
            return "Resumed 1 Herdr agy session (\(ids))"
        }
        return "Resumed \(restartedPanes.count) Herdr agy sessions (\(ids))"
    }

    public init(
        restartedPanes: [AntigravityHerdrPane] = [],
        failedPanes: [AntigravityHerdrPaneFailure] = [],
        blockedPanes: [AntigravityHerdrPaneFailure] = [],
        warnings: [String] = []
    ) {
        self.restartedPanes = restartedPanes
        self.failedPanes = failedPanes
        self.blockedPanes = blockedPanes
        self.warnings = warnings
    }
}

public protocol AntigravityHerdrRestarting: Sendable {
    func inspectAgyPanes() async -> AntigravityHerdrInspection
    func resumeAgyPanes(_ panes: [AntigravityHerdrPane]) async -> AntigravityHerdrRestartResult
    func stopAgyPanes(_ panes: [AntigravityHerdrPane]) async -> AntigravityHerdrRestartResult
    func launchAgyPanes(_ panes: [AntigravityHerdrPane]) async -> AntigravityHerdrRestartResult
}

// MARK: - Live Herdr Restarter

public struct AntigravityHerdrRestarter: AntigravityHerdrRestarting, Sendable {
    public typealias CommandRunner = @Sendable (_ executable: URL, _ args: [String], _ timeout: TimeInterval) async throws -> ProcessResult
    public typealias SleepHandler = @Sendable (_ duration: Duration) async -> Void
    public typealias BinaryResolver = @Sendable () -> URL?

    private let binaryResolver: BinaryResolver
    private let commandRunner: CommandRunner
    private let sleepHandler: SleepHandler
    private let interruptDelay: Duration
    private let exitDelay: Duration
    private let fallbackExitDelay: Duration
    private let exitPollAttempts: Int
    private let exitPollInterval: Duration
    private let commandTimeout: TimeInterval

    public init(
        binaryURL: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        binaryResolver: BinaryResolver? = nil,
        commandRunner: CommandRunner? = nil,
        sleepHandler: SleepHandler? = nil,
        interruptDelay: Duration = .milliseconds(250),
        exitDelay: Duration = .milliseconds(600),
        fallbackExitDelay: Duration = .milliseconds(500),
        exitPollAttempts: Int = 10,
        exitPollInterval: Duration = .milliseconds(300),
        commandTimeout: TimeInterval = 5.0
    ) {
        let env = Self.makeEnvironment(from: environment, homeDirectory: homeDirectory)
        if let binaryResolver {
            self.binaryResolver = binaryResolver
        } else {
            self.binaryResolver = {
                Self.resolveExecutable(explicitURL: binaryURL, environment: env)
            }
        }
        if let commandRunner {
            self.commandRunner = commandRunner
        } else {
            self.commandRunner = { exe, args, timeout in
                try await ProcessRunner.run(exe, args, environment: env, timeout: timeout)
            }
        }
        if let sleepHandler {
            self.sleepHandler = sleepHandler
        } else {
            self.sleepHandler = { duration in
                try? await Task.sleep(for: duration)
            }
        }
        self.interruptDelay = interruptDelay
        self.exitDelay = exitDelay
        self.fallbackExitDelay = fallbackExitDelay
        self.exitPollAttempts = exitPollAttempts
        self.exitPollInterval = exitPollInterval
        self.commandTimeout = commandTimeout
    }

    public func inspectAgyPanes() async -> AntigravityHerdrInspection {
        guard let herdr = binaryResolver() else {
            return AntigravityHerdrInspection(available: false, panes: [], error: nil)
        }
        do {
            let result = try await commandRunner(herdr, ["agent", "list"], commandTimeout)
            guard result.status == 0 else {
                return AntigravityHerdrInspection(
                    available: false,
                    panes: [],
                    error: Self.extractErrorMessage(result)
                )
            }
            var panes = Self.parseAgyPanes(from: result.stdout)
            for idx in panes.indices {
                if let snapshot = await readPaneSnapshot(paneID: panes[idx].paneID, using: herdr) {
                    if snapshot.modeFound {
                        panes[idx].executionMode = snapshot.mode
                    }
                    if snapshot.approvalPending {
                        panes[idx].hasPendingInput = true
                    }
                    if panes[idx].accountShortName == nil, let shortName = snapshot.accountShortName {
                        panes[idx].accountShortName = shortName
                    }
                }
            }
            return AntigravityHerdrInspection(
                available: true,
                panes: panes,
                error: nil
            )
        } catch {
            return AntigravityHerdrInspection(available: false, panes: [], error: error.localizedDescription)
        }
    }

    /// Resumes only verified-idle panes that carry an exact conversation ID.
    /// Busy panes or panes without a conversation ID are never interrupted or guessed.
    public func resumeAgyPanes(_ panes: [AntigravityHerdrPane]) async -> AntigravityHerdrRestartResult {
        let stopped = await stopAgyPanes(panes)
        let launched = await launchAgyPanes(stopped.restartedPanes)
        return AntigravityHerdrRestartResult(
            restartedPanes: launched.restartedPanes,
            failedPanes: stopped.failedPanes + launched.failedPanes,
            blockedPanes: stopped.blockedPanes + launched.blockedPanes,
            warnings: stopped.warnings + launched.warnings
        )
    }

    /// The successful panes are stopped and carry their last observed execution mode.
    public func stopAgyPanes(_ panes: [AntigravityHerdrPane]) async -> AntigravityHerdrRestartResult {
        guard !panes.isEmpty else { return AntigravityHerdrRestartResult() }
        guard let herdr = binaryResolver(), let live = await listAgyPanes(using: herdr) else {
            return Self.unavailable(panes)
        }

        var eligible: [AntigravityHerdrPane] = []
        var blocked: [AntigravityHerdrPaneFailure] = []
        var warnings: [String] = []

        for pane in panes {
            if let reason = pane.blockReason {
                blocked.append(AntigravityHerdrPaneFailure(pane: pane, reason: reason))
                warnings.append(reason)
                continue
            }
            var candidate = pane
            guard live.contains(where: {
                $0.paneID == pane.paneID && $0.conversationID == pane.conversationID && $0.isVerifiedIdle
            }), let snapshot = await readPaneSnapshot(paneID: candidate.paneID, using: herdr) else {
                let reason = "Cannot verify idle conversation in Herdr pane \(pane.paneID)"
                blocked.append(AntigravityHerdrPaneFailure(pane: pane, reason: reason))
                warnings.append(reason)
                continue
            }
            if snapshot.approvalPending {
                candidate.hasPendingInput = true
                let reason = candidate.blockReason
                    ?? "Herdr pane \(candidate.paneID) has pending input, tool execution, or approval"
                blocked.append(AntigravityHerdrPaneFailure(pane: candidate, reason: reason))
                warnings.append(reason)
                continue
            }
            if snapshot.modeFound {
                candidate.executionMode = snapshot.mode
            }
            if let shortName = snapshot.accountShortName {
                candidate.accountShortName = shortName
            }
            eligible.append(candidate)
        }

        guard !eligible.isEmpty else {
            return AntigravityHerdrRestartResult(
                restartedPanes: [],
                failedPanes: [],
                blockedPanes: blocked,
                warnings: warnings
            )
        }

        // Exit agy cleanly back to the shell prompt only for verified-idle panes.
        for pane in eligible {
            _ = try? await commandRunner(herdr, ["pane", "send-keys", pane.paneID, "ctrl+c"], commandTimeout)
        }
        await sleepHandler(interruptDelay)

        for pane in eligible {
            _ = try? await commandRunner(herdr, ["pane", "send-keys", pane.paneID, "ctrl+c"], commandTimeout)
        }
        await sleepHandler(exitDelay)

        var confirmedExitedIDs: Set<String> = []

        // If any targeted eligible pane is still running agy, fall back to ctrl+d.
        if let remaining = await listAgyPanes(using: herdr) {
            let remainingIDs = Set(remaining.map(\.paneID))
            for pane in eligible where !remainingIDs.contains(pane.paneID) {
                confirmedExitedIDs.insert(pane.paneID)
            }
            let stillRunning = eligible.filter { pane in
                remaining.contains {
                    $0.paneID == pane.paneID && $0.conversationID == pane.conversationID && $0.isVerifiedIdle
                }
            }
            if !stillRunning.isEmpty {
                for pane in stillRunning {
                    _ = try? await commandRunner(herdr, ["pane", "send-keys", pane.paneID, "ctrl+d"], commandTimeout)
                }
                await sleepHandler(fallbackExitDelay)
            }
        }

        // Poll until every remaining eligible pane is confirmed gone from `herdr agent list`
        // before running a shell command in that pane.
        var pendingExitIDs = Set(eligible.map(\.paneID)).subtracting(confirmedExitedIDs)
        if !pendingExitIDs.isEmpty {
            let maxAttempts = max(1, exitPollAttempts)
            for attempt in 0..<maxAttempts {
                if let current = await listAgyPanes(using: herdr) {
                    let liveIDs = Set(current.map(\.paneID))
                    for id in pendingExitIDs where !liveIDs.contains(id) {
                        confirmedExitedIDs.insert(id)
                    }
                    pendingExitIDs.subtract(confirmedExitedIDs)
                    if pendingExitIDs.isEmpty {
                        break
                    }
                }
                if attempt + 1 < maxAttempts {
                    await sleepHandler(exitPollInterval)
                }
            }
        }

        var failed: [AntigravityHerdrPaneFailure] = []
        for pane in eligible where !confirmedExitedIDs.contains(pane.paneID) {
            let msg = "agy did not exit cleanly in Herdr pane \(pane.paneID); skipped relaunch to avoid corrupting session"
            failed.append(AntigravityHerdrPaneFailure(pane: pane, reason: msg))
            warnings.append(msg)
        }
        return AntigravityHerdrRestartResult(
            restartedPanes: eligible.filter { confirmedExitedIDs.contains($0.paneID) },
            failedPanes: failed, blockedPanes: blocked, warnings: warnings
        )
    }

    private static func unavailable(_ panes: [AntigravityHerdrPane]) -> AntigravityHerdrRestartResult {
        let reason = "Cannot inspect Herdr sessions"
        return AntigravityHerdrRestartResult(
            failedPanes: panes.map { AntigravityHerdrPaneFailure(pane: $0, reason: reason) },
            warnings: [reason]
        )
    }

    public func launchAgyPanes(_ panes: [AntigravityHerdrPane]) async -> AntigravityHerdrRestartResult {
        guard !panes.isEmpty else { return AntigravityHerdrRestartResult() }
        guard let herdr = binaryResolver() else { return Self.unavailable(panes) }
        var restarted: [AntigravityHerdrPane] = []
        var failed: [AntigravityHerdrPaneFailure] = []
        var blocked: [AntigravityHerdrPaneFailure] = []
        var warnings: [String] = []
        for pane in panes {
            guard let args = Self.resumeArguments(conversationID: pane.conversationID, executionMode: pane.executionMode) else {
                let reason = "Herdr pane \(pane.paneID) is missing an exact conversation ID"
                blocked.append(AntigravityHerdrPaneFailure(pane: pane, reason: reason))
                warnings.append(reason)
                continue
            }
            do {
                // Herdr checks that the shell is in the foreground and waits for agent readiness.
                let name = "agy-" + UUID().uuidString.prefix(8).lowercased()
                let start = ["agent", "start", name, "--kind", "agy", "--pane", pane.paneID, "--"]
                let res = try await commandRunner(herdr, start + args, max(commandTimeout, 35))
                if res.status == 0 {
                    restarted.append(pane)
                } else {
                    let detail = Self.extractErrorMessage(res)
                    let msg = "Failed to resume agy in Herdr pane \(pane.paneID): \(detail)"
                    failed.append(AntigravityHerdrPaneFailure(pane: pane, reason: msg))
                    warnings.append(msg)
                }
            } catch {
                let msg = "Failed to resume agy in Herdr pane \(pane.paneID): \(error.localizedDescription)"
                failed.append(AntigravityHerdrPaneFailure(pane: pane, reason: msg))
                warnings.append(msg)
            }
        }

        return AntigravityHerdrRestartResult(
            restartedPanes: restarted,
            failedPanes: failed,
            blockedPanes: blocked,
            warnings: warnings
        )
    }

    public func restartAgySessions() async -> AntigravityHerdrRestartResult {
        let inspection = await inspectAgyPanes()
        guard inspection.available, !inspection.panes.isEmpty else {
            return AntigravityHerdrRestartResult()
        }
        return await resumeAgyPanes(inspection.panes)
    }

    // MARK: - Helpers

    private func listAgyPanes(using herdr: URL) async -> [AntigravityHerdrPane]? {
        guard let result = try? await commandRunner(herdr, ["agent", "list"], commandTimeout),
              result.status == 0 else {
            return nil
        }
        return Self.decodeAgyPanes(from: result.stdout)
    }

    private func readPaneSnapshot(
        paneID: String,
        using herdr: URL
    ) async -> (mode: String?, modeFound: Bool, accountShortName: String?, approvalPending: Bool)? {
        let timeout = min(commandTimeout, 2.0)
        guard let result = try? await commandRunner(
            herdr,
            ["pane", "read", "--source", "visible", "--lines", "10", paneID],
            timeout
        ), result.status == 0 else {
            return nil
        }
        let raw = String(decoding: result.stdout, as: UTF8.self)
        return Self.parsePaneStatusSnapshot(raw)
    }

    private struct PaneReadEnvelope: Decodable {
        struct ReadBody: Decodable {
            var text: String?
        }
        struct ResultBody: Decodable {
            var read: ReadBody?
            var text: String?
        }

        var result: ResultBody?
        var read: ReadBody?
        var text: String?

        var resolvedText: String? {
            result?.read?.text ?? result?.text ?? read?.text ?? text
        }
    }

    private static let ansiEscapeRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\u001B(?:\[[0-9;?]*[ -/]*[@-~]|\][^\u0007\u001B]*(?:\u0007|\u001B\\))"#
    )

    private static func stripANSI(_ text: String) -> String {
        guard let regex = ansiEscapeRegex, text.contains("\u{1B}") else {
            return text
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "")
    }

    private static func unwrapPaneReadText(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{"),
           let data = trimmed.data(using: .utf8),
           let envelope = try? JSONDecoder().decode(PaneReadEnvelope.self, from: data),
           let extracted = envelope.resolvedText {
            return extracted
        }
        return text
    }

    private static func matchesModeBadge(_ cleaned: String, token: String) -> Bool {
        if cleaned == token { return true }
        guard cleaned.hasPrefix(token) else { return false }
        let suffix = cleaned.dropFirst(token.count)
        return suffix.hasPrefix("[")
            || suffix.hasPrefix(" [")
            || suffix.hasPrefix("(")
            || suffix.hasPrefix(" (")
    }

    /// Parses the bottom 4 non-empty visible lines of `herdr pane read --source visible --lines 10 <paneID>`
    /// to detect execution mode (`auto`, `accept-edits`, `plan`, `bypass`, or explicit `manual review` with
    /// `mode = nil, modeFound = true`), statusline account short name, and any `[Approval required]` prompt.
    public static func parsePaneStatusSnapshot(
        _ text: String
    ) -> (mode: String?, modeFound: Bool, accountShortName: String?, approvalPending: Bool) {
        let plain = stripANSI(unwrapPaneReadText(text))
        let nonEmptyLines = plain
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var approvalPending = false
        var detectedMode: String?
        var foundMode = false
        var accountShortName: String?

        for trimmed in nonEmptyLines.suffix(4).reversed() {
            if trimmed.range(of: "[approval required]", options: .caseInsensitive) != nil {
                approvalPending = true
            }

            if !foundMode {
                let hasDot = trimmed.contains("·")
                let segments = hasDot
                    ? trimmed.components(separatedBy: "·").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    : [trimmed]

                for segment in segments {
                    let cleaned = String(segment.drop(while: { !$0.isLetter && !$0.isNumber }))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .lowercased()
                    if cleaned.isEmpty { continue }

                    if matchesModeBadge(cleaned, token: "auto mode") {
                        detectedMode = "auto"
                        foundMode = true
                        break
                    }
                    if matchesModeBadge(cleaned, token: "accept edits") {
                        detectedMode = "accept-edits"
                        foundMode = true
                        break
                    }
                    if matchesModeBadge(cleaned, token: "bypass!") {
                        detectedMode = "bypass"
                        foundMode = true
                        break
                    }
                    if matchesModeBadge(cleaned, token: "manual review") {
                        detectedMode = nil
                        foundMode = true
                        break
                    }
                    if matchesModeBadge(cleaned, token: "plan")
                        || matchesModeBadge(cleaned, token: "plan mode") {
                        detectedMode = "plan"
                        foundMode = true
                        break
                    }
                }
            }

            if accountShortName == nil, let range = trimmed.range(of: "account:", options: .caseInsensitive) {
                let after = trimmed[range.upperBound...].drop(while: { $0.isWhitespace })
                let stopChars = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "(·|,)"))
                let name = String(after.prefix(while: { ch in
                    ch.unicodeScalars.allSatisfy { !stopChars.contains($0) }
                }))
                if !name.isEmpty {
                    accountShortName = name
                }
            }
        }

        return (mode: detectedMode, modeFound: foundMode, accountShortName: accountShortName, approvalPending: approvalPending)
    }

    public static func resolveExecutable(
        explicitURL: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL? {
        let fm = FileManager.default
        if let explicitURL {
            return fm.isExecutableFile(atPath: explicitURL.path) ? explicitURL : nil
        }
        let fixedCandidates = [
            "/opt/homebrew/opt/herdr/bin/herdr",
            "/opt/homebrew/bin/herdr",
            "/usr/local/bin/herdr",
        ]
        var seen: Set<String> = []
        for path in fixedCandidates where seen.insert(path).inserted {
            if fm.isExecutableFile(atPath: path) {
                return URL(fileURLWithPath: path)
            }
        }
        let pathDirs = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        for dir in pathDirs where !dir.isEmpty {
            let candidate = URL(fileURLWithPath: dir).appendingPathComponent("herdr").path
            if seen.insert(candidate).inserted && fm.isExecutableFile(atPath: candidate) {
                return URL(fileURLWithPath: candidate)
            }
        }
        return nil
    }

    private struct AgentListEnvelope: Decodable {
        struct ResultBody: Decodable {
            var agents: [RawAgent]?
        }

        struct RawAgent: Decodable {
            struct Session: Decodable {
                var value: String?
            }

            var paneID: String?
            var agent: String?
            var cwd: String?
            var pid: Int32?
            var agentStatus: String?
            var status: String?
            var state: String?
            var activity: String?
            var hasPendingInput: Bool?
            var pendingInput: Bool?
            var pendingApproval: Bool?
            var hasDraft: Bool?
            var streaming: Bool?
            var accountEmail: String?
            var email: String?
            var agentSession: Session?

            enum CodingKeys: String, CodingKey {
                case paneID = "pane_id"
                case agent
                case cwd
                case pid
                case agentStatus = "agent_status"
                case status
                case state
                case activity
                case hasPendingInput = "has_pending_input"
                case pendingInput = "pending_input"
                case pendingApproval = "pending_approval"
                case hasDraft = "has_draft"
                case streaming
                case accountEmail = "account_email"
                case email
                case agentSession = "agent_session"
            }
        }

        var result: ResultBody?
    }

    public static func parseAgyPanes(from data: Data) -> [AntigravityHerdrPane] {
        decodeAgyPanes(from: data) ?? []
    }

    private static func decodeAgyPanes(from data: Data) -> [AntigravityHerdrPane]? {
        guard !data.isEmpty,
              let envelope = try? JSONDecoder().decode(AgentListEnvelope.self, from: data),
              let agents = envelope.result?.agents else {
            return nil
        }
        var seen: Set<String> = []
        var panes: [AntigravityHerdrPane] = []
        for item in agents {
            guard item.agent?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "agy" else {
                continue
            }
            guard let rawPaneID = item.paneID?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawPaneID.isEmpty,
                  seen.insert(rawPaneID).inserted else {
                continue
            }
            let rawConv = item.agentSession?.value?.trimmingCharacters(in: .whitespacesAndNewlines)
            let convID = (rawConv?.isEmpty == false) ? rawConv : nil
            let rawCwd = item.cwd?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cwd = (rawCwd?.isEmpty == false) ? rawCwd : nil
            let status = [item.agentStatus, item.status, item.state, item.activity]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
            let pending = (item.hasPendingInput == true)
                || (item.pendingInput == true)
                || (item.pendingApproval == true)
                || (item.hasDraft == true)
                || (item.streaming == true)
            let rawEmail = (item.accountEmail ?? item.email)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let email = (rawEmail?.isEmpty == false) ? rawEmail : nil

            panes.append(AntigravityHerdrPane(
                paneID: rawPaneID,
                conversationID: convID,
                cwd: cwd,
                pid: item.pid,
                status: status,
                hasPendingInput: pending,
                accountEmail: email
            ))
        }
        return panes
    }

    static func resumeArguments(conversationID: String?, executionMode: String? = nil) -> [String]? {
        guard let raw = conversationID?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        var args = ["--conversation=\(raw)"]
        switch executionMode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case let mode? where ["auto", "accept-edits", "plan"].contains(mode):
            args += ["--mode", mode]
        case "bypass":
            args.append("--dangerously-skip-permissions")
        default:
            break
        }
        return args
    }

    private static func makeEnvironment(from environment: [String: String], homeDirectory: URL) -> [String: String] {
        var env = CoreEnvironment.make(from: environment, home: homeDirectory.path)
        for key in ["HERDR_CONFIG_PATH", "HERDR_SOCKET", "XDG_RUNTIME_DIR"] {
            if let v = environment[key] { env[key] = v }
        }
        let extraDirs = [
            "/opt/homebrew/opt/herdr/bin",
            homeDirectory.appendingPathComponent(".gemini/antigravity-cli/bin").path,
        ]
        var pathParts = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        for dir in extraDirs.reversed() where !pathParts.contains(dir) {
            pathParts.insert(dir, at: 0)
        }
        env["PATH"] = pathParts.joined(separator: ":")
        return env
    }

    private static func extractErrorMessage(_ result: ProcessResult) -> String {
        let stderr = result.stderrText
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last { !$0.isEmpty }
        if let stderr { return stderr }
        let stdout = String(decoding: result.stdout, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last { !$0.isEmpty }
        return stdout ?? "exit status \(result.status)"
    }
}
