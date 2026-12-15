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

    public init(
        paneID: String,
        conversationID: String? = nil,
        cwd: String? = nil,
        pid: Int32? = nil,
        status: String? = nil,
        hasPendingInput: Bool = false,
        accountEmail: String? = nil
    ) {
        self.paneID = paneID
        self.conversationID = conversationID
        self.cwd = cwd
        self.pid = pid
        self.status = status
        self.hasPendingInput = hasPendingInput
        self.accountEmail = accountEmail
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
            return AntigravityHerdrInspection(
                available: true,
                panes: Self.parseAgyPanes(from: result.stdout),
                error: nil
            )
        } catch {
            return AntigravityHerdrInspection(available: false, panes: [], error: error.localizedDescription)
        }
    }

    /// Resumes only verified-idle panes that carry an exact conversation ID.
    /// Busy panes or panes without a conversation ID are never interrupted or guessed.
    public func resumeAgyPanes(_ panes: [AntigravityHerdrPane]) async -> AntigravityHerdrRestartResult {
        guard let herdr = binaryResolver() else {
            return AntigravityHerdrRestartResult()
        }
        guard !panes.isEmpty else {
            return AntigravityHerdrRestartResult()
        }

        var eligible: [AntigravityHerdrPane] = []
        var blocked: [AntigravityHerdrPaneFailure] = []
        var warnings: [String] = []

        for pane in panes {
            if let reason = pane.blockReason {
                blocked.append(AntigravityHerdrPaneFailure(pane: pane, reason: reason))
                warnings.append(reason)
            } else {
                eligible.append(pane)
            }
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

        // If any targeted eligible pane is still running agy, fall back to ctrl+d.
        if let remaining = await listAgyPanes(using: herdr) {
            let remainingIDs = Set(remaining.map(\.paneID))
            let stillRunning = eligible.filter { remainingIDs.contains($0.paneID) }
            if !stillRunning.isEmpty {
                for pane in stillRunning {
                    _ = try? await commandRunner(herdr, ["pane", "send-keys", pane.paneID, "ctrl+d"], commandTimeout)
                }
                await sleepHandler(fallbackExitDelay)
            }
        }

        // Relaunch agy with exact conversation ID in each eligible pane.
        var restarted: [AntigravityHerdrPane] = []
        var failed: [AntigravityHerdrPaneFailure] = []

        for pane in eligible {
            guard let cmd = Self.resumeCommand(conversationID: pane.conversationID) else {
                let reason = "Herdr pane \(pane.paneID) is missing an exact conversation ID"
                blocked.append(AntigravityHerdrPaneFailure(pane: pane, reason: reason))
                warnings.append(reason)
                continue
            }
            do {
                let res = try await commandRunner(herdr, ["pane", "run", pane.paneID, cmd], commandTimeout)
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
        return Self.parseAgyPanes(from: result.stdout)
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
        guard !data.isEmpty,
              let envelope = try? JSONDecoder().decode(AgentListEnvelope.self, from: data),
              let agents = envelope.result?.agents else {
            return []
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

    /// Builds an exact-ID resume command. Returns `nil` when `conversationID` is missing or empty
    /// so we never guess the latest conversation or launch a bare `agy` session.
    public static func resumeCommand(conversationID: String?) -> String? {
        guard let raw = conversationID?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        return "agy --resume \(shellQuoteIfNeeded(raw))"
    }

    private static func shellQuoteIfNeeded(_ value: String) -> String {
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._:@/-"))
        if value.unicodeScalars.allSatisfy({ safe.contains($0) }) {
            return value
        }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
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
