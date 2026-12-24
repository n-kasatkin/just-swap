import Darwin
import Foundation

// MARK: - Types & Protocol

enum HerdrPromptError: Error {
    case blocked
    case retryable(String)
}

public struct AntigravityBackgroundWork: Sendable {
    var schedules: [AntigravitySchedule] = []
    var commands: [String] = []
    var blockReason: String?
}

public struct AntigravityHerdrPane: Sendable, Equatable, Codable {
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
    public var isQuotaBlocked: Bool
    var modeExplicitlyManual: Bool?
    var schedules: [AntigravitySchedule]?
    // Only coordinated switches journal work for continuation. Standalone restarts leave this nil.
    var interruptedCommands: [String]?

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
        tabLabel: String? = nil,
        isQuotaBlocked: Bool = false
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
        self.isQuotaBlocked = isQuotaBlocked
    }

    enum CodingKeys: String, CodingKey {
        case paneID, conversationID, cwd, pid, status, hasPendingInput
        case accountEmail, accountShortName, executionMode, extraArgs
        case workspaceID, tabLabel, isQuotaBlocked, modeExplicitlyManual, schedules, interruptedCommands
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        paneID = try c.decode(String.self, forKey: .paneID)
        conversationID = try c.decodeIfPresent(String.self, forKey: .conversationID)
        cwd = try c.decodeIfPresent(String.self, forKey: .cwd)
        pid = try c.decodeIfPresent(Int32.self, forKey: .pid)
        status = try c.decodeIfPresent(String.self, forKey: .status)
        hasPendingInput = try c.decodeIfPresent(Bool.self, forKey: .hasPendingInput) ?? false
        accountEmail = try c.decodeIfPresent(String.self, forKey: .accountEmail)
        accountShortName = try c.decodeIfPresent(String.self, forKey: .accountShortName)
        executionMode = try c.decodeIfPresent(String.self, forKey: .executionMode)
        extraArgs = try c.decodeIfPresent([String].self, forKey: .extraArgs) ?? []
        workspaceID = try c.decodeIfPresent(String.self, forKey: .workspaceID)
        tabLabel = try c.decodeIfPresent(String.self, forKey: .tabLabel)
        isQuotaBlocked = try c.decodeIfPresent(Bool.self, forKey: .isQuotaBlocked) ?? false
        modeExplicitlyManual = try c.decodeIfPresent(Bool.self, forKey: .modeExplicitlyManual)
        schedules = try c.decodeIfPresent([AntigravitySchedule].self, forKey: .schedules)
        interruptedCommands = try c.decodeIfPresent([String].self, forKey: .interruptedCommands)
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

    /// Set when the session comes back in manual review because its screen showed no mode.
    var modeWarning: String? {
        guard executionMode == nil, modeExplicitlyManual != true else { return nil }
        return "Herdr pane \(paneID) shows no clear mode, so its session comes back in manual review"
    }

    /// The latest look decides, also one that finds no mode.
    mutating func setMode(_ mode: String?, found: Bool) {
        executionMode = mode
        modeExplicitlyManual = found && mode == nil
    }

    /// Non-nil when this pane cannot be safely resumed automatically.
    public var blockReason: String? {
        if hasPendingInput {
            return "Herdr pane \(paneID) has pending input or approval"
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
    func supportsExactResume() async -> Bool
    func backgroundWork(in pane: AntigravityHerdrPane) async -> AntigravityBackgroundWork
    func hasReplacement(for schedule: AntigravitySchedule) async throws -> Bool
    /// The conversation open in an agy process and when that process started.
    func session(pid: Int32) async -> (conversationID: String?, startedAt: Date?)
    func resumeAgyPanes(_ panes: [AntigravityHerdrPane]) async -> AntigravityHerdrRestartResult
    func stopAgyPanes(_ panes: [AntigravityHerdrPane]) async -> AntigravityHerdrRestartResult
    func stopAgyPanes(_ panes: [AntigravityHerdrPane], allowInterruptWorking: Bool) async -> AntigravityHerdrRestartResult
    func stopAgyPanes(
        _ panes: [AntigravityHerdrPane],
        allowInterruptWorking: Bool,
        shouldEscalate: @escaping @Sendable () async -> Bool
    ) async -> AntigravityHerdrRestartResult
    func launchAgyPanes(_ panes: [AntigravityHerdrPane]) async -> AntigravityHerdrRestartResult
    func waitForAgentReady(paneID: String, timeoutMs: Int) async -> Bool
    func submitPrompt(paneID: String, text: String) async throws
}

public extension AntigravityHerdrRestarting {
    func supportsExactResume() async -> Bool { true }
    func session(pid: Int32) async -> (conversationID: String?, startedAt: Date?) { (nil, nil) }

    func stopAgyPanes(
        _ panes: [AntigravityHerdrPane],
        allowInterruptWorking: Bool
    ) async -> AntigravityHerdrRestartResult {
        await stopAgyPanes(panes)
    }

    func stopAgyPanes(
        _ panes: [AntigravityHerdrPane],
        allowInterruptWorking: Bool,
        shouldEscalate: @escaping @Sendable () async -> Bool
    ) async -> AntigravityHerdrRestartResult {
        await stopAgyPanes(panes, allowInterruptWorking: allowInterruptWorking)
    }
}

// MARK: - Live Herdr Restarter

public struct AntigravityHerdrRestarter: AntigravityHerdrRestarting, Sendable {
    public typealias CommandRunner = @Sendable (_ executable: URL, _ args: [String], _ timeout: TimeInterval) async throws -> ProcessResult
    public typealias SleepHandler = @Sendable (_ duration: Duration) async -> Void
    public typealias BinaryResolver = @Sendable () -> URL?

    private let binaryResolver: BinaryResolver
    private let agy: AntigravityCLI
    private let cliDirectory: URL
    private let commandRunner: CommandRunner
    private let sleepHandler: SleepHandler
    private let interruptDelay: Duration
    private let exitDelay: Duration
    private let fallbackExitDelay: Duration
    private let exitPollAttempts: Int
    private let exitPollInterval: Duration
    private let commandTimeout: TimeInterval
    private let usesDefaultCommandRunner: Bool
    private let resumeFlagCache = ResumeFlagCache()

    private final class ResumeFlagCache: @unchecked Sendable {
        struct Key: Equatable {
            let path: String
            let fileSize: UInt64
            let modificationDate: Date
        }

        private let lock = NSLock()
        private var key: Key?
        private var flag: String?

        func lookup(_ candidate: Key) -> String? {
            lock.lock()
            defer { lock.unlock() }
            guard key == candidate else { return nil }
            return flag
        }

        func store(_ value: String, for candidate: Key) {
            lock.lock()
            defer { lock.unlock() }
            key = candidate
            flag = value
        }
    }

    enum ProcessIdentity: Sendable, Equatable {
        case running(path: String, seconds: UInt64, microseconds: UInt64)
        case exited
        case unknown
    }

    var processIdentity: @Sendable (Int32) -> ProcessIdentity = { pid in
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else {
            return Darwin.kill(pid, 0) == -1 && errno == ESRCH ? .exited : .unknown
        }
        let capacity = UInt32(MAXPATHLEN) * 4
        var path = [UInt8](repeating: 0, count: Int(capacity))
        guard info.pbi_pid == UInt32(pid), info.pbi_start_tvsec > 0,
              proc_pidpath(pid, &path, capacity) > 0,
              let executable = String(bytes: path.prefix { $0 != 0 }, encoding: .utf8) else { return .unknown }
        return .running(path: executable, seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
    }
    var sendSignal: @Sendable (Int32, Int32) -> Bool = { Darwin.kill($0, $1) == 0 }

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
        exitPollAttempts: Int = 25,
        exitPollInterval: Duration = .milliseconds(500),
        commandTimeout: TimeInterval = 5.0
    ) {
        let env = Self.makeEnvironment(from: environment, homeDirectory: homeDirectory)
        agy = AntigravityCLI(environment: environment, homeDirectory: homeDirectory)
        cliDirectory = homeDirectory.appendingPathComponent(".gemini/antigravity-cli", isDirectory: true)
        if let binaryResolver {
            self.binaryResolver = binaryResolver
        } else {
            self.binaryResolver = {
                Self.resolveExecutable(explicitURL: binaryURL, environment: env)
            }
        }
        self.usesDefaultCommandRunner = (commandRunner == nil)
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
            guard var panes = Self.decodeAgyPanes(from: result.stdout) else {
                return AntigravityHerdrInspection(error: "Invalid Herdr agent list")
            }
            for idx in panes.indices {
                if let snapshot = await readPaneSnapshotDetails(paneID: panes[idx].paneID, using: herdr) {
                    panes[idx].setMode(snapshot.mode, found: snapshot.modeFound)
                    if snapshot.approvalPending {
                        panes[idx].hasPendingInput = true
                    }
                    if snapshot.quotaBlocked && !snapshot.approvalPending
                        && Self.isQuotaMenuStatus(panes[idx].status, hasPendingInput: panes[idx].hasPendingInput) {
                        panes[idx].isQuotaBlocked = true
                    }
                    if panes[idx].accountShortName == nil, let shortName = snapshot.accountShortName {
                        panes[idx].accountShortName = shortName
                    }
                }
                if let process = await readPaneProcess(panes[idx], using: herdr) {
                    panes[idx].extraArgs = process.flags
                    panes[idx].pid = process.pid
                    panes[idx].conversationID = process.conversationID
                }
            }
            resolveParentConversations(in: &panes)
            return AntigravityHerdrInspection(available: true, panes: panes)
        } catch {
            return AntigravityHerdrInspection(available: false, panes: [], error: error.localizedDescription)
        }
    }

    public func backgroundWork(in pane: AntigravityHerdrPane) -> AntigravityBackgroundWork {
        let unverifiable = AntigravityBackgroundWork(blockReason: "Cannot verify background tasks in Herdr pane \(pane.paneID)")
        guard let root = pane.conversationID else { return unverifiable }
        var pending = [root]
        var checked = Set<String>()
        var result = AntigravityBackgroundWork()
        while let id = pending.popLast() {
            guard checked.insert(id).inserted else { continue }
            do {
                let work = try AntigravitySchedule.inspect(cliDirectory: cliDirectory, conversationID: id)
                result.schedules += work.schedules
                result.commands += work.commands
            } catch let error as CocoaError
                where (error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile) && id != root {
                // Compacted or deleted subagent conversation DBs should not permanently block restarting the root pane.
            } catch {
                return unverifiable
            }
            let path = "\(cliDirectory.path)/brain/\(id)/.system_generated/subagents"
            do {
                for name in try FileManager.default.contentsOfDirectory(atPath: path) where name.hasSuffix(".json") {
                    pending.append(String(name.dropLast(5)))
                }
            } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
                // Conversations without subagents have no subagents directory.
            } catch {
                return unverifiable
            }
        }
        return result
    }

    public func hasReplacement(for schedule: AntigravitySchedule) throws -> Bool {
        try AntigravitySchedule.hasReplacement(for: schedule, cliDirectory: cliDirectory)
    }

    // Only interrupt timers already saved by the coordinator. A tick during preflight
    // changes the remaining count and requires a fresh snapshot.
    func backgroundWorkBlockReason(_ pane: inout AntigravityHerdrPane, beforeStop: Bool = false) -> String? {
        let work = backgroundWork(in: pane)
        if let reason = work.blockReason { return reason }
        if !work.commands.isEmpty {
            guard let captured = pane.interruptedCommands else {
                return "Background commands are still running in Herdr pane \(pane.paneID)"
            }
            // A subagent may start another command between preflight and shutdown.
            pane.interruptedCommands = Set(captured).union(work.commands).sorted()
        }
        let saved = pane.schedules ?? []
        // New conversation messages change the replacement watermark, not the timer.
        let unchanged = work.schedules.allSatisfy { task in
            saved.contains {
                $0.conversationID == task.conversationID && $0.step == task.step
                    && $0.remainingIterations == task.remainingIterations && $0.startedAt == task.startedAt
                    && $0.cron == task.cron && $0.durationSeconds == task.durationSeconds && $0.prompt == task.prompt
            }
        }
        if !unchanged || (beforeStop && saved.count != work.schedules.count) {
            return "Schedule changed in Herdr pane \(pane.paneID)"
        }
        return nil
    }

    /// Resumes only verified-idle panes that carry an exact conversation ID.
    /// Busy panes or panes without a conversation ID are never interrupted or guessed.
    public func resumeAgyPanes(_ panes: [AntigravityHerdrPane]) async -> AntigravityHerdrRestartResult {
        let stopped = await stopAgyPanes(panes, allowInterruptWorking: false, requireAll: false)
        let launched = await launchAgyPanes(stopped.restartedPanes)
        return AntigravityHerdrRestartResult(
            restartedPanes: launched.restartedPanes,
            failedPanes: stopped.failedPanes + launched.failedPanes,
            blockedPanes: stopped.blockedPanes + launched.blockedPanes,
            warnings: stopped.warnings + stopped.restartedPanes.compactMap(\.modeWarning) + launched.warnings
        )
    }

    /// The successful panes are stopped and carry their last observed execution mode and flags.
    public func stopAgyPanes(_ panes: [AntigravityHerdrPane]) async -> AntigravityHerdrRestartResult {
        await stopAgyPanes(panes, allowInterruptWorking: false)
    }

    /// Stops targeted Herdr `agy` panes and captures their execution mode and preserved CLI flags.
    /// When `allowInterruptWorking` is `false`, only verified-idle panes without pending input or
    /// approval prompts are eligible. When enabled, working panes with an exact
    /// conversation ID are also eligible.
    public func stopAgyPanes(
        _ panes: [AntigravityHerdrPane],
        allowInterruptWorking: Bool = false
    ) async -> AntigravityHerdrRestartResult {
        await stopAgyPanes(panes, allowInterruptWorking: allowInterruptWorking, requireAll: true)
    }

    public func stopAgyPanes(
        _ panes: [AntigravityHerdrPane],
        allowInterruptWorking: Bool,
        shouldEscalate: @escaping @Sendable () async -> Bool
    ) async -> AntigravityHerdrRestartResult {
        await stopAgyPanes(
            panes, allowInterruptWorking: allowInterruptWorking, requireAll: true, shouldEscalate: shouldEscalate
        )
    }

    private func stopAgyPanes(
        _ panes: [AntigravityHerdrPane],
        allowInterruptWorking: Bool,
        requireAll: Bool,
        shouldEscalate: (@Sendable () async -> Bool)? = nil
    ) async -> AntigravityHerdrRestartResult {
        guard !panes.isEmpty else { return AntigravityHerdrRestartResult() }
        guard let herdr = binaryResolver(), let live = await listAgyPanes(using: herdr) else {
            let reason = "Cannot inspect Herdr sessions"
            return AntigravityHerdrRestartResult(
                blockedPanes: panes.map { AntigravityHerdrPaneFailure(pane: $0, reason: reason) },
                warnings: [reason]
            )
        }
        guard await resumeFlag() != nil else {
            let reason = "This agy version does not advertise an exact conversation resume option"
            return .init(blockedPanes: panes.map { .init(pane: $0, reason: reason) }, warnings: [reason])
        }

        var candidates: [AntigravityHerdrPane] = []
        var identities: [String: ProcessIdentity] = [:]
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
                    && (pane.pid == nil || $0.pid == nil || pane.pid == $0.pid)
                    && Self.canEscalate($0, allowInterruptWorking: allowInterruptWorking, allowQuotaBlocked: allowInterruptWorking && pane.isQuotaBlocked)
            }) else {
                let reason = allowInterruptWorking
                    ? "Cannot verify active conversation in Herdr pane \(pane.paneID)"
                    : "Cannot verify idle conversation in Herdr pane \(pane.paneID)"
                blocked.append(AntigravityHerdrPaneFailure(pane: pane, reason: reason))
                warnings.append(reason)
                continue
            }

            candidate.pid = livePane.pid ?? candidate.pid
            if !livePane.isVerifiedIdle { candidate.status = livePane.status }
            if candidate.cwd == nil { candidate.cwd = livePane.cwd }
            if candidate.workspaceID == nil { candidate.workspaceID = livePane.workspaceID }
            if candidate.tabLabel == nil { candidate.tabLabel = livePane.tabLabel }

            let snapshot = await readPaneSnapshotDetails(
                paneID: candidate.paneID, using: herdr, requireText: shouldEscalate != nil
            )
            candidate.setMode(snapshot?.mode, found: snapshot?.modeFound == true)
            if snapshot == nil && (shouldEscalate != nil || !allowInterruptWorking) {
                let reason = "Cannot verify idle conversation in Herdr pane \(pane.paneID)"
                blocked.append(AntigravityHerdrPaneFailure(pane: pane, reason: reason))
                warnings.append(reason)
                continue
            }
            if let snapshot {
                candidate.isQuotaBlocked = allowInterruptWorking
                    && snapshot.quotaBlocked
                    && !snapshot.approvalPending
                    && Self.isQuotaMenuStatus(
                        livePane.status,
                        hasPendingInput: livePane.hasPendingInput || candidate.hasPendingInput
                    )
                if snapshot.approvalPending {
                    candidate.hasPendingInput = true
                    let reason = candidate.blockReason
                        ?? "Herdr pane \(candidate.paneID) has pending input or approval"
                    blocked.append(AntigravityHerdrPaneFailure(pane: candidate, reason: reason))
                    warnings.append(reason)
                    continue
                }
                if let shortName = snapshot.accountShortName {
                    candidate.accountShortName = shortName
                }
            } else {
                candidate.isQuotaBlocked = false
            }
            guard let process = await readPaneProcess(candidate, using: herdr) else {
                let reason = "Cannot verify foreground agy process in Herdr pane \(pane.paneID)"
                blocked.append(AntigravityHerdrPaneFailure(pane: candidate, reason: reason))
                warnings.append(reason)
                continue
            }
            candidate.pid = process.pid
            if shouldEscalate != nil, process.pid > 1, process.pid != getpid(),
               let snapshot,
               Self.canEscalateWithSnapshot(
                   livePane,
                   snapshot: snapshot,
                   allowInterruptWorking: allowInterruptWorking,
                   allowQuotaBlocked: candidate.isQuotaBlocked
               ) {
                let identity = processIdentity(process.pid)
                if case let .running(path, _, _) = identity, Self.isAgyBinaryName(path) {
                    identities[candidate.paneID] = identity
                }
            }
            if shouldEscalate != nil, identities[candidate.paneID] == nil {
                let reason = "Cannot verify agy process identity in Herdr pane \(pane.paneID)"
                blocked.append(.init(pane: candidate, reason: reason))
                warnings.append(reason)
                continue
            }
            if !process.flags.isEmpty {
                candidate.extraArgs = process.flags
            }
            guard Self.statingMode(candidate) != nil else {
                let reason = Self.settingsFile(candidate)
                blocked.append(AntigravityHerdrPaneFailure(pane: candidate, reason: reason))
                warnings.append(reason)
                continue
            }
            candidates.append(candidate)
        }

        // A switch needs every pane. A standalone restart may skip unsafe panes.
        guard !candidates.isEmpty, !requireAll || blocked.isEmpty else {
            return AntigravityHerdrRestartResult(
                restartedPanes: [],
                failedPanes: [],
                blockedPanes: blocked,
                warnings: warnings
            )
        }

        // Check the other panes before interrupting the first, then recheck each just before sending.
        if requireAll {
            for index in candidates.indices.dropFirst() {
                if let reason = backgroundWorkBlockReason(&candidates[index], beforeStop: true) {
                    return AntigravityHerdrRestartResult(
                        blockedPanes: candidates.map { AntigravityHerdrPaneFailure(pane: $0, reason: reason) },
                        warnings: [reason]
                    )
                }
            }
        }

        // Inspect the foreground process last. An earlier pane's checks may have taken
        // long enough for the user to reopen this same conversation in a new process
        // or to change its mode.
        func stillOriginal(_ pane: AntigravityHerdrPane) async -> AntigravityHerdrPane? {
            if let shouldEscalate, !(await shouldEscalate()) { return nil }
            guard !Task.isCancelled, let pid = pane.pid,
                  let current = await listAgyPanes(using: herdr),
                  var live = current.first(where: { $0.paneID == pane.paneID }),
                  live.conversationID == pane.conversationID,
                  live.pid == nil || live.pid == pid,
                  let snap = await readPaneSnapshotDetails(paneID: pane.paneID, using: herdr, requireText: shouldEscalate != nil),
                  Self.canEscalateWithSnapshot(
                      live,
                      snapshot: snap,
                      allowInterruptWorking: allowInterruptWorking,
                      allowQuotaBlocked: pane.isQuotaBlocked
                  ),
                  await readPaneProcess(pane, using: herdr)?.pid == pid, !Task.isCancelled else { return nil }
            live.setMode(snap.mode, found: snap.modeFound)
            if let identity = identities[pane.paneID] {
                return processIdentity(pid) == identity ? live : nil
            }
            return shouldEscalate == nil ? live : nil
        }

        var eligible: [AntigravityHerdrPane] = []
        for var pane in candidates {
            if let reason = backgroundWorkBlockReason(&pane, beforeStop: true) {
                blocked.append(AntigravityHerdrPaneFailure(pane: pane, reason: reason))
                warnings.append(reason)
                if requireAll { break }
                continue
            }
            guard let live = await stillOriginal(pane) else {
                let reason = "Switch cancelled or agy changed in Herdr pane \(pane.paneID)"
                blocked.append(AntigravityHerdrPaneFailure(pane: pane, reason: reason))
                warnings.append(reason)
                if requireAll { break }
                continue
            }
            if !live.isVerifiedIdle {
                pane.status = live.status
            }
            pane.executionMode = live.executionMode
            pane.modeExplicitlyManual = live.modeExplicitlyManual
            guard let stated = Self.statingMode(pane) else {
                let reason = Self.settingsFile(pane)
                blocked.append(AntigravityHerdrPaneFailure(pane: pane, reason: reason))
                warnings.append(reason)
                if requireAll { break }
                continue
            }
            eligible.append(stated)
            _ = try? await commandRunner(herdr, ["pane", "send-keys", pane.paneID, "ctrl+c"], commandTimeout)
        }
        guard !eligible.isEmpty else { return AntigravityHerdrRestartResult(blockedPanes: blocked, warnings: warnings) }
        await sleepHandler(interruptDelay)

        // A second interrupt confirms exit only while the same agy session is still foreground.
        var targets: [Int] = []
        for index in eligible.indices {
            if let reason = backgroundWorkBlockReason(&eligible[index]) {
                warnings.append(reason)
                continue
            }
            let pane = eligible[index]
            guard let live = await stillOriginal(pane) else { continue }
            if !live.isVerifiedIdle {
                eligible[index].status = live.status
            }
            targets.append(index)
            _ = try? await commandRunner(herdr, ["pane", "send-keys", pane.paneID, "ctrl+c"], commandTimeout)
        }
        await sleepHandler(exitDelay)

        // Never queue more keystrokes for a shell that may already be back at its prompt.
        var confirmedExitedIDs = await waitForExits(eligible, identities: identities, using: herdr, attempts: exitPollAttempts)
        if let shouldEscalate {
            for (signal, attempts) in [(SIGTERM, 15), (SIGKILL, 5)] {
                var signaled: [Int] = []
                for index in targets where !confirmedExitedIDs.contains(eligible[index].paneID) {
                    let pane = eligible[index]
                    guard !Task.isCancelled, let pid = pane.pid, pid > 1, pid != getpid(),
                          let identity = identities[pane.paneID],
                          let current = await listAgyPanes(using: herdr) else { continue }
                    guard let livePane = current.first(where: { $0.paneID == pane.paneID }) else {
                        if processIdentity(pid) == .exited { confirmedExitedIDs.insert(pane.paneID) }
                        continue
                    }
                    guard livePane.conversationID == pane.conversationID,
                          livePane.pid == nil || livePane.pid == pid,
                          let snap = await readPaneSnapshotDetails(paneID: pane.paneID, using: herdr, requireText: true),
                          Self.canEscalateWithSnapshot(
                              livePane,
                              snapshot: snap,
                              allowInterruptWorking: allowInterruptWorking,
                              allowQuotaBlocked: pane.isQuotaBlocked
                          ),
                          await readPaneProcess(pane, using: herdr)?.pid == pid,
                          await shouldEscalate(), !Task.isCancelled else { continue }
                    if let reason = backgroundWorkBlockReason(&eligible[index]) {
                        warnings.append(reason)
                        continue
                    }
                    guard processIdentity(pid) == identity, sendSignal(pid, signal) else { continue }
                    if !livePane.isVerifiedIdle {
                        eligible[index].status = livePane.status
                    }
                    signaled.append(index)
                }
                guard !signaled.isEmpty else { break }
                targets = signaled
                confirmedExitedIDs = await waitForExits(eligible, identities: identities, using: herdr, attempts: attempts)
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

    private static func isQuotaMenuStatus(_ status: String?, hasPendingInput: Bool) -> Bool {
        let normalized = status?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return normalized == "blocked" || (normalized == "error" && !hasPendingInput)
    }

    private static func canEscalate(
        _ pane: AntigravityHerdrPane,
        allowInterruptWorking: Bool,
        allowQuotaBlocked: Bool = false
    ) -> Bool {
        let normalized = pane.status?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if allowInterruptWorking && (allowQuotaBlocked || pane.isQuotaBlocked)
            && isQuotaMenuStatus(pane.status, hasPendingInput: pane.hasPendingInput) {
            return true
        }
        guard !pane.hasPendingInput else { return false }
        return pane.isVerifiedIdle || (allowInterruptWorking && ["working", "running", "error"].contains(normalized))
    }

    private static func canEscalateWithSnapshot(
        _ live: AntigravityHerdrPane,
        snapshot: (mode: String?, modeFound: Bool, accountShortName: String?, approvalPending: Bool, quotaBlocked: Bool),
        allowInterruptWorking: Bool,
        allowQuotaBlocked: Bool
    ) -> Bool {
        guard !snapshot.approvalPending else { return false }
        let normalized = live.status?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if live.hasPendingInput || normalized == "blocked" {
            return allowInterruptWorking
                && allowQuotaBlocked
                && snapshot.quotaBlocked
                && isQuotaMenuStatus(live.status, hasPendingInput: live.hasPendingInput)
        }
        return canEscalate(live, allowInterruptWorking: allowInterruptWorking, allowQuotaBlocked: false)
    }

    private func waitForExits(
        _ panes: [AntigravityHerdrPane], identities: [String: ProcessIdentity], using herdr: URL, attempts: Int
    ) async -> Set<String> {
        var exited: Set<String> = []
        for attempt in 0..<max(1, attempts) {
            if attempt > 0 { await sleepHandler(exitPollInterval) }
            guard let current = await listAgyPanes(using: herdr, resolveParents: false) else { continue }
            let active = Set(current.map(\.paneID))
            exited.removeAll()
            for pane in panes where !active.contains(pane.paneID) {
                if identities[pane.paneID] != nil, let pid = pane.pid, processIdentity(pid) != .exited { continue }
                exited.insert(pane.paneID)
            }
            if exited.count == panes.count || Task.isCancelled { break }
        }
        return exited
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
        guard let flag = await resumeFlag() else {
            let reason = "This agy version does not advertise an exact conversation resume option"
            return .init(blockedPanes: panes.map { .init(pane: $0, reason: reason) }, warnings: [reason])
        }
        var restarted: [AntigravityHerdrPane] = []
        var failed: [AntigravityHerdrPaneFailure] = []
        var blocked: [AntigravityHerdrPaneFailure] = []
        var warnings: [String] = []
        for original in panes {
            guard var pane = Self.statingMode(original) else {
                let reason = Self.settingsFile(original)
                blocked.append(AntigravityHerdrPaneFailure(pane: original, reason: reason))
                warnings.append(reason)
                continue
            }
            guard let args = Self.resumeArguments(
                conversationID: pane.conversationID,
                executionMode: pane.executionMode,
                extraArgs: pane.extraArgs,
                flag: flag
            ) else {
                let reason = "Herdr pane \(pane.paneID) is missing an exact conversation ID"
                blocked.append(AntigravityHerdrPaneFailure(pane: pane, reason: reason))
                warnings.append(reason)
                continue
            }
            do {
                var res = try await start(pane, args: args, using: herdr)
                if res.status != 0, Self.isPaneNotFoundError(res) {
                    pane.paneID = try await recreatePane(for: pane, using: herdr)
                    await sleepHandler(fallbackExitDelay)
                    res = try await start(pane, args: args, using: herdr)
                }
                guard res.status == 0 else {
                    throw AntigravityError.cliFailed(status: res.status, message: Self.extractErrorMessage(res))
                }
                restarted.append(pane)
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
        let result: ProcessResult
        do {
            result = try await commandRunner(
                herdr,
                ["agent", "prompt", paneID, text],
                max(commandTimeout, 15.0)
            )
        } catch let CoreError.launch(message) {
            throw AntigravityError.cliLaunch(message)
        }
        guard result.status == 0 else {
            let code = Self.errorField("code", in: result)
            // Only codes verified pre-delivery in herdr 0.9.5 belong here.
            // Excluded: agent_launch_pending (rename-only error) and server_unavailable (can follow a dropped post-delivery response).
            let retryableCodes: Set<String> = [
                "agent_not_ready", "agent_not_found", "agent_pane_not_found",
                "agent_pane_busy", "agent_pane_unavailable", "agent_not_running",
                "pane_not_found",
            ]
            if let code {
                if code == "agent_blocked" {
                    throw HerdrPromptError.blocked
                }
                if retryableCodes.contains(code) {
                    throw HerdrPromptError.retryable(Self.extractErrorMessage(result))
                }
            } else {
                let combined = result.stderrText + "\n" + String(decoding: result.stdout, as: UTF8.self)
                if combined.contains("agent_blocked") {
                    throw HerdrPromptError.blocked
                }
                if retryableCodes.contains(where: { combined.contains($0) }) {
                    throw HerdrPromptError.retryable(Self.extractErrorMessage(result))
                }
            }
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

    private func listAgyPanes(using herdr: URL, resolveParents: Bool = true) async -> [AntigravityHerdrPane]? {
        guard let result = try? await commandRunner(herdr, ["agent", "list"], commandTimeout),
              result.status == 0, var panes = Self.decodeAgyPanes(from: result.stdout) else {
            return nil
        }
        guard resolveParents else { return panes }
        for idx in panes.indices where panes[idx].conversationID == nil {
            guard let process = await readPaneProcess(panes[idx], using: herdr) else { continue }
            panes[idx].conversationID = process.conversationID
            panes[idx].pid = process.pid
        }
        resolveParentConversations(in: &panes)
        return panes
    }

    // Herdr can report a subagent's ID. Only follow links confirmed by agy's own metadata.
    private func resolveParentConversations(in panes: inout [AntigravityHerdrPane]) {
        let fm = FileManager.default
        let brainDirectory = cliDirectory.appendingPathComponent("brain", isDirectory: true)
        guard panes.contains(where: { $0.conversationID.flatMap(UUID.init(uuidString:)) != nil }),
              let names = try? fm.contentsOfDirectory(atPath: brainDirectory.path) else { return }
        let parents = names.compactMap { name -> (id: String, directory: String)? in
            guard UUID(uuidString: name) != nil else { return nil }
            let path = "\(brainDirectory.path)/\(name)/.system_generated/subagents"
            return fm.fileExists(atPath: path) ? (name, path) : nil
        }

        func root(of id: String) -> String? {
            guard UUID(uuidString: id) != nil else { return id }
            var current = id
            var seen = Set<String>()
            while seen.insert(current.lowercased()).inserted {
                var next: String?
                for parent in parents {
                    let path = "\(parent.directory)/\(current).json"
                    guard fm.fileExists(atPath: path) else { continue }
                    guard next == nil,
                          let data = fm.contents(atPath: path),
                          let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let child = record["conversationId"] as? String,
                          child.lowercased() == current.lowercased() else { return nil }
                    next = parent.id
                }
                guard let next else { return current }
                current = next
            }
            return nil
        }

        for idx in panes.indices {
            panes[idx].conversationID = panes[idx].conversationID.flatMap(root)
        }
    }

    // The startup --conversation argument can be stale after switching sessions inside agy.
    private func activeConversationID(pid: Int32) async -> String? {
        guard let result = try? await commandRunner(
            URL(fileURLWithPath: "/usr/sbin/lsof"), ["-nP", "-a", "-p", String(pid), "-Fn"], commandTimeout
        ), result.status == 0 else { return nil }

        let prefix = "n\(cliDirectory.path)/presence/"
        let lines = String(decoding: result.stdout, as: UTF8.self).split(whereSeparator: \.isNewline)
        guard let process = lines.first, process == "p\(pid)" else { return nil }
        var id: String?
        for line in lines.dropFirst() {
            if line.hasPrefix("p") { return nil }
            guard line.hasPrefix(prefix), line.hasSuffix(".lock") else { continue }
            let value = String(line.dropFirst(prefix.count).dropLast(".lock".count))
            guard UUID(uuidString: value) != nil else { continue }
            if let id, id != value { return nil }
            id = value
        }
        return id
    }

    public func session(pid: Int32) async -> (conversationID: String?, startedAt: Date?) {
        guard case .running(_, let seconds, _) = processIdentity(pid) else { return (nil, nil) }
        return (await activeConversationID(pid: pid), Date(timeIntervalSince1970: TimeInterval(seconds)))
    }

    private func readPaneSnapshotDetails(
        paneID: String,
        using herdr: URL,
        requireText: Bool = false
    ) async -> (mode: String?, modeFound: Bool, accountShortName: String?, approvalPending: Bool, quotaBlocked: Bool)? {
        guard let result = try? await commandRunner(
            herdr,
            // The pane's bottom rows, also while the user has scrolled it up.
            ["pane", "read", "--source", "detection", paneID],
            commandTimeout
        ), result.status == 0 else {
            return nil
        }
        guard let raw = String(data: result.stdout, encoding: .utf8) else { return nil }
        if requireText {
            let visible = Self.unwrapPaneReadText(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !visible.isEmpty, !visible.hasPrefix("{") else { return nil }
        }
        return Self.parsePaneSnapshotDetails(raw)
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

    /// agy's own text in its empty input line, by the mode it names. After a turn agy hides it until
    /// the mode changes. The one for Best-of-N counts as no mode.
    private static let inputLineModes = [
        "auto mode:": "auto", "accept-edits mode:": "accept-edits", "plan mode:": "plan",
    ]

    private static func inputLineMode(_ line: String) -> String? {
        let line = line.lowercased()
        guard line.hasPrefix(">"), line.hasSuffix("(shift+tab to cycle)") else { return nil }
        let text = line.dropFirst().drop(while: \.isWhitespace)
        return inputLineModes.first { text.hasPrefix($0.key) }?.value
    }

    /// A line across the pane that agy draws from the first column; the conversation's lines are
    /// indented. The one under the prompt box may hold the context's use.
    private static func isRule(_ line: String) -> Bool {
        line.wholeMatch(of: /[─━═]{10,}( ctx \d{1,3}% [─━═]{2})?/) != nil
    }

    /// The row of keys that ends a menu or a dialog.
    private static func isKeyRow(_ line: String) -> Bool {
        let line = line.lowercased()
        return line.contains("↑/↓ navigate") || line.contains(" · esc ")
    }

    /// Where agy itself writes, whatever the conversation shows above: the input line in its prompt
    /// box, and the status lines under everything it draws at the bottom. Without a box they stand
    /// under the row of keys of the dialog in its place.
    private static func ownPlaces(_ lines: [String]) -> (input: String?, status: ArraySlice<String>) {
        let rules = lines.indices.filter { isRule(lines[$0]) }
        let keys = lines.lastIndex(where: isKeyRow) ?? -1
        let box = rules.last { bottom in
            bottom >= 2 && lines[bottom - 1].hasPrefix(">") && isRule(lines[bottom - 2])
                && lines[bottom - 2].count == lines[bottom].count
        }
        let last = rules.last ?? -1
        guard box != nil || keys > last else { return (nil, []) }
        return (box.map { lines[$0 - 1] }, lines[(max(keys, last) + 1)...])
    }

    private static let modeBadges = [
        ("auto mode", "auto"), ("accept edits", "accept-edits"), ("bypass!", "bypass"),
        ("manual review", manualReview), ("plan mode", "plan"), ("plan", "plan"),
    ]
    private static let manualReview = "manual review"

    /// The mode a status line names, its first one.
    private static func badgeMode(_ line: String) -> String? {
        for segment in line.components(separatedBy: "·") {
            let cleaned = String(segment.drop(while: { !$0.isLetter && !$0.isNumber }))
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if let badge = modeBadges.first(where: { matchesModeBadge(cleaned, token: $0.0) }) { return badge.1 }
        }
        return nil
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

    /// Parses the screen `herdr pane read --source detection <paneID>` returns: the execution mode
    /// (`auto`, `accept-edits`, `plan`, `bypass`, or manual review as `mode = nil, modeFound = true`)
    /// and the status line's account short name from agy's own places alone, and any
    /// `[Approval required]` prompt in the bottom 6 non-empty lines.
    public static func parsePaneStatusSnapshot(
        _ text: String
    ) -> (mode: String?, modeFound: Bool, accountShortName: String?, approvalPending: Bool) {
        let d = parsePaneSnapshotDetails(text)
        return (mode: d.mode, modeFound: d.modeFound, accountShortName: d.accountShortName, approvalPending: d.approvalPending)
    }

    static func parsePaneSnapshotDetails(
        _ text: String
    ) -> (mode: String?, modeFound: Bool, accountShortName: String?, approvalPending: Bool, quotaBlocked: Bool) {
        let lines = stripANSI(unwrapPaneReadText(text))
            .split(whereSeparator: \.isNewline)
            .map { String($0.reversed().drop(while: \.isWhitespace).reversed()) }
            .filter { !$0.isEmpty }

        var approvalPending = false
        var quotaBlocked = false
        for line in lines.suffix(6) {
            let lower = line.trimmingCharacters(in: .whitespaces).lowercased()
            if lower.contains("[approval required]")
                || lower.contains("⚠ approval required")
                || lower.range(of: #"^[›▸>\d.\s•●-]*yes, grant permission\b"#, options: .regularExpression) != nil {
                approvalPending = true
            }
            if isQuotaMenuLine(lower) { quotaBlocked = true }
        }

        let own = ownPlaces(lines)
        // The status line comes from the user's own command and can lag behind agy: two that
        // disagree count as no mode.
        let modes = Set(own.status.compactMap(badgeMode) + [own.input.flatMap(inputLineMode)].compactMap { $0 })
        let mode = modes.count == 1 ? modes.first : nil

        var accountShortName: String?
        for segment in own.status.reversed().flatMap({ $0.components(separatedBy: "·") }) where accountShortName == nil {
            let stripped = segment.drop(while: { $0.isWhitespace || "│┃║|▌▎█".contains($0) })
            guard stripped.lowercased().hasPrefix("account:") else { continue }
            let name = stripped.dropFirst("account:".count).drop(while: \.isWhitespace)
                .prefix { !$0.isWhitespace && !"(·|,)".contains($0) }
            if !name.isEmpty { accountShortName = String(name) }
        }

        return (mode: mode == manualReview ? nil : mode, modeFound: mode != nil, accountShortName: accountShortName,
                approvalPending: approvalPending, quotaBlocked: quotaBlocked)
    }

    private static let resourceExhaustedLineRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^(?:(?:rpc|api|transport)\s+)?(?:error|status)\s*[:=]\s*(?:(?:code|status)\s*[:=]\s*(?:429|resource_exhausted)[\s,;]+)*(?:(?:code|status)\s*[:=]\s*)?(?:429|resource_exhausted)\b|^(?:http(?:/\d(?:\.\d)?)?[\s:-]+)?429\b(?:\s*[:,-]?\s*|\s+(?:too\s+many\s+requests|error)\s*[:,-]?\s*)resource_exhausted\b|^resource_exhausted\b|^\{\s*"(?:error|status|code|message)"\s*:.*\bresource_exhausted\b"#
    )

    private static func isQuotaMenuLine(_ lower: String) -> Bool {
        guard !lower.contains("ai: out of credits") else { return false }
        let stripped = String(lower.drop(while: {
            $0.isWhitespace || "│┃║▌▎█⚠✕✗×●▸›\u{FE0F}".contains($0)
        })).trimmingCharacters(in: .whitespaces)
        if stripped.isEmpty { return false }

        let anchoredPhrases = [
            "quota limit reached",
            "model quota reached",
            "individual quota reached",
            "third-party quota reached",
            "upgrade to keep going",
            "out of ai credits",
        ]
        for phrase in anchoredPhrases {
            if stripped == phrase { return true }
            if stripped.hasPrefix(phrase) {
                let rest = stripped.dropFirst(phrase.count)
                if let next = rest.first, " .:!-—–(,".contains(next) {
                    return true
                }
            }
        }
        if let regex = resourceExhaustedLineRegex {
            let range = NSRange(stripped.startIndex..<stripped.endIndex, in: stripped)
            if regex.firstMatch(in: stripped, options: [], range: range) != nil,
               AntigravityLogWatchdog.containsCode429(in: stripped)
                   || AntigravityUsageService.matchesHTTPStatus(429, in: stripped) {
                return true
            }
        }
        return false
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
                  !rawPaneID.isEmpty, seen.insert(rawPaneID).inserted else { return nil }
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
            let rawEmail = (item.accountEmail ?? item.email)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let email = (rawEmail?.isEmpty == false) ? rawEmail : nil
            let rawWorkspaceID = item.workspaceID?.trimmingCharacters(in: .whitespacesAndNewlines)
            let workspaceID = (rawWorkspaceID?.isEmpty == false) ? rawWorkspaceID : nil
            let rawTabLabel = item.terminalTitleStripped?.trimmingCharacters(in: .whitespacesAndNewlines)
            let tabLabel = (rawTabLabel?.isEmpty == false) ? rawTabLabel : nil

            var pane = AntigravityHerdrPane(
                paneID: rawPaneID,
                conversationID: convID,
                cwd: cwd,
                pid: item.pid,
                status: status,
                hasPendingInput: pending,
                accountEmail: email,
                workspaceID: workspaceID,
                tabLabel: tabLabel
            )
            // Streaming is ongoing work. Never promote blocked or unknown sessions to working.
            if status?.lowercased() == "streaming" || (item.streaming == true && pane.isVerifiedIdle) {
                pane.status = "working"
            }
            panes.append(pane)
        }
        return panes
    }

    private func start(_ pane: AntigravityHerdrPane, args: [String], using herdr: URL) async throws -> ProcessResult {
        guard let live = await listAgyPanes(using: herdr),
              !live.contains(where: { $0.paneID == pane.paneID || $0.conversationID == pane.conversationID }) else {
            throw AntigravityError.cliLaunch("Cannot confirm that the previous session is closed")
        }
        // Herdr checks that the shell is in the foreground and waits for agent readiness.
        let name = "agy-" + UUID().uuidString.prefix(8).lowercased()
        let start = ["agent", "start", name, "--kind", "agy", "--pane", pane.paneID, "--"]
        return try await commandRunner(herdr, start + args, max(commandTimeout, 35))
    }

    private func recreatePane(for pane: AntigravityHerdrPane, using herdr: URL) async throws -> String {
        var options = ["--no-focus"]
        if let cwd = pane.cwd?.trimmingCharacters(in: .whitespacesAndNewlines), !cwd.isEmpty {
            options += ["--cwd", cwd]
        }
        if let label = pane.tabLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            options += ["--label", label]
        }
        var createArgs = ["tab", "create"] + options
        if let ws = pane.workspaceID, !ws.isEmpty { createArgs += ["--workspace", ws] }
        var res = try await commandRunner(herdr, createArgs, max(commandTimeout, 10))
        // A closed last pane can remove the workspace too. Never retry ambiguous creation failures.
        if res.status != 0, Self.errorField("code", in: res) == "workspace_not_found" {
            res = try await commandRunner(herdr, ["workspace", "create"] + options, max(commandTimeout, 10))
        }
        guard res.status == 0 else {
            throw AntigravityError.cliFailed(status: res.status, message: "Cannot recreate tab: " + Self.extractErrorMessage(res))
        }
        guard let id = Self.parseCreatedPaneID(from: res.stdout) else {
            throw AntigravityError.cliLaunch("Herdr did not return a replacement pane ID")
        }
        return id
    }

    private static func errorField(_ key: String, in result: ProcessResult) -> String? {
        for data in [result.stderr, result.stdout] where !data.isEmpty {
            if let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let error = root["error"] as? [String: Any], let value = error[key] as? String { return value }
        }
        return nil
    }

    private static func isPaneNotFoundError(_ result: ProcessResult) -> Bool {
        if let code = errorField("code", in: result) {
            return code == "agent_pane_not_found" || code == "pane_not_found" || code == "workspace_not_found"
        }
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

    private func readPaneProcess(
        _ pane: AntigravityHerdrPane, using herdr: URL
    ) async -> (flags: [String], pid: Int32, conversationID: String?)? {
        guard let info = try? await commandRunner(
            herdr, ["pane", "process-info", "--pane", pane.paneID], commandTimeout
        ), info.status == 0, let process = Self.foregroundAgy(from: info.stdout, paneID: pane.paneID),
           let pid = (process["pid"] ?? process["foreground_pid"]) as? Int32, pid > 0,
           pane.pid == nil || pane.pid == pid else { return nil }

        let args = Self.processArguments(process)
        var id = pane.conversationID
        if id == nil { id = await activeConversationID(pid: pid) }
        return (Self.extractPreservedFlags(fromArguments: args), pid, id)
    }

    private static func isAgyBinaryName(_ raw: String?) -> Bool {
        guard let raw else { return false }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let base = URL(fileURLWithPath: trimmed).lastPathComponent.lowercased()
        return base == "agy" || base == "antigravity"
    }

    private static func processArguments(_ process: [String: Any]) -> [String] {
        for key in ["argv", "args", "command_args", "cmdline", "command_line", "command"] {
            if let args = process[key] as? [String], !args.isEmpty { return args }
            if let line = process[key] as? String, !line.isEmpty { return tokenizeCommandLine(line) }
        }
        return []
    }

    private static func foregroundAgy(from data: Data, paneID: String) -> [String: Any]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let result = root["result"] as? [String: Any] ?? root
        let info = result["process_info"] as? [String: Any] ?? result
        if let reported = info["pane_id"] as? String, reported != paneID { return nil }
        let foreground: [[String: Any]]
        if let processes = info["foreground_processes"] as? [[String: Any]] {
            foreground = processes
        } else if let process = result["foreground_process"] as? [String: Any] {
            foreground = [process]
        } else {
            return nil
        }

        let agents = foreground.filter {
            isAgyBinaryName($0["argv0"] as? String) || isAgyBinaryName($0["name"] as? String)
                || isAgyBinaryName(processArguments($0).first)
        }
        guard agents.count == 1, let agent = agents.first else { return nil }
        if let shell = info["shell_pid"] as? Int32, shell == (agent["pid"] ?? agent["foreground_pid"]) as? Int32 {
            return nil
        }
        return agent
    }

    private static let preservedValueFlags: [String] = [
        "--model", "--effort", "--agent", "--project", "--settings", "--log-file", "--hub-port", "--json-schema",
    ]
    private static let preservedBoolFlags: Set<String> = [
        "--sandbox", "--no-server", "--server", "--remote-agent", "--remote-control", "--disable-slash-commands", "--hub",
    ]
    private static let skippedValueFlags: Set<String> = [
        "--conversation", "-r", "--resume", "--mode", "-p", "--print", "--prompt",
        "-i", "--prompt-interactive", "--input-format", "--output-format", "--print-timeout",
    ]

    private static let promptTextFlags: Set<String> = [
        "-p", "--print", "--prompt", "-i", "--prompt-interactive",
    ]

    /// Extracts preserved `agy` session flags from a shell command line while ignoring
    /// flags already managed by resume (`--conversation`, `-r`, `--resume`, `--mode`,
    /// `--dangerously-skip-permissions`) and skipping values of non-preserved value flags.
    public static func extractPreservedFlags(fromCommandLine commandLine: String) -> [String] {
        extractPreservedFlags(fromArguments: tokenizeCommandLine(commandLine))
    }

    /// Extracts preserved `agy` session flags from an argument vector while ignoring
    /// flags already managed by resume and stopping at `--`.
    public static func extractPreservedFlags(fromArguments args: [String]) -> [String] {
        var singleValues: [String: String] = [:]
        var addDirs: [String] = []
        var boolFlags: [String] = []
        var seenBoolFlags: Set<String> = []

        var i = 0
        while i < args.count {
            let token = args[i]
            if token == "--" { break }

            if token == "--add-dir" {
                if i + 1 < args.count, !args[i + 1].isEmpty, !args[i + 1].hasPrefix("--") {
                    addDirs.append(args[i + 1])
                    i += 2
                    continue
                }
            } else if token.hasPrefix("--add-dir=") {
                let value = String(token.dropFirst("--add-dir=".count))
                if !value.isEmpty { addDirs.append(value) }
            } else if preservedValueFlags.contains(token) {
                if i + 1 < args.count, !args[i + 1].isEmpty, !args[i + 1].hasPrefix("--") {
                    singleValues[token] = args[i + 1]
                    i += 2
                    continue
                }
            } else if let eq = token.firstIndex(of: "="), preservedValueFlags.contains(String(token[..<eq])) {
                let flag = String(token[..<eq])
                let value = String(token[token.index(after: eq)...])
                if !value.isEmpty { singleValues[flag] = value }
            } else if preservedBoolFlags.contains(token) {
                if seenBoolFlags.insert(token).inserted {
                    boolFlags.append(token)
                }
            } else if skippedValueFlags.contains(token) {
                if i + 1 < args.count,
                   (promptTextFlags.contains(token) || !args[i + 1].hasPrefix("-")) {
                    i += 2
                    continue
                }
            }
            i += 1
        }

        var preserved: [String] = []
        for flag in preservedValueFlags {
            if let value = singleValues[flag] {
                preserved += [flag, value]
            }
        }
        for dir in addDirs {
            preserved += ["--add-dir", dir]
        }
        preserved += boolFlags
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

    public func supportsExactResume() async -> Bool {
        await resumeFlag() != nil
    }

    private func resumeFlag() async -> String? {
        guard let exe = try? agy.resolveExecutable() else { return nil }
        let cacheKey: ResumeFlagCache.Key?
        if usesDefaultCommandRunner {
            let resolvedPath = exe.resolvingSymlinksInPath().path
            if let attrs = try? FileManager.default.attributesOfItem(atPath: resolvedPath),
               let fileSize = (attrs[.size] as? NSNumber)?.uint64Value,
               let modDate = attrs[.modificationDate] as? Date {
                let key = ResumeFlagCache.Key(
                    path: resolvedPath,
                    fileSize: fileSize,
                    modificationDate: modDate
                )
                if let cached = resumeFlagCache.lookup(key) {
                    return cached
                }
                cacheKey = key
            } else {
                cacheKey = nil
            }
        } else {
            cacheKey = nil
        }

        guard let result = try? await commandRunner(exe, ["--help"], max(commandTimeout, 10)),
              result.status == 0 else { return nil }

        // Accept aliases in option declarations, never flags mentioned only in descriptions.
        let help = result.stderrText + "\n" + String(decoding: result.stdout, as: UTF8.self)
        let options = help.split(whereSeparator: \.isNewline).flatMap { line in
            line.split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == "=" })
                .prefix { $0.hasPrefix("-") }
        }
        guard let resolved = ["--conversation", "--resume", "-r"].first(where: { options.contains(Substring($0)) }) else {
            return nil
        }
        if let cacheKey {
            resumeFlagCache.store(resolved, for: cacheKey)
        }
        return resolved
    }

    static func resumeArguments(
        conversationID: String?,
        executionMode: String? = nil,
        extraArgs: [String] = [],
        flag: String = "--conversation"
    ) -> [String]? {
        guard let raw = conversationID?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        var args = flag == "-r" ? [flag, raw] : ["\(flag)=\(raw)"]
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

    /// States the mode a session starts in once. A session whose screen showed manual review or no
    /// mode starts in manual review: it never comes back with fewer checks than it had. agy starts in
    /// Auto and its `--mode` has no value for manual review, so the settings the session starts with
    /// state it; for another mode they name none beside `--mode`. Nil when manual review can't be
    /// stated because the session was started with a settings file: its contents on the command line
    /// would show to every process.
    static func statingMode(_ pane: AntigravityHerdrPane) -> AntigravityHerdrPane? {
        let mode: String? = pane.executionMode == nil ? "" : nil
        var flags = extractPreservedFlags(fromArguments: pane.extraArgs)
        var settings: [String: Any] = [:]
        if let index = flags.firstIndex(of: "--settings") {
            guard let given = try? JSONSerialization.jsonObject(with: Data(flags[index + 1].utf8)) as? [String: Any] else {
                return mode == nil ? pane : nil
            }
            settings = given
            flags.removeSubrange(index...(index + 1))
        }
        settings["agentMode"] = mode
        guard let json = try? JSONSerialization.data(withJSONObject: settings, options: [.sortedKeys, .withoutEscapingSlashes]) else {
            return nil
        }
        var stated = pane
        stated.extraArgs = (settings.isEmpty ? [] : ["--settings", String(decoding: json, as: UTF8.self)]) + flags
        return stated
    }

    static func settingsFile(_ pane: AntigravityHerdrPane) -> String {
        "agy in Herdr pane \(pane.paneID) was started with a settings file and can't be restarted in manual review; restart it by hand"
    }

    private static func makeEnvironment(from environment: [String: String], homeDirectory: URL) -> [String: String] {
        var env = CoreEnvironment.make(from: environment, home: homeDirectory.path)
        for key in ["HERDR_CONFIG_PATH", "HERDR_SOCKET", "XDG_RUNTIME_DIR"] {
            if let v = environment[key] { env[key] = v }
        }
        env["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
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
        if let message = errorField("message", in: result) { return message }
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
