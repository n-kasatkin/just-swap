import Darwin
import Foundation
import Synchronization

// MARK: - No-Browser Login Session

public struct AntigravityNoBrowserSession: Sendable {
    public let authURL: URL?
    public let initialOutput: String
    private let submitHandler: @Sendable (String) async throws -> String
    private let cancelHandler: @Sendable () -> Void

    public init(
        authURL: URL?,
        initialOutput: String,
        submitCode: @escaping @Sendable (String) async throws -> String,
        cancel: @escaping @Sendable () -> Void
    ) {
        self.authURL = authURL
        self.initialOutput = initialOutput
        self.submitHandler = submitCode
        self.cancelHandler = cancel
    }

    public func submitCode(_ codeOrRedirectURL: String) async throws -> String {
        try await submitHandler(codeOrRedirectURL)
    }

    public func cancel() {
        cancelHandler()
    }
}

// MARK: - CLI Protocol

public protocol AntigravityCLIProtocol: Sendable {
    func usageJSON() async throws -> AntigravityUsage
    func fetchUsageIsolated(credentialJSON: Data) async throws -> (usage: AntigravityUsage, updatedCredentialJSON: Data?)
    func loginStatus() async throws -> String?
    func loginInteractive() async throws
    func startLoginNoBrowser() async throws -> AntigravityNoBrowserSession
    func runningAgyPIDs() -> [Int32]
    /// Whether anything may have spent the limits since `date`: a session or a prompt run without
    /// one (`agy -p`) that runs now, or a run that has ended.
    func isSpending(since date: Date) -> Bool
    func version() async -> String?
}

public extension AntigravityCLIProtocol {
    func isSpending(since date: Date) -> Bool { !runningAgyPIDs().isEmpty }

    func version() async -> String? { nil }

    func fetchUsageIsolated(credentialJSON: Data) async throws -> (usage: AntigravityUsage, updatedCredentialJSON: Data?) {
        let usage = try await usageJSON()
        return (usage, nil)
    }
}

// MARK: - Process Scanner

public enum AntigravityProcessScanner {
    /// Returns PIDs of the user's running interactive `agy` sessions, excluding short-lived helper
    /// probes (`agy usage`, `agy login --status`, `agy --version`, `agy --help`) and any
    /// caller-excluded PIDs.
    /// `promptRuns` adds the runs of a single prompt (`agy -p`).
    public static func runningAgyPIDs(excludingPIDs: Set<Int32> = [], promptRuns: Bool = false) -> [Int32] {
        parsePSOutput(agyProcesses().map { $0.line }.joined(separator: "\n"), excludingPIDs: excludingPIDs, promptRuns: promptRuns)
    }

    /// When the first of the user's running `agy` processes started, helper probes included.
    public static func earliestStart() -> Date? {
        agyProcesses().map { $0.started }.min()
    }

    /// A process and the program it runs: starting another program changes the name.
    private struct Program: Hashable {
        var pid: Int32
        var started: Date
        var name: [UInt8]
    }

    /// The programs a scan found not to be `agy`: the next one asks the kernel only for the arguments of the rest.
    private static let otherPrograms = Mutex(Set<Program>())

    /// The user's processes named `agy`, a line each as `ps -o pid=,comm=,args=` prints them.
    /// Read from the kernel: a run of `ps` takes 50 ms of processor time.
    private static func agyProcesses() -> [(line: String, started: Date)] {
        let stride = MemoryLayout<kinfo_proc>.stride
        var query = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(bitPattern: getuid())]
        var size = 0
        guard sysctl(&query, 4, nil, &size, nil, 0) == 0 else { return [] }
        // Room for processes started between the two calls.
        var processes = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 64)
        size = processes.count * stride
        guard sysctl(&query, 4, &processes, &size, nil, 0) == 0 else { return [] }

        let known = otherPrograms.withLock { $0 }
        var others = Set<Program>()
        var found: [(line: String, started: Date)] = []
        var buffer: [UInt8] = []
        for process in processes.prefix(size / stride).map(\.kp_proc) {
            let pid = process.p_pid
            let start = process.p_un.__p_starttime
            let started = Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
            let program = Program(pid: pid, started: started,
                                  name: withUnsafeBytes(of: process.p_comm) { Array($0.prefix { $0 != 0 }) })
            guard !known.contains(program) else {
                others.insert(program)
                continue
            }
            // The argument count, the program's path, zeros, then the arguments, each ended by a zero.
            if buffer.isEmpty { buffer = [UInt8](repeating: 0, count: Int(ARG_MAX)) }
            var query = [CTL_KERN, KERN_PROCARGS2, pid]
            var length = buffer.count
            guard sysctl(&query, 3, &buffer, &length, nil, 0) == 0, length > 4 else { continue }
            let count = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
            var rest = Array(buffer[4..<length])[...]
            func next() -> String {
                let text = rest.prefix { $0 != 0 }
                rest = rest.dropFirst(text.count + 1)
                return String(decoding: text, as: UTF8.self)
            }
            let path = next()
            rest = rest.drop { $0 == 0 }
            guard count > 0 else { continue }
            let name = next()
            guard [path, name].contains(where: { $0 == "agy" || $0.hasSuffix("/agy") }) else {
                others.insert(program)
                continue
            }
            let arguments = [name] + (1..<count).map { _ in next() }
            let line = "\(pid) \(path) \(arguments.joined(separator: " "))".replacing("\n", with: " ")
            found.append((line, started))
        }
        otherPrograms.withLock { $0 = others }
        return found
    }

    public static func parsePSOutput(_ output: String, excludingPIDs: Set<Int32> = [], promptRuns: Bool = false) -> [Int32] {
        let selfPID = getpid()
        var pids: [Int32] = []
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let parts = trimmed.split(maxSplits: 2, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
            guard parts.count >= 2, let pid = Int32(parts[0]) else { continue }
            if pid == selfPID || excludingPIDs.contains(pid) { continue }

            let comm = String(parts[1])
            let args = parts.count >= 3 ? String(parts[2]) : comm
            let commBase = URL(fileURLWithPath: comm).lastPathComponent
            let argTokens = args.split(whereSeparator: \.isWhitespace).map(String.init)
            let argv0Base = argTokens.first.map { URL(fileURLWithPath: $0).lastPathComponent } ?? ""

            guard commBase == "agy" || argv0Base == "agy" else { continue }

            // Ignore our own non-interactive probes and metadata queries.
            let subargs = Array(argTokens.dropFirst())
            if isProbeOrMetadataInvocation(subargs, promptRuns: promptRuns) {
                continue
            }
            pids.append(pid)
        }
        return pids.sorted()
    }

    private static let leadingValueFlags: Set<String> = [
        "--add-dir", "--agent", "--effort", "--hub-port", "--input-format",
        "--json-schema", "--log-file", "--mode", "--model", "--output-format",
        "--print-timeout", "--project", "--settings", "--conversation", "-r", "--resume",
    ]

    private static let metadataSubcommands: Set<String> = [
        "acp", "agent", "agents", "changelog", "conversations", "help",
        "install", "logout", "mcp", "mic-serve", "models", "plugin", "plugins",
        "remote-control", "server", "update", "version",
    ]

    private static func isProbeOrMetadataInvocation(_ subargs: [String], promptRuns: Bool) -> Bool {
        var i = 0
        while i < subargs.count {
            let token = subargs[i]
            if token == "--" || token == "-i" || token == "--prompt-interactive"
                || token.hasPrefix("-i=") || token.hasPrefix("--prompt-interactive=") {
                return false
            }
            if token == "--version" || token == "-v" || token == "--help" || token == "-h" {
                return true
            }
            if token == "-p" || token == "--print" || token == "--prompt"
                || token.hasPrefix("-p=") || token.hasPrefix("--print=") || token.hasPrefix("--prompt=") {
                return !promptRuns
            }
            if token == "usage" {
                return true
            }
            if token == "login" {
                let rest = subargs[(i + 1)...]
                return rest.contains("--status") || rest.contains("--help") || rest.contains("-h")
            }
            if metadataSubcommands.contains(token) {
                return true
            }
            if leadingValueFlags.contains(token) {
                if i + 1 < subargs.count, !subargs[i + 1].hasPrefix("--") {
                    i += 2
                    continue
                }
            }
            if token.hasPrefix("-") {
                i += 1
                continue
            }
            return false
        }
        return false
    }
}

// MARK: - Live CLI Implementation

public final class AntigravityCLI: AntigravityCLIProtocol, @unchecked Sendable {
    private let explicitBinaryURL: URL?
    private let environment: [String: String]
    private let homeDirectory: URL
    private let defaults: UserDefaults
    private let activePIDsLock = NSLock()
    private var activeHelperPIDs: Set<Int32> = []

    public init(
        binaryURL: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        defaults: UserDefaults = .standard
    ) {
        self.explicitBinaryURL = binaryURL
        var env = CoreEnvironment.make(from: environment, home: homeDirectory.path)
        // A usage check or a sign-in must not update agy as a side effect.
        env["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        let agyBin = homeDirectory.appendingPathComponent(".gemini/antigravity-cli/bin").path
        let existingPath = env["PATH"] ?? ""
        if !existingPath.split(separator: ":").contains(Substring(agyBin)) {
            env["PATH"] = agyBin + (existingPath.isEmpty ? "" : ":" + existingPath)
        }
        if let override = environment["AGY_PATH"] {
            env["AGY_PATH"] = override
        }
        self.environment = env
        self.homeDirectory = homeDirectory
        self.defaults = defaults
    }

    public func resolveExecutable() throws -> URL {
        if let explicitBinaryURL {
            guard FileManager.default.isExecutableFile(atPath: explicitBinaryURL.path) else {
                throw AntigravityError.cliNotFound(explicitBinaryURL.path)
            }
            return explicitBinaryURL
        }
        if let override = defaults.string(forKey: "AGY_PATH") ?? environment["AGY_PATH"], !override.isEmpty {
            let expanded = (override as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded)
            if FileManager.default.isExecutableFile(atPath: url.path) {
                return url
            }
            throw AntigravityError.cliNotFound("AGY_PATH points to non-executable path: \(expanded)")
        }
        let searchDirs = [
            homeDirectory.appendingPathComponent(".gemini/antigravity-cli/bin").path,
            homeDirectory.appendingPathComponent(".local/bin").path,
            "/opt/homebrew/bin",
            "/usr/local/bin",
        ] + (environment["PATH"]?.split(separator: ":").map(String.init) ?? [])

        var seen: Set<String> = []
        for dir in searchDirs where !dir.isEmpty && seen.insert(dir).inserted {
            let candidate = URL(fileURLWithPath: dir).appendingPathComponent("agy")
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        throw AntigravityError.cliNotFound("Searched PATH, ~/.gemini/antigravity-cli/bin, ~/.local/bin, /opt/homebrew/bin, /usr/local/bin")
    }

    public func usageJSON() async throws -> AntigravityUsage {
        let exe = try resolveExecutable()
        let result = try await run(exe, ["usage", "--json"], timeout: 30)
        guard result.status == 0 else {
            let msg = Self.extractErrorMessage(result)
            throw AntigravityError.cliFailed(status: result.status, message: msg)
        }
        return try Self.parseUsageJSON(result.stdout, now: Date())
    }

    /// Request file-backed credentials in a private home and block browser launches.
    public static func isolatedProbeEnvironment(
        home: URL,
        nobrowserDir: URL,
        base: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var env = base
        env["HOME"] = home.path
        // Recent versions can reuse an unlocked Keychain even over SSH.
        env["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] = "1"
        env["SSH_CONNECTION"] = "127.0.0.1 0 127.0.0.1 0"
        env["BROWSER"] = "/usr/bin/false"
        let existingPath = env["PATH"] ?? ""
        env["PATH"] = existingPath.isEmpty
            ? nobrowserDir.path
            : "\(nobrowserDir.path):\(existingPath)"
        env.removeValue(forKey: "ANTIGRAVITY_CONFIG_DIR")
        env.removeValue(forKey: "XDG_CONFIG_HOME")
        return env
    }

    /// Runs `agy usage --json` in a private temporary HOME directory using file-backed
    /// OAuth token storage so the live macOS Keychain is never touched and no browser opens.
    /// Returns the parsed usage and any refreshed credential JSON bytes written back by `agy`.
    public func fetchUsageIsolated(
        credentialJSON: Data
    ) async throws -> (usage: AntigravityUsage, updatedCredentialJSON: Data?) {
        let exe = try resolveExecutable()
        let fm = FileManager.default
        let tmpRoot = fm.temporaryDirectory
            .appendingPathComponent("justswap-agy-probe-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(
            at: tmpRoot,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? fm.removeItem(at: tmpRoot) }

        let homeDir = tmpRoot.appendingPathComponent("home", isDirectory: true)
        try fm.createDirectory(
            at: homeDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let tokenURL = homeDir
            .appendingPathComponent(".gemini", isDirectory: true)
            .appendingPathComponent("antigravity-cli", isDirectory: true)
            .appendingPathComponent("antigravity-oauth-token")
        try AntigravityAtomicIO.writePrivate(credentialJSON, to: tokenURL)

        let nobrowserDir = tmpRoot.appendingPathComponent("nobrowser", isDirectory: true)
        try fm.createDirectory(
            at: nobrowserDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let shimScript = Data("#!/bin/sh\nexit 1\n".utf8)
        for shimName in ["open", "xdg-open"] {
            let shimURL = nobrowserDir.appendingPathComponent(shimName)
            try shimScript.write(to: shimURL, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shimURL.path)
        }

        let probeEnv = Self.isolatedProbeEnvironment(
            home: homeDir,
            nobrowserDir: nobrowserDir,
            base: environment
        )
        let result = try await runIsolatedProcess(
            exe,
            ["usage", "--json"],
            environment: probeEnv,
            currentDirectoryURL: tmpRoot,
            timeout: 30,
            cleanupDirectory: tmpRoot
        )
        guard result.status == 0 else {
            let msg = Self.extractErrorMessage(result)
            throw AntigravityError.cliFailed(status: result.status, message: msg)
        }
        let usage = try Self.parseUsageJSON(result.stdout, now: Date())
        let updatedCredentialJSON: Data?
        if let afterData = try? Data(contentsOf: tokenURL),
           !afterData.isEmpty,
           afterData != credentialJSON {
            updatedCredentialJSON = afterData
        } else {
            updatedCredentialJSON = nil
        }
        return (usage, updatedCredentialJSON)
    }

    public func loginStatus() async throws -> String? {
        let exe = try resolveExecutable()
        let result = try await run(exe, ["login", "--status"], timeout: 15)
        let stdout = String(decoding: result.stdout, as: UTF8.self)
        if result.status == 0 {
            return Self.parseLoginStatus(stdout)
        }
        if result.status == 1 {
            return nil
        }
        throw AntigravityError.cliFailed(status: result.status, message: Self.extractErrorMessage(result))
    }

    public func loginInteractive() async throws {
        let exe = try resolveExecutable()
        let result = try await run(exe, ["login"], timeout: 300)
        guard result.status == 0 else {
            throw AntigravityError.cliFailed(status: result.status, message: Self.extractErrorMessage(result))
        }
    }

    public func startLoginNoBrowser() async throws -> AntigravityNoBrowserSession {
        let exe = try resolveExecutable()
        let process = Process()
        process.executableURL = exe
        process.arguments = ["login", "--no-browser"]
        process.environment = environment
        process.currentDirectoryURL = homeDirectory

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = errPipe

        do {
            try process.run()
        } catch {
            throw AntigravityError.cliLaunch(error.localizedDescription)
        }

        let pid = process.processIdentifier
        trackPID(pid)

        let collector = OutputCollector()
        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
            } else {
                collector.append(chunk)
            }
        }
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
            } else {
                collector.append(chunk)
            }
        }

        let untrack: @Sendable () -> Void = { [weak self] in
            self?.untrackPID(pid)
        }
        let cleanup: @Sendable () -> Void = {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            try? inPipe.fileHandleForWriting.close()
            if process.isRunning {
                process.terminate()
            }
            untrack()
        }

        // Wait up to 8 seconds for the OAuth authorization URL to appear.
        let deadline = Date().addingTimeInterval(8.0)
        var detectedURL: URL?
        do {
            try await withTaskCancellationHandler {
                while Date() < deadline {
                    try Task.checkCancellation()
                    let text = collector.snapshot()
                    if let url = Self.extractAuthURL(from: text) {
                        detectedURL = url
                        break
                    }
                    if !process.isRunning { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
            } onCancel: {
                cleanup()
            }
        } catch {
            cleanup()
            throw error
        }

        let initialOutput = collector.snapshot()

        return AntigravityNoBrowserSession(
            authURL: detectedURL,
            initialOutput: initialOutput,
            submitCode: { code in
                try await withCheckedThrowingContinuation { cont in
                    DispatchQueue.global(qos: .userInitiated).async {
                        let line = code.trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
                        _ = fcntl(inPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
                        try? inPipe.fileHandleForWriting.write(contentsOf: Data(line.utf8))
                        try? inPipe.fileHandleForWriting.close()

                        let timeoutItem = DispatchWorkItem {
                            if process.isRunning {
                                process.terminate()
                            }
                        }
                        DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: timeoutItem)
                        process.waitUntilExit()
                        timeoutItem.cancel()
                        outPipe.fileHandleForReading.readabilityHandler = nil
                        errPipe.fileHandleForReading.readabilityHandler = nil
                        untrack()

                        let out = collector.snapshot()
                        if process.terminationStatus == 0 {
                            cont.resume(returning: out)
                        } else {
                            let msg = out.split(whereSeparator: \.isNewline).last.map(String.init)
                                ?? "agy login --no-browser failed (rc=\(process.terminationStatus))"
                            cont.resume(throwing: AntigravityError.cliFailed(status: process.terminationStatus, message: msg))
                        }
                    }
                }
            },
            cancel: cleanup
        )
    }

    public func runningAgyPIDs() -> [Int32] {
        AntigravityProcessScanner.runningAgyPIDs(excludingPIDs: activePIDsLock.withLock { activeHelperPIDs })
    }

    public func isSpending(since date: Date) -> Bool {
        // A run that starts a log file changes the time of agy's log folder.
        let logs = homeDirectory.appendingPathComponent(".gemini/antigravity-cli/log").path
        return FileStamp(logs).map { $0.modified > date } == true || !AntigravityProcessScanner.runningAgyPIDs(
            excludingPIDs: activePIDsLock.withLock { activeHelperPIDs }, promptRuns: true
        ).isEmpty
    }

    public func version() async -> String? {
        guard let exe = try? resolveExecutable(),
              let result = try? await run(exe, ["--version"], timeout: 10), result.status == 0 else { return nil }
        let text = String(decoding: result.stdout, as: UTF8.self)
        return text.firstMatch(of: #/\d+\.\d+\.\d+/#).map { String($0.output) }
    }

    private func trackPID(_ pid: Int32) {
        activePIDsLock.lock()
        activeHelperPIDs.insert(pid)
        activePIDsLock.unlock()
    }

    private func untrackPID(_ pid: Int32) {
        activePIDsLock.lock()
        activeHelperPIDs.remove(pid)
        activePIDsLock.unlock()
    }

    private func run(_ exe: URL, _ args: [String], timeout: TimeInterval) async throws -> ProcessResult {
        do {
            return try await ProcessRunner.run(exe, args, environment: environment, timeout: timeout)
        } catch let err as CoreError {
            switch err {
            case .launch(let m): throw AntigravityError.cliLaunch(m)
            case .timeout(let s): throw AntigravityError.cliTimeout(seconds: s)
            case .failed(let rc, let m, _): throw AntigravityError.cliFailed(status: rc, message: m)
            case .decode(let m): throw AntigravityError.invalidUsagePayload(m)
            }
        }
    }

    private func runIsolatedProcess(
        _ exe: URL,
        _ args: [String],
        environment: [String: String],
        currentDirectoryURL: URL,
        timeout: TimeInterval,
        cleanupDirectory: URL? = nil
    ) async throws -> ProcessResult {
        let controller = IsolatedProcessController()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                DispatchQueue.global(qos: .userInitiated).async {
                    let p = Process()
                    p.executableURL = exe
                    p.arguments = args
                    p.environment = environment
                    p.currentDirectoryURL = currentDirectoryURL
                    let outPipe = Pipe()
                    let errPipe = Pipe()
                    p.standardInput = FileHandle.nullDevice
                    p.standardOutput = outPipe
                    p.standardError = errPipe

                    guard controller.register(p) else {
                        if let cleanupDirectory {
                            try? FileManager.default.removeItem(at: cleanupDirectory)
                        }
                        if controller.claim() {
                            cont.resume(throwing: CancellationError())
                        }
                        return
                    }

                    do {
                        try p.run()
                    } catch {
                        if let cleanupDirectory {
                            try? FileManager.default.removeItem(at: cleanupDirectory)
                        }
                        if controller.claim() {
                            cont.resume(throwing: AntigravityError.cliLaunch(error.localizedDescription))
                        }
                        return
                    }

                    let pid = p.processIdentifier
                    self.trackPID(pid)
                    if controller.isCancelled {
                        controller.cancelAndTerminate()
                    }
                    let killer = DispatchWorkItem {
                        guard controller.claim() else { return }
                        if p.isRunning {
                            p.terminate()
                            DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
                                if p.isRunning { kill(pid, SIGKILL) }
                            }
                        }
                        cont.resume(throwing: AntigravityError.cliTimeout(seconds: timeout))
                    }
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)

                    let group = DispatchGroup()
                    group.enter()
                    DispatchQueue.global().async {
                        controller.stdout = outPipe.fileHandleForReading.readDataToEndOfFile()
                        group.leave()
                    }
                    let stderr = errPipe.fileHandleForReading.readDataToEndOfFile()
                    group.wait()
                    p.waitUntilExit()
                    killer.cancel()
                    self.untrackPID(pid)
                    if controller.claim() {
                        if controller.isCancelled {
                            if let cleanupDirectory {
                                try? FileManager.default.removeItem(at: cleanupDirectory)
                            }
                            cont.resume(throwing: CancellationError())
                        } else {
                            cont.resume(returning: ProcessResult(status: p.terminationStatus, stdout: controller.stdout, stderr: stderr))
                        }
                    } else if let cleanupDirectory {
                        try? FileManager.default.removeItem(at: cleanupDirectory)
                    }
                }
            }
        } onCancel: {
            controller.cancelAndTerminate()
        }
    }

    static func extractErrorMessage(_ result: ProcessResult) -> String {
        let stderrText = result.stderrText
        let stdoutText = String(decoding: result.stdout, as: UTF8.self)
        if let verifyURL = AntigravityHealth.extractVerificationURL(from: stderrText)
            ?? AntigravityHealth.extractVerificationURL(from: stdoutText) {
            return verifyURL.absoluteString
        }
        let stderr = stderrText
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last { !$0.isEmpty }
        if let stderr { return stderr }
        let stdout = stdoutText
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last { !$0.isEmpty }
        return stdout ?? "exit status \(result.status)"
    }

    private static func extractAuthURL(from text: String) -> URL? {
        for token in text.split(whereSeparator: \.isWhitespace) {
            let candidate = token.trimmingCharacters(in: CharacterSet(charactersIn: "\"'<>()[].,;"))
            if candidate.hasPrefix("https://") || candidate.hasPrefix("http://"),
               let url = URL(string: candidate) {
                return url
            }
        }
        return nil
    }

    // MARK: - Verified Phase 0 Parsers

    private struct RawUsageEnvelope: Decodable {
        var status: String?
        var error: String?
        var command: RawCommand?
    }

    private struct RawCommand: Decodable {
        var name: String?
        var data: RawUsageData?
    }

    private struct RawUsageData: Decodable {
        var description: String?
        var groups: [RawGroup]?
    }

    private struct RawGroup: Decodable {
        var name: String
        var description: String?
        var buckets: [RawBucket]
    }

    private struct RawBucket: Decodable {
        var id: String
        var name: String?
        var description: String?
        var window: String
        var remainingFraction: Double?
        var resetTime: String?

        enum CodingKeys: String, CodingKey {
            case id
            case name
            case description
            case window
            case remainingFraction = "remaining_fraction"
            case resetTime = "reset_time"
        }
    }

    /// Parses verified `agy usage --json` output into `AntigravityUsage` with 7-day pace computed.
    public static func parseUsageJSON(_ data: Data, now: Date = Date()) throws -> AntigravityUsage {
        guard !data.isEmpty else {
            throw AntigravityError.invalidUsagePayload("Empty stdout from agy usage --json")
        }
        let envelope: RawUsageEnvelope
        do {
            envelope = try JSONDecoder().decode(RawUsageEnvelope.self, from: data)
        } catch {
            throw AntigravityError.invalidUsagePayload("Malformed JSON: \(error.localizedDescription)")
        }

        if let status = envelope.status, status.uppercased() != "SUCCESS" {
            let reason = envelope.error ?? "status=\(status)"
            throw AntigravityError.invalidUsagePayload("Non-success response: \(reason)")
        }

        guard let groups = envelope.command?.data?.groups, !groups.isEmpty else {
            throw AntigravityError.invalidUsagePayload("Missing command.data.groups in agy usage response")
        }

        var geminiPool = AntigravityPoolUsage()
        var thirdPartyPool = AntigravityPoolUsage()

        for group in groups {
            let groupKind = classifyGroup(group)
            for raw in group.buckets {
                // agy omits the fraction when quota is unknown. A reported zero is exhausted.
                guard let remaining = raw.remainingFraction else { continue }
                let bucket = AntigravityQuotaBucket(
                    id: raw.id,
                    name: raw.name,
                    window: normalizeWindow(raw.window),
                    remainingFraction: remaining,
                    resetAt: raw.resetTime.flatMap(AntigravityISO8601.parse)
                )
                let targetKind = classifyBucket(raw, fallback: groupKind)
                switch targetKind {
                case .gemini:
                    if bucket.isFiveHour {
                        geminiPool.fiveHour = bucket
                    } else if bucket.isWeekly {
                        geminiPool.weekly = bucket
                    }
                case .thirdParty:
                    if bucket.isFiveHour {
                        thirdPartyPool.fiveHour = bucket
                    } else if bucket.isWeekly {
                        thirdPartyPool.weekly = bucket
                    }
                }
            }
        }

        guard geminiPool.hasAnyReading || thirdPartyPool.hasAnyReading else {
            throw AntigravityError.invalidUsagePayload("No recognized quota buckets found in command.data.groups")
        }

        return AntigravityUsage(
            gemini: geminiPool,
            thirdParty: thirdPartyPool,
            fetchedAt: now,
            source: "agy-cli",
            error: nil
        ).withWeeklyPace(evaluatedAt: now)
    }

    private static func classifyGroup(_ group: RawGroup) -> AntigravityPoolKind {
        let lower = group.name.lowercased()
        if lower.contains("claude") || lower.contains("gpt") || lower.contains("3p") || lower.contains("third") {
            return .thirdParty
        }
        return .gemini
    }

    private static func classifyBucket(_ bucket: RawBucket, fallback: AntigravityPoolKind) -> AntigravityPoolKind {
        let idLower = bucket.id.lowercased()
        if idLower.hasPrefix("gemini") { return .gemini }
        if idLower.hasPrefix("3p") || idLower.contains("claude") || idLower.contains("gpt") { return .thirdParty }
        return fallback
    }

    private static func normalizeWindow(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == "5h" || lower.contains("5h") || lower.contains("five") {
            return "5h"
        }
        if lower == "weekly" || lower == "7d" || lower.contains("week") {
            return "weekly"
        }
        return lower
    }

    /// Parses verified `agy login --status` stdout, e.g.:
    /// `"Signed in as user@example.com (Google OAuth)."` -> `"user@example.com"`.
    public static func parseLoginStatus(_ stdout: String) -> String? {
        for rawLine in stdout.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let range = line.range(of: "Signed in as ", options: [.caseInsensitive]) else {
                continue
            }
            let remainder = line[range.upperBound...].trimmingCharacters(in: .whitespaces)
            guard let firstToken = remainder.split(whereSeparator: \.isWhitespace).first else {
                continue
            }
            let cleaned = firstToken.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:()\"'"))
            if cleaned.contains("@") && !cleaned.isEmpty {
                return cleaned
            }
        }
        return nil
    }
}

private final class IsolatedProcessController: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private var cancelled = false
    private var process: Process?
    var stdout = Data()

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }

    func register(_ p: Process) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if cancelled { return false }
        process = p
        return true
    }

    func cancelAndTerminate() {
        lock.lock()
        cancelled = true
        let p = process
        lock.unlock()
        guard let p, p.isRunning else { return }
        p.terminate()
        let pid = p.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            if p.isRunning { kill(pid, SIGKILL) }
        }
    }
}

private final class OutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()

    func append(_ data: Data) {
        lock.lock()
        buffer.append(data)
        lock.unlock()
    }

    func snapshot() -> String {
        lock.lock()
        let copy = buffer
        lock.unlock()
        return String(decoding: copy, as: UTF8.self)
    }
}
