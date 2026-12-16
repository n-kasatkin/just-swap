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
    public var extraArgs: [String]
    public var workspaceID: String?
    public var tabLabel: String?

    public init(
        paneID: String,
        conversationID: String? = nil,
        cwd: String? = nil,
        pid: Int32? = nil,
        status: String? = nil,
        hasPendingInput: Bool = false,
        accountEmail: String? = nil,
        accountShortName: String? = nil,
        executionMode: String? = nil,
        extraArgs: [String] = [],
        workspaceID: String? = nil,
        tabLabel: String? = nil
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
        self.extraArgs = extraArgs
        self.workspaceID = workspaceID
        self.tabLabel = tabLabel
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
    func stopAgyPanes(_ panes: [AntigravityHerdrPane], allowInterruptWorking: Bool) async -> AntigravityHerdrRestartResult
    func launchAgyPanes(_ panes: [AntigravityHerdrPane]) async -> AntigravityHerdrRestartResult
    func waitForAgentReady(paneID: String, timeoutMs: Int) async -> Bool
    func submitPrompt(paneID: String, text: String) async throws
}

public extension AntigravityHerdrRestarting {
    func stopAgyPanes(
        _ panes: [AntigravityHerdrPane],
        allowInterruptWorking: Bool
    ) async -> AntigravityHerdrRestartResult {
        await stopAgyPanes(panes)
    }

    func waitForAgentReady(paneID: String, timeoutMs: Int) async -> Bool {
        true
    }

    func submitPrompt(paneID: String, text: String) async throws {}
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
        exitDelay: Duration = .milliseconds(1000),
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
                let extraArgs = await readPaneExtraArgs(paneID: panes[idx].paneID, pid: panes[idx].pid, using: herdr)
                if !extraArgs.isEmpty {
                    panes[idx].extraArgs = extraArgs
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

    /// The successful panes are stopped and carry their last observed execution mode and flags.
    public func stopAgyPanes(_ panes: [AntigravityHerdrPane]) async -> AntigravityHerdrRestartResult {
        await stopAgyPanes(panes, allowInterruptWorking: false)
    }

    /// Stops targeted Herdr `agy` panes and captures their execution mode and preserved CLI flags.
    /// When `allowInterruptWorking` is `false`, only verified-idle panes without pending input or
    /// approval prompts are eligible. When `allowInterruptWorking` is `true` (emergency quota
    /// interrupts only), working panes with an exact conversation ID are also eligible.
    public func stopAgyPanes(
        _ panes: [AntigravityHerdrPane],
        allowInterruptWorking: Bool = false
    ) async -> AntigravityHerdrRestartResult {
        guard !panes.isEmpty else { return AntigravityHerdrRestartResult() }
        guard let herdr = binaryResolver(), let live = await listAgyPanes(using: herdr) else {
            return Self.unavailable(panes)
        }

        var eligible: [AntigravityHerdrPane] = []
        var blocked: [AntigravityHerdrPaneFailure] = []
        var warnings: [String] = []

        for pane in panes {
            if !allowInterruptWorking {
                if let reason = pane.blockReason {
                    blocked.append(AntigravityHerdrPaneFailure(pane: pane, reason: reason))
                    warnings.append(reason)
                    continue
                }
            } else if !pane.hasExactConversationID {
                let reason = "Herdr pane \(pane.paneID) is missing an exact conversation ID"
                blocked.append(AntigravityHerdrPaneFailure(pane: pane, reason: reason))
                warnings.append(reason)
                continue
            }

            var candidate = pane
            guard let livePane = live.first(where: {
                $0.paneID == pane.paneID
                    && $0.conversationID == pane.conversationID
                    && (allowInterruptWorking || $0.isVerifiedIdle)
            }) else {
                let reason = allowInterruptWorking
                    ? "Cannot verify active conversation in Herdr pane \(pane.paneID)"
                    : "Cannot verify idle conversation in Herdr pane \(pane.paneID)"
                blocked.append(AntigravityHerdrPaneFailure(pane: pane, reason: reason))
                warnings.append(reason)
                continue
            }

            if candidate.cwd == nil { candidate.cwd = livePane.cwd }
            if candidate.workspaceID == nil { candidate.workspaceID = livePane.workspaceID }
            if candidate.tabLabel == nil { candidate.tabLabel = livePane.tabLabel }

            let snapshot = await readPaneSnapshot(paneID: candidate.paneID, using: herdr)
            if !allowInterruptWorking && snapshot == nil {
                let reason = "Cannot verify idle conversation in Herdr pane \(pane.paneID)"
                blocked.append(AntigravityHerdrPaneFailure(pane: pane, reason: reason))
                warnings.append(reason)
                continue
            }
            if let snapshot {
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
            }
            let observedArgs = await readPaneExtraArgs(
                paneID: candidate.paneID,
                pid: livePane.pid ?? candidate.pid,
                using: herdr
            )
            if !observedArgs.isEmpty {
                candidate.extraArgs = observedArgs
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

        // Exit agy cleanly back to the shell prompt.
        for pane in eligible {
            _ = try? await commandRunner(herdr, ["pane", "send-keys", pane.paneID, "ctrl+c"], commandTimeout)
        }
        await sleepHandler(interruptDelay)

        for pane in eligible {
            _ = try? await commandRunner(herdr, ["pane", "send-keys", pane.paneID, "ctrl+c"], commandTimeout)
        }
        await sleepHandler(exitDelay)

        var confirmedExitedIDs: Set<String> = []

        // If any targeted eligible pane is still listed in `herdr agent list`, fall back to ctrl+d
        // ONLY when `herdr pane process-info` explicitly confirms `agy` is still in the foreground
        // (never send ctrl+d to an interactive shell like zsh/bash/fish, which would close the pane).
        if let remaining = await listAgyPanes(using: herdr) {
            let remainingIDs = Set(remaining.map(\.paneID))
            for pane in eligible where !remainingIDs.contains(pane.paneID) {
                confirmedExitedIDs.insert(pane.paneID)
            }
            let stillRunning = eligible.filter { remainingIDs.contains($0.paneID) }
            if !stillRunning.isEmpty {
                var sentCtrlD = false
                for pane in stillRunning {
                    if await isAgyStillForeground(paneID: pane.paneID, using: herdr) {
                        _ = try? await commandRunner(herdr, ["pane", "send-keys", pane.paneID, "ctrl+d"], commandTimeout)
                        sentCtrlD = true
                    }
                }
                if sentCtrlD {
                    await sleepHandler(fallbackExitDelay)
                }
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
            guard let args = Self.resumeArguments(
                conversationID: pane.conversationID,
                executionMode: pane.executionMode,
                extraArgs: pane.extraArgs
            ) else {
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
                } else if Self.isPaneNotFoundError(res),
                          let newPaneID = await recreatePane(for: pane, using: herdr) {
                    await sleepHandler(fallbackExitDelay)
                    let retryName = "agy-" + UUID().uuidString.prefix(8).lowercased()
                    let retryStart = ["agent", "start", retryName, "--kind", "agy", "--pane", newPaneID, "--"]
                    let retryRes = try await commandRunner(herdr, retryStart + args, max(commandTimeout, 35))
                    if retryRes.status == 0 {
                        var updatedPane = pane
                        updatedPane.paneID = newPaneID
                        restarted.append(updatedPane)
                    } else {
                        let detail = Self.extractErrorMessage(retryRes)
                        let msg = "Failed to resume agy in recreated Herdr pane \(newPaneID) (was \(pane.paneID)): \(detail)"
                        failed.append(AntigravityHerdrPaneFailure(pane: pane, reason: msg))
                        warnings.append(msg)
                    }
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

    public func waitForAgentReady(paneID: String, timeoutMs: Int) async -> Bool {
        guard let herdr = binaryResolver() else { return false }
        let clampedMs = max(1, timeoutMs)
        let runnerTimeout = max(commandTimeout, Double(clampedMs) / 1000.0 + 5.0)
        guard let result = try? await commandRunner(
            herdr,
            ["agent", "wait", paneID, "--until", "idle", "--until", "done", "--timeout", String(clampedMs)],
            runnerTimeout
        ) else {
            return false
        }
        return result.status == 0
    }

    public func submitPrompt(paneID: String, text: String) async throws {
        guard let herdr = binaryResolver() else {
            throw AntigravityError.cliNotFound("herdr binary not found")
        }
        let result = try await commandRunner(
            herdr,
            ["agent", "prompt", paneID, text],
            max(commandTimeout, 15.0)
        )
        guard result.status == 0 else {
            throw AntigravityError.cliFailed(status: result.status, message: Self.extractErrorMessage(result))
        }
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

    /// Parses the bottom 6 non-empty visible lines of `herdr pane read --source visible --lines 10 <paneID>`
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

        for trimmed in nonEmptyLines.suffix(6).reversed() {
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
            var workspaceID: String?
            var terminalTitleStripped: String?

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
                case workspaceID = "workspace_id"
                case terminalTitleStripped = "terminal_title_stripped"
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
            let rawWorkspaceID = item.workspaceID?.trimmingCharacters(in: .whitespacesAndNewlines)
            let workspaceID = (rawWorkspaceID?.isEmpty == false) ? rawWorkspaceID : nil
            let rawTabLabel = item.terminalTitleStripped?.trimmingCharacters(in: .whitespacesAndNewlines)
            let tabLabel = (rawTabLabel?.isEmpty == false) ? rawTabLabel : nil

            panes.append(AntigravityHerdrPane(
                paneID: rawPaneID,
                conversationID: convID,
                cwd: cwd,
                pid: item.pid,
                status: status,
                hasPendingInput: pending,
                accountEmail: email,
                workspaceID: workspaceID,
                tabLabel: tabLabel
            ))
        }
        return panes
    }

    private struct ParsedProcessInfo {
        var hasForegroundInfo: Bool
        var agyForeground: Bool
        var args: [String]?
        var commandLine: String?
        var pid: Int32?
    }

    private func isAgyStillForeground(paneID: String, using herdr: URL) async -> Bool {
        let timeout = min(commandTimeout, 2.0)
        guard let info = try? await commandRunner(herdr, ["pane", "process-info", "--pane", paneID], timeout),
              info.status == 0 else {
            return false
        }
        return Self.parseProcessInfo(from: info.stdout).agyForeground
    }

    private func recreatePane(for pane: AntigravityHerdrPane, using herdr: URL) async -> String? {
        var createArgs = ["tab", "create", "--no-focus"]
        if let ws = pane.workspaceID?.trimmingCharacters(in: .whitespacesAndNewlines), !ws.isEmpty {
            createArgs += ["--workspace", ws]
        }
        if let cwd = pane.cwd?.trimmingCharacters(in: .whitespacesAndNewlines), !cwd.isEmpty {
            createArgs += ["--cwd", cwd]
        }
        if let label = pane.tabLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            createArgs += ["--label", label]
        }
        guard let res = try? await commandRunner(herdr, createArgs, max(commandTimeout, 10)),
              res.status == 0 else {
            return nil
        }
        return Self.parseCreatedPaneID(from: res.stdout)
    }

    private static func isPaneNotFoundError(_ result: ProcessResult) -> Bool {
        let combined = (result.stderrText + "\n" + String(decoding: result.stdout, as: UTF8.self)).lowercased()
        return combined.contains("agent_pane_not_found")
            || combined.contains("pane_not_found")
            || (combined.contains("pane") && combined.contains("not found"))
    }

    private static func parseCreatedPaneID(from data: Data) -> String? {
        guard !data.isEmpty,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let result = root["result"] as? [String: Any] else {
            return nil
        }
        let candidates: [String?] = [
            (result["root_pane"] as? [String: Any])?["pane_id"] as? String,
            result["pane_id"] as? String,
            (result["pane"] as? [String: Any])?["pane_id"] as? String,
        ]
        for raw in candidates {
            if let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    private func readPaneExtraArgs(paneID: String, pid: Int32?, using herdr: URL) async -> [String] {
        let timeout = min(commandTimeout, 2.0)
        var resolvedPID = pid

        if let info = try? await commandRunner(herdr, ["pane", "process-info", "--pane", paneID], timeout),
           info.status == 0 {
            let parsed = Self.parseProcessInfo(from: info.stdout)
            if let args = parsed.args {
                return Self.extractPreservedFlags(fromArguments: args)
            }
            if let cmdline = parsed.commandLine {
                return Self.extractPreservedFlags(fromCommandLine: cmdline)
            }
            if parsed.hasForegroundInfo {
                return []
            }
            if resolvedPID == nil {
                resolvedPID = parsed.pid
            }
        }

        guard let targetPID = resolvedPID, targetPID > 0 else { return [] }
        guard let psResult = try? await commandRunner(
            URL(fileURLWithPath: "/bin/ps"),
            ["-p", String(targetPID), "-o", "args="],
            timeout
        ), psResult.status == 0 else {
            return []
        }
        let line = String(decoding: psResult.stdout, as: UTF8.self)
        return Self.extractPreservedFlags(fromCommandLine: line)
    }

    private static func isAgyBinaryName(_ raw: String?) -> Bool {
        guard let raw else { return false }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let base = URL(fileURLWithPath: trimmed).lastPathComponent.lowercased()
        return base == "agy" || base == "antigravity"
    }

    private static func isAgyProcessDict(_ dict: [String: Any]) -> Bool {
        if isAgyBinaryName(dict["argv0"] as? String) || isAgyBinaryName(dict["name"] as? String) {
            return true
        }
        for key in ["argv", "args", "command_args"] {
            if let arr = dict[key] as? [String], isAgyBinaryName(arr.first) {
                return true
            }
        }
        for key in ["cmdline", "command_line", "command"] {
            if let arr = dict[key] as? [String], isAgyBinaryName(arr.first) {
                return true
            }
            if let str = dict[key] as? String, isAgyBinaryName(tokenizeCommandLine(str).first) {
                return true
            }
        }
        return false
    }

    private static func extractProcessFields(from dict: [String: Any]) -> (args: [String]?, commandLine: String?, pid: Int32?) {
        var foundArgs: [String]?
        var foundCommandLine: String?
        var foundPID: Int32?

        for key in ["argv", "args", "command_args"] {
            if let arr = dict[key] as? [String], !arr.isEmpty {
                foundArgs = arr
                break
            }
        }
        for key in ["cmdline", "command_line", "command"] {
            if let arr = dict[key] as? [String], !arr.isEmpty, foundArgs == nil {
                foundArgs = arr
                break
            }
            if let str = dict[key] as? String, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                foundCommandLine = str
                break
            }
        }
        for key in ["pid", "foreground_pid"] {
            if let num = dict[key] as? NSNumber {
                foundPID = num.int32Value
                break
            }
        }
        return (foundArgs, foundCommandLine, foundPID)
    }

    private static func parseProcessInfo(from data: Data) -> ParsedProcessInfo {
        guard !data.isEmpty,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return ParsedProcessInfo(hasForegroundInfo: false, agyForeground: false, args: nil, commandLine: nil, pid: nil)
        }

        // Primary live Herdr schema: result.process_info.foreground_processes
        var containers: [[String: Any]] = []
        if let result = root["result"] as? [String: Any] {
            if let processInfo = result["process_info"] as? [String: Any] {
                containers.append(processInfo)
            }
            containers.append(result)
        }
        if let processInfo = root["process_info"] as? [String: Any] {
            containers.append(processInfo)
        }
        containers.append(root)

        for container in containers {
            if let foregroundList = container["foreground_processes"] as? [[String: Any]] {
                if let agyProc = foregroundList.first(where: isAgyProcessDict) {
                    let fields = extractProcessFields(from: agyProc)
                    return ParsedProcessInfo(
                        hasForegroundInfo: true,
                        agyForeground: true,
                        args: fields.args,
                        commandLine: fields.commandLine,
                        pid: fields.pid
                    )
                }
                return ParsedProcessInfo(
                    hasForegroundInfo: true,
                    agyForeground: false,
                    args: nil,
                    commandLine: nil,
                    pid: nil
                )
            }
        }

        // Fallback for legacy single-object shapes (e.g. result.foreground_process).
        var dicts: [[String: Any]] = []
        if let result = root["result"] as? [String: Any] {
            for key in ["foreground_process", "process", "process_info", "agent_process"] {
                if let nested = result[key] as? [String: Any] {
                    dicts.append(nested)
                }
            }
            dicts.append(result)
        }
        dicts.append(root)

        var foundArgs: [String]?
        var foundCommandLine: String?
        var foundPID: Int32?
        var agyForeground = false

        for dict in dicts {
            if isAgyProcessDict(dict) {
                agyForeground = true
            }
            let fields = extractProcessFields(from: dict)
            if foundArgs == nil { foundArgs = fields.args }
            if foundCommandLine == nil { foundCommandLine = fields.commandLine }
            if foundPID == nil { foundPID = fields.pid }
        }
        let hasInfo = foundArgs != nil || foundCommandLine != nil || foundPID != nil
        return ParsedProcessInfo(
            hasForegroundInfo: hasInfo,
            agyForeground: agyForeground,
            args: foundArgs,
            commandLine: foundCommandLine,
            pid: foundPID
        )
    }

    /// Extracts preserved `agy` session flags (`--model`, `--effort`, repeatable `--add-dir`)
    /// from a shell command line while ignoring flags already managed by resume (`--conversation`,
    /// `-r`, `--resume`, `--mode`, `--dangerously-skip-permissions`).
    public static func extractPreservedFlags(fromCommandLine commandLine: String) -> [String] {
        extractPreservedFlags(fromArguments: tokenizeCommandLine(commandLine))
    }

    /// Extracts preserved `agy` session flags (`--model`, `--effort`, repeatable `--add-dir`)
    /// from an argument vector while ignoring flags already managed by resume.
    public static func extractPreservedFlags(fromArguments args: [String]) -> [String] {
        var model: String?
        var effort: String?
        var addDirs: [String] = []

        var i = 0
        while i < args.count {
            let token = args[i]
            if token == "--model" {
                if i + 1 < args.count, !args[i + 1].isEmpty, !args[i + 1].hasPrefix("--") {
                    model = args[i + 1]
                    i += 2
                    continue
                }
            } else if token.hasPrefix("--model=") {
                let value = String(token.dropFirst("--model=".count))
                if !value.isEmpty { model = value }
            } else if token == "--effort" {
                if i + 1 < args.count, !args[i + 1].isEmpty, !args[i + 1].hasPrefix("--") {
                    effort = args[i + 1]
                    i += 2
                    continue
                }
            } else if token.hasPrefix("--effort=") {
                let value = String(token.dropFirst("--effort=".count))
                if !value.isEmpty { effort = value }
            } else if token == "--add-dir" {
                if i + 1 < args.count, !args[i + 1].isEmpty, !args[i + 1].hasPrefix("--") {
                    addDirs.append(args[i + 1])
                    i += 2
                    continue
                }
            } else if token.hasPrefix("--add-dir=") {
                let value = String(token.dropFirst("--add-dir=".count))
                if !value.isEmpty { addDirs.append(value) }
            } else if token == "--conversation" || token == "-r" || token == "--resume" || token == "--mode" {
                // Skip managed flag and its separate value token so its value cannot be misread.
                if i + 1 < args.count, !args[i + 1].hasPrefix("-") {
                    i += 2
                    continue
                }
            }
            i += 1
        }

        var preserved: [String] = []
        if let model {
            preserved += ["--model", model]
        }
        if let effort {
            preserved += ["--effort", effort]
        }
        for dir in addDirs {
            preserved += ["--add-dir", dir]
        }
        return preserved
    }

    private static func tokenizeCommandLine(_ commandLine: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var quote: Character?
        var escaped = false

        for ch in commandLine {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if let q = quote {
                if ch == "\\" && q == "\"" {
                    escaped = true
                } else if ch == q {
                    quote = nil
                } else {
                    current.append(ch)
                }
                continue
            }
            if ch == "\\" {
                escaped = true
            } else if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch.isWhitespace {
                if !current.isEmpty {
                    tokens.append(current)
                    current.removeAll(keepingCapacity: true)
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    static func resumeArguments(
        conversationID: String?,
        executionMode: String? = nil,
        extraArgs: [String] = []
    ) -> [String]? {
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
        args += extractPreservedFlags(fromArguments: extraArgs)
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
