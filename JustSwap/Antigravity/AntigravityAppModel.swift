import AppKit
import Foundation
import JustSwapCore
import Observation

/// Pages that replace the tab content inside the Antigravity provider view.
enum AntigravityPage: String, Equatable {
    case settings
    case priorities
    case unclaimed
    case purge
    case loginURL = "login-url"

    var title: String {
        switch self {
        case .settings: return "Settings"
        case .priorities: return "Priorities"
        case .unclaimed: return "Unclaimed credentials"
        case .purge: return "Remove all Antigravity data"
        case .loginURL: return "Sign in via URL"
        }
    }
}

@MainActor
@Observable
final class AntigravityAppModel {
    enum AutoStatus: Equatable {
        case stopped
        case starting
        case watching
        case error(String)
    }

    let vault: AntigravityVault
    let cli: any AntigravityCLIProtocol
    let herdrRestarter: any AntigravityHerdrRestarting
    let usageService: AntigravityUsageService
    let coordinator: AntigravitySwitchCoordinator
    let engine: AntigravityAutoSwitchEngine
    @ObservationIgnored private let notifier = Notifier()
    @ObservationIgnored private var activityToken: NSObjectProtocol?
    @ObservationIgnored private var lastNotifiedAtByKey: [String: Date] = [:]
    @ObservationIgnored private let notificationDedupeSeconds: TimeInterval = 1800
    @ObservationIgnored private var timers: [Timer] = []
    @ObservationIgnored private var watched: [FileStamp?] = []
    @ObservationIgnored private var readLogs: [FileStamp?] = []
    @ObservationIgnored private var startupTask: Task<Void, Never>?
    @ObservationIgnored private var startupComplete = false
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var coordinatorTask: Task<Void, Never>?
    @ObservationIgnored private var watchdogTask: Task<Void, Never>?
    @ObservationIgnored private var isReconcilingTick = false
    @ObservationIgnored private var verificationTasks: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var loadInFlight = false
    @ObservationIgnored private var reloadQueued = false
    @ObservationIgnored private let noAutoswitch: Bool
    @ObservationIgnored private let previewWindow: Bool
    @ObservationIgnored private var controlSocket: AntigravityControlSocket?
    @ObservationIgnored private var controlSocketFailed = false
    private let sessionsLock: AntigravitySessionsLock
    /// Opens the popover content in a window.
    @ObservationIgnored var showWindow: (@MainActor () -> Void)?

    // Published state
    var accounts: [AntigravityAccount] = []
    var activeAccount: AntigravityAccount?
    var settings: [ConfigSetting] = []
    var antigravitySettings: AntigravitySettings = .defaults
    var coordinatorState: AntigravitySwitchCoordinatorState = AntigravitySwitchCoordinatorState()
    var autoStatus: AutoStatus = .stopped
    var autoEvents: [AntigravityAutoEvent] = []
    var lastPollAt: Date?
    var nextPollAt: Date?
    var lastDecision: String?
    var history: [AntigravitySwitchRecord] = []
    var parsedLogLines: [SwapLog.Line] = []
    var unclaimed: [AntigravityUnclaimedEntry] = []
    var loadedAt: Date?
    var refreshing = false
    var probingSlots: Set<Int> = []
    var verifyingAccounts: Set<String> = []
    var busySlots: Set<Int> = []
    var listBusy = false
    var refreshError: String?
    var actionError: String?
    var rowErrors: [Int: String] = [:]
    var pageError: String?
    var configError: String?
    var notice: String?
    var liveProcessWarning: String?
    var driftedLiveEmail: String?
    var page: AntigravityPage?
    var tab: PopoverTab = .accounts
    var noBrowserSession: AntigravityNoBrowserSession?
    var geminiSamples: [String: [Double]] = [:]

    var autoEnabled: Bool {
        didSet {
            UserDefaults.standard.set(autoEnabled, forKey: AppPrefs.antigravityAutoSwitchEnabled)
            applyAutoEnabled()
        }
    }

    var autoswitchAvailable: Bool { !noAutoswitch }

    init(
        vault: AntigravityVault = AntigravityVault(),
        cli: any AntigravityCLIProtocol = AntigravityCLI(),
        herdrRestarter: any AntigravityHerdrRestarting = AntigravityHerdrRestarter()
    ) {
        AppPrefs.register()
        MenuBarPrefs.register()
        self.vault = vault
        self.cli = cli
        self.herdrRestarter = herdrRestarter
        let service = AntigravityUsageService(vault: vault, cli: cli)
        self.usageService = service
        let sessionsLock = AntigravitySessionsLock(
            url: SupervisorLock.defaultDirectory.appendingPathComponent("sessions.lock")
        )
        self.sessionsLock = sessionsLock
        let coordinator = AntigravitySwitchCoordinator(
            vault: vault,
            cli: cli,
            herdrRestarter: herdrRestarter,
            usageStore: service.store,
            sessionsLock: sessionsLock
        )
        self.coordinator = coordinator
        self.engine = AntigravityAutoSwitchEngine(
            vault: vault,
            usageService: service,
            cli: cli,
            herdrRestarter: herdrRestarter,
            coordinator: coordinator,
            limitsShown: { @MainActor in NSApp.showsContent }
        )
        let opts = LaunchOptions.current
        self.noAutoswitch = opts.noAutoswitch
        self.previewWindow = opts.previewWindow
        self.autoEnabled = UserDefaults.standard.bool(forKey: AppPrefs.antigravityAutoSwitchEnabled)
        if let t = opts.tab { self.tab = t }
        self.settings = antigravitySettings.toConfigSettings()
    }

    // MARK: - Lifecycle

    func start() {
        if activityToken == nil {
            activityToken = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep],
                reason: "Monitor Antigravity quota and switch accounts"
            )
        }
        if !previewWindow {
            notifier.requestAuthorization()
        }
        startupTask = Task {
            _ = try? await vault.recoverInterruptedProbeIfNeeded()
            guard !Task.isCancelled else { return }
            coordinatorState = await coordinator.reconcileOnStartup()
            await reloadAll()
            guard !Task.isCancelled else { return }
            startEventSubscription()
            startCoordinatorSubscription()
            startupComplete = true
            applyAutoEnabled()
            await openControlSocket()
        }
        schedule(every: 30, tolerance: 5) { model in
            await model.reload()
            await model.openControlSocket()
        }
        schedule(every: 2, tolerance: 0.5) { model in
            guard model.startupComplete, !model.isReconcilingTick else { return }
            model.isReconcilingTick = true
            defer { model.isReconcilingTick = false }

            let recovering = await model.coordinator.hasDurableRecovery
            let syncDue = await model.coordinator.sessionSyncDue(leftBehindOnly: !model.autoEnabled)
            if recovering || model.coordinatorState.pendingSwitch != nil
                || (syncDue && model.autoswitchAvailable) {
                if let outcome = await model.engine.reconcilePendingSwitch(allowSessionSync: model.autoswitchAvailable) {
                    if case .failed(let message, _) = outcome {
                        model.actionError = message
                        model.postDeduplicatedNotification(
                            key: "recovery",
                            title: "Antigravity: Recovery failed",
                            body: message
                        )
                    } else if case .switched = outcome {
                        model.lastNotifiedAtByKey.removeValue(forKey: "recovery")
                    }
                }
                if recovering {
                    let stillRecovering = await model.coordinator.hasDurableRecovery
                    if !stillRecovering {
                        model.lastNotifiedAtByKey.removeValue(forKey: "recovery")
                    }
                }
            }

            if model.startupComplete && model.autoEnabled && model.autoswitchAvailable {
                let task = Task { [engine = model.engine] in
                    _ = await engine.checkQuotaExhaustionWatchdog()
                }
                model.watchdogTask = task
                await task.value
                if model.watchdogTask == task {
                    model.watchdogTask = nil
                }
            }
            await model.coordinator.deliverDueTimers()
        }
        schedule(every: 1, tolerance: 0.5) { model in
            model.checkWatchedFiles()
        }
        // A closed window loads neither history nor log, and at rest the limits are read less often:
        // a window that opens gets them, and the overdue limits, at once.
        _ = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.reloadHistoryAndLog()
                guard self.accounts.contains(where: {
                    ($0.active || $0.isEnabled && $0.quarantine == nil) && ($0.nextAttemptAt ?? .distantPast) <= Date()
                }) else { return }
                Task { [engine = self.engine] in await engine.wake() }
            }
        }
    }

    func shutdown() {
        startupComplete = false
        controlSocket?.stop()
        controlSocket = nil
        if let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
            activityToken = nil
        }
        startupTask?.cancel()
        startupTask = nil
        for t in timers { t.invalidate() }
        timers.removeAll()
        eventTask?.cancel()
        eventTask = nil
        coordinatorTask?.cancel()
        coordinatorTask = nil
        watchdogTask?.cancel()
        watchdogTask = nil
        cancelAllVerificationPolling()
        noBrowserSession?.cancel()
        noBrowserSession = nil
        autoStatus = .stopped
        let eng = engine
        Task { await eng.stop(cancelPending: false) }
    }

    /// Another app shows and switches the accounts through it. While another copy of just swap
    /// answers there, the next try takes it once that copy has quit.
    private func openControlSocket() async {
        guard startupComplete, !previewWindow, controlSocket == nil else { return }
        sessionsLock.create()
        let control = AntigravityControl(
            app: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            usageService: usageService, engine: engine, coordinator: coordinator,
            host: AntigravityControlHost(
                automaticSwitching: { @MainActor [weak self] in
                    guard let self else { return false }
                    return self.autoEnabled && self.autoswitchAvailable
                },
                setAutomaticSwitching: { @MainActor [weak self] on in
                    if self?.autoEnabled != on { self?.autoEnabled = on }
                },
                show: { @MainActor [weak self] in self?.showAccounts() },
                reload: { @MainActor [weak self] in await self?.reloadAll() }
            )
        )
        do {
            controlSocket = try AntigravityControlSocket { await control.answer($0) }
            controlSocketFailed = false
            await control.load()
        } catch {
            guard !controlSocketFailed else { return }
            controlSocketFailed = true
            await vault.appendLog(level: "WARNING", message: "Control socket not opened: \(error.localizedDescription)")
        }
    }

    private func showAccounts() {
        UserDefaults.standard.set(ActiveProvider.antigravity.rawValue, forKey: AppPrefs.selectedProvider)
        open(nil)
        tab = .accounts
        showWindow?()
    }

    private func schedule(every interval: TimeInterval, tolerance: TimeInterval,
                          _ action: @escaping @MainActor (AntigravityAppModel) async -> Void) {
        let t = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.startupComplete else { return }
                await action(self)
            }
        }
        t.tolerance = tolerance
        timers.append(t)
    }

    private func startEventSubscription() {
        eventTask?.cancel()
        let eng = engine
        eventTask = Task { [weak self] in
            let stream = await eng.eventStream()
            for await event in stream {
                guard !Task.isCancelled else { break }
                await MainActor.run { [weak self] in
                    self?.handle(event)
                }
            }
        }
    }

    private func startCoordinatorSubscription() {
        coordinatorTask?.cancel()
        let coord = coordinator
        coordinatorTask = Task { [weak self] in
            let stream = await coord.stateStream()
            for await state in stream {
                guard !Task.isCancelled else { break }
                await MainActor.run { [weak self] in
                    self?.coordinatorState = state
                }
            }
        }
    }

    private func applyAutoEnabled() {
        guard startupComplete else { return }
        let eng = engine
        if autoEnabled && autoswitchAvailable {
            autoStatus = .starting
            Task { await eng.start() }
        } else {
            watchdogTask?.cancel()
            watchdogTask = nil
            autoStatus = .stopped
            nextPollAt = nil
            Task { await eng.stop() }
        }
    }

    private func handle(_ event: AntigravityAutoEvent) {
        autoEvents.insert(event, at: 0)
        if autoEvents.count > 100 {
            autoEvents.removeLast(autoEvents.count - 100)
        }
        switch event {
        case .poll(let ts, _, _, _, _, _, _, _):
            lastPollAt = ts
            autoStatus = .watching
            checkWatchedFiles()
        case .sleep(_, _, let until):
            nextPollAt = until
            autoStatus = .watching
        case .noSwitch(_, let reason, let detail):
            lastDecision = detail.map { "\(reason) (\($0))" } ?? reason
            if reason == "quota-exhausted-no-candidate" || reason == "no-under-line-candidate" || reason == "no-eligible-account" {
                postDeduplicatedNotification(
                    key: "no-switch:\(reason)",
                    title: "Antigravity: Cannot switch account",
                    body: detail ?? reason
                )
            } else if reason == "below-threshold" {
                lastNotifiedAtByKey = lastNotifiedAtByKey.filter {
                    $0.key != "error" && $0.key != "all-exhausted" && !$0.key.hasPrefix("no-switch:")
                }
            }
        case .switched(_, let trigger, _, _, let toSlot, _, let warnings):
            lastNotifiedAtByKey = lastNotifiedAtByKey.filter {
                !$0.key.hasPrefix("keychain-drift:") && !$0.key.hasPrefix("no-switch:")
                    && $0.key != "error" && $0.key != "recovery" && $0.key != "all-exhausted"
            }
            if warnings.isEmpty {
                lastDecision = "switched → #\(toSlot) (\(trigger))"
            } else {
                lastDecision = "partial switch → #\(toSlot) (\(warnings.count) warning)"
                notice = warnings.joined(separator: " · ")
                postNotification(for: event)
            }
            Task { await reloadAll() }
        case .quarantined:
            postNotification(for: event)
            Task { await reloadAll() }
        case .allExhausted:
            if shouldNotify(key: "all-exhausted") {
                postNotification(for: event)
            }
            Task { await reloadAll() }
        case .keychainDriftDetected(_, let expectedSlot, _, let actualEmail, _):
            if shouldNotify(key: "keychain-drift:\(expectedSlot):\(actualEmail ?? "empty")") {
                postNotification(for: event)
            }
            Task { await reloadAll() }
        case .unquarantined:
            Task { await reload() }
        case .error(_, let message):
            autoStatus = .error(message)
            lastDecision = message
            actionError = message
            postDeduplicatedNotification(
                key: "error",
                title: "Antigravity: Autoswitch error",
                body: message
            )
        }
    }

    private func shouldNotify(key: String) -> Bool {
        let now = Date()
        if let last = lastNotifiedAtByKey[key], now.timeIntervalSince(last) < notificationDedupeSeconds {
            return false
        }
        lastNotifiedAtByKey[key] = now
        return true
    }

    private func postDeduplicatedNotification(key: String, title: String, body: String) {
        guard shouldNotify(key: key) else { return }
        notifier.post(title: title, body: body)
    }

    private func postNotification(for event: AntigravityAutoEvent) {
        guard let note = event.notification else { return }
        let title: String
        if note.title.hasPrefix("Antigravity: ") {
            title = note.title
        } else if note.title.hasPrefix("Antigravity ") {
            title = "Antigravity: " + String(note.title.dropFirst("Antigravity ".count))
        } else {
            title = "Antigravity: \(note.title)"
        }
        notifier.post(title: title, body: note.body)
    }

    // MARK: - File Watcher & Reloading

    private func checkWatchedFiles() {
        let stamps = [
            vault.accountsURL, vault.settingsURL, vault.cacheDirectoryURL.appendingPathComponent("usage.json"),
            vault.switchesURL, vault.logURL,
        ].map { FileStamp($0.path) }
        guard stamps != watched else { return }
        watched = stamps
        Task { await reloadAll() }
    }

    func reloadAll() async {
        await reload()
        await loadConfig()
        if NSApp.showsContent { reloadHistoryAndLog() }
        await loadUnclaimed()
    }

    func reload() async {
        if loadInFlight {
            reloadQueued = true
            return
        }
        loadInFlight = true
        defer {
            loadInFlight = false
            if reloadQueued {
                reloadQueued = false
                Task { await reload() }
            }
        }
        do {
            let roster = try await usageService.listAccounts()
            applyRoster(roster)
            coordinatorState = await coordinator.refreshSessionState()
            refreshError = nil
        } catch {
            refreshError = error.localizedDescription
        }
    }

    private func applyRoster(_ roster: AntigravityRoster) {
        accounts = roster.accounts.sorted { $0.number < $1.number }
        activeAccount = roster.activeAccount
        driftedLiveEmail = roster.driftedLiveEmail
        if driftedLiveEmail == nil {
            lastNotifiedAtByKey = lastNotifiedAtByKey.filter { !$0.key.hasPrefix("keychain-drift:") }
        }
        liveProcessWarning = nil
        loadedAt = Date()
        recordSparklineSamples(from: accounts)
        reconcileVerifyingAccounts()
    }

    private func recordSparklineSamples(from accounts: [AntigravityAccount]) {
        for acct in accounts {
            if let pct = acct.displayUsage?.gemini.fiveHour?.usedPct {
                let key = acct.email.lowercased()
                var arr = geminiSamples[key] ?? []
                if arr.last != pct {
                    arr.append(pct)
                    if arr.count > 48 { arr.removeFirst(arr.count - 48) }
                    geminiSamples[key] = arr
                }
            }
        }
    }

    func loadConfig() async {
        do {
            let loaded = try await vault.loadSettings()
            antigravitySettings = loaded
            settings = loaded.toConfigSettings()
            configError = nil
        } catch {
            configError = error.localizedDescription
        }
    }

    func reloadHistoryAndLog() {
        let stamps = [vault.switchesURL, vault.logURL].map { FileStamp($0.path) }
        guard stamps != readLogs else { return }
        readLogs = stamps
        history = vault.readSwitchHistory(limit: 100)
        parsedLogLines = vault.readLogLines(maxBytes: 256 * 1024)
    }

    func loadUnclaimed() async {
        do {
            unclaimed = try await vault.unclaimedEntries()
        } catch {
            pageError = error.localizedDescription
        }
    }

    // MARK: - Navigation & Helpers

    func open(_ next: AntigravityPage?) {
        if page == .loginURL && next != .loginURL {
            noBrowserSession?.cancel()
            noBrowserSession = nil
        }
        pageError = nil
        page = next
    }

    var generalSettings: [ConfigSetting] {
        let autoswitchTabKeys: Set<String> = [
            "antigravity.pool",
            "antigravity.restartHerdrSessions",
        ]
        return settings.filter {
            $0.section != SettingsLayout.autoswitchSection && !autoswitchTabKeys.contains($0.key)
        }
    }

    var autoswitchSettings: [ConfigSetting] {
        SettingsLayout.autoswitch(settings)
    }

    func setting(_ key: String) -> ConfigSetting? {
        settings.first { $0.key == key }
    }

    func fiveHourLine(_ account: AntigravityAccount? = nil) -> Double {
        account?.threshold ?? antigravitySettings.threshold
    }

    func sevenDayLine(_ account: AntigravityAccount? = nil) -> Double {
        antigravitySettings.weeklyThreshold ?? account?.threshold ?? antigravitySettings.threshold
    }

    func sparkline(for account: AntigravityAccount) -> [Double] {
        geminiSamples[account.email.lowercased()] ?? []
    }

    func label(forSlot number: Int?) -> String {
        guard let number else { return "—" }
        if let acct = accounts.first(where: { $0.number == number }) {
            return "#\(number) · \(acct.shortName)"
        }
        return "#\(number)"
    }

    var statusTone: SlotHealth.Tone {
        guard let active = activeAccount else { return .neutral }
        return active.health(for: antigravitySettings.pool).tone
    }

    // MARK: - Refresh Actions

    func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        refreshError = nil
        actionError = nil
        notice = nil
        rowErrors.removeAll()
        defer { refreshing = false }
        let ignoreDisabled = UserDefaults.standard.bool(forKey: AppPrefs.ignoreDisabled)
        do {
            let roster = try await usageService.refreshAll(ignoreDisabled: ignoreDisabled, force: true)
            applyRoster(roster)
            coordinatorState = await coordinator.refreshSessionState()
            reloadHistoryAndLog()
        } catch {
            refreshError = error.localizedDescription
        }
    }

    func refreshSlot(_ slot: Int) async {
        guard !probingSlots.contains(slot) else { return }
        probingSlots.insert(slot)
        rowErrors[slot] = nil
        defer { probingSlots.remove(slot) }
        do {
            let updated = try await usageService.refreshSlot(slot, force: true)
            await reload()
            reloadHistoryAndLog()
            if updated.health(for: antigravitySettings.pool).verificationURL == nil {
                cancelVerificationPolling(accountID: updated.id)
            }
        } catch {
            if AntigravityHealth.extractVerificationURL(from: error.localizedDescription) != nil {
                await reload()
            } else {
                rowErrors[slot] = error.localizedDescription
            }
        }
    }

    func openVerification(accountID: String, url: URL) {
        NSWorkspace.shared.open(url)
        startVerificationPolling(accountID: accountID)
    }

    private func startVerificationPolling(accountID rawID: String) {
        let accountID = rawID.lowercased()
        verificationTasks[accountID]?.task.cancel()
        let token = UUID()
        verifyingAccounts.insert(accountID)
        if let slot = accounts.first(where: { $0.id == accountID })?.number {
            rowErrors[slot] = nil
        }

        let task = Task { [weak self] in
            defer {
                if let self, self.verificationTasks[accountID]?.id == token {
                    self.verificationTasks.removeValue(forKey: accountID)
                    self.verifyingAccounts.remove(accountID)
                }
            }

            let maxAttempts = 12
            for attempt in 0..<maxAttempts {
                let delay: Duration = (attempt == 0) ? .seconds(5) : .seconds(8)
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }
                guard let slot = self.accounts.first(where: { $0.id == accountID })?.number else {
                    return
                }

                var refreshed: AntigravityAccount?
                do {
                    refreshed = try await self.usageService.refreshSlot(slot, force: true)
                } catch {
                    // Keep polling silently while verification propagates; reload reflects stored health.
                }
                guard !Task.isCancelled else { return }
                await self.reload()
                if refreshed != nil {
                    self.rowErrors[slot] = nil
                    self.reloadHistoryAndLog()
                }
                guard !Task.isCancelled else { return }

                let current = refreshed ?? self.accounts.first { $0.id == accountID }
                let stillNeedsVerification = current?.health(for: self.antigravitySettings.pool).verificationURL != nil
                if !stillNeedsVerification {
                    return
                }
            }
        }
        verificationTasks[accountID] = (id: token, task: task)
    }

    private func cancelVerificationPolling(accountID rawID: String) {
        let accountID = rawID.lowercased()
        verificationTasks.removeValue(forKey: accountID)?.task.cancel()
        verifyingAccounts.remove(accountID)
    }

    private func cancelAllVerificationPolling() {
        for (_, entry) in verificationTasks {
            entry.task.cancel()
        }
        verificationTasks.removeAll()
        verifyingAccounts.removeAll()
    }

    private func reconcileVerifyingAccounts() {
        guard !verifyingAccounts.isEmpty else { return }
        for accountID in Array(verifyingAccounts) {
            let stillNeedsVerification = accounts.first { $0.id == accountID }?
                .health(for: antigravitySettings.pool).verificationURL != nil
            if !stillNeedsVerification {
                cancelVerificationPolling(accountID: accountID)
            }
        }
    }

    // MARK: - Account Lifecycle Actions

    var herdrSessions: [AntigravitySessionSnapshot] {
        coordinatorState.sessions.filter(\.managedByHerdr)
    }

    func isActive(_ account: AntigravityAccount) -> Bool {
        let sessions = herdrSessions
        return sessions.isEmpty ? account.active : sessions.contains { $0.verifiedEmail?.lowercased() == account.id }
    }

    func needsAgySync(_ account: AntigravityAccount) -> Bool {
        herdrSessions.contains { $0.verifiedEmail != nil && $0.verifiedEmail?.lowercased() != account.id }
    }

    func addCurrent() async {
        await runListAction(successNotice: nil) {
            try await self.captureAndSwitch()
        }
    }

    func signInInteractive() async {
        await runListAction(successNotice: nil) {
            try await self.captureAndSwitch { [cli = self.cli] in
                try await cli.loginInteractive()
            }
        }
    }

    private func captureAndSwitch(login: (@Sendable () async throws -> Void)? = nil) async throws {
        notice = nil
        let captured = try await vault.captureLoggedInAccount(restorePrevious: true, login: login)
        notice = "Saved \(captured.shortName) in slot \(captured.number)"
        if captured.active {
            coordinatorState = await coordinator.refreshSessionState()
            guard needsAgySync(captured) else { return }
        }
        do {
            try await requestManualSwitch(slot: captured.number, expectedEmail: captured.email)
        } catch {
            // The account is saved even if the coordinator cannot switch sessions.
            actionError = error.localizedDescription
        }
    }

    func startSignInNoBrowser() async {
        guard !listBusy else { return }
        listBusy = true
        pageError = nil
        actionError = nil
        defer { listBusy = false }
        do {
            noBrowserSession?.cancel()
            let session = try await cli.startLoginNoBrowser()
            noBrowserSession = session
            open(.loginURL)
        } catch {
            actionError = error.localizedDescription
        }
    }

    func completeSignInNoBrowser(code: String) async -> Bool {
        guard !listBusy else { return false }
        guard let session = noBrowserSession else {
            pageError = "No active login session"
            return false
        }
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            pageError = "Paste the authorization code or redirect URL"
            return false
        }
        listBusy = true
        pageError = nil
        defer {
            listBusy = false
            noBrowserSession = nil
        }
        do {
            try await captureAndSwitch {
                _ = try await session.submitCode(trimmed)
            }
            open(nil)
            tab = .accounts
            await reloadAll()
            return true
        } catch {
            pageError = error.localizedDescription
            return false
        }
    }

    func cancelSignInNoBrowser() {
        noBrowserSession?.cancel()
        noBrowserSession = nil
        if page == .loginURL { open(nil) }
    }

    func reauthenticate(slot: Int) async {
        await runSlotAction(slot) {
            if let accountID = self.accounts.first(where: { $0.number == slot })?.id {
                self.cancelVerificationPolling(accountID: accountID)
            }
            try await self.vault.captureLoggedInAccount(expectedSlot: slot, restorePrevious: true) { [cli = self.cli] in
                try await cli.loginInteractive()
            }
            self.notice = "Re-authenticated slot \(slot)"
        }
    }

    func switchTo(slot: Int) async {
        await runSlotAction(slot) {
            self.notice = nil
            let email = self.accounts.first { $0.number == slot }?.email
            try await self.requestManualSwitch(slot: slot, expectedEmail: email)
        }
    }

    private func requestManualSwitch(slot: Int, expectedEmail: String?) async throws {
        let outcome = await engine.switchManually(toSlot: slot, expectedEmail: expectedEmail)
        switch outcome {
        case .switched(let res):
            if !res.warnings.isEmpty { notice = res.warnings.joined(separator: " · ") }
            Task { @MainActor [weak self] in
                await self?.refreshSlot(res.switchResult.toSlot)
            }
        case .noChange(reason: "already-active"):
            return
        case .supersededByManual, .noChange:
            let pending = await coordinator.refreshSessionState().pendingSwitch
            guard pending?.targetSlot == slot, pending?.targetEmail == expectedEmail else {
                throw AntigravityError.ioFailed("Could not switch to slot \(slot). Try again when the current switch finishes.")
            }
        case .failed(let message, _):
            throw AntigravityError.ioFailed(message)
        }
    }

    func resumeSession(id: String) async {
        let result = await coordinator.resumeSession(id: id)
        if !result.warnings.isEmpty {
            notice = result.warnings.joined(separator: " · ")
        } else {
            notice = nil
        }
        await reloadAll()
    }

    func setAlias(slot: Int, alias: String?) async {
        await runSlotAction(slot) {
            try await self.vault.setAlias(slot: slot, alias: alias)
        }
    }

    func setThreshold(slot: Int, pct: Double?) async {
        await runSlotAction(slot) {
            try await self.vault.setThreshold(slot: slot, pct: pct)
        }
    }

    func setPriority(slot: Int, tier: Int?) async {
        await runSlotAction(slot) {
            try await self.vault.setPriority(slot: slot, tier: tier)
        }
    }

    func setDisabled(slot: Int, disabled: Bool) async {
        await runSlotAction(slot) {
            try await self.vault.setDisabled(slot: slot, disabled: disabled)
        }
    }

    func swap(a: Int, b: Int) async {
        await runListAction(successNotice: nil) {
            try await self.vault.swap(a: a, b: b)
        }
    }

    func move(from: Int, to: Int) async {
        await runListAction(successNotice: nil) {
            try await self.vault.move(from: from, to: to)
        }
    }

    func remove(slot: Int) async {
        await runSlotAction(slot) {
            if let accountID = self.accounts.first(where: { $0.number == slot })?.id {
                self.cancelVerificationPolling(accountID: accountID)
            }
            try await self.vault.remove(slot: slot)
        }
    }

    func exportJSON(to url: URL) async {
        await runListAction(successNotice: "Exported to \(url.lastPathComponent)") {
            try await self.vault.exportJSON(to: url)
        }
    }

    func importJSON(from url: URL) async {
        guard !listBusy else { return }
        listBusy = true
        pageError = nil
        actionError = nil
        defer { listBusy = false }
        do {
            let count = try await vault.importJSON(from: url, overwrite: false)
            notice = "Imported \(count) account(s) from \(url.lastPathComponent)"
            await reloadAll()
        } catch {
            actionError = error.localizedDescription
        }
    }

    func purgeUnclaimed(id: String) async {
        guard !listBusy else { return }
        listBusy = true
        pageError = nil
        defer { listBusy = false }
        do {
            try await vault.purgeUnclaimed(id: id)
            await loadUnclaimed()
            await reload()
        } catch {
            pageError = error.localizedDescription
        }
    }

    func purgeAll() async -> Bool {
        guard !listBusy else { return false }
        cancelAllVerificationPolling()
        listBusy = true
        pageError = nil
        defer { listBusy = false }
        do {
            try await coordinator.purgeAll()
            await usageService.store.clearAll()
            geminiSamples.removeAll()
            notice = "Removed all Antigravity data"
            await reloadAll()
            return true
        } catch {
            pageError = error.localizedDescription
            return false
        }
    }

    // MARK: - Config Actions

    func setConfig(key: String, value: String) async {
        do {
            let updated = try await vault.setSetting(key: key, value: value)
            antigravitySettings = updated
            settings = updated.toConfigSettings()
            configError = nil
            await engine.wake()
        } catch {
            configError = error.localizedDescription
        }
    }

    func unsetConfig(key: String) async {
        do {
            let updated = try await vault.unsetSetting(key: key)
            antigravitySettings = updated
            settings = updated.toConfigSettings()
            configError = nil
            await engine.wake()
        } catch {
            configError = error.localizedDescription
        }
    }

    // MARK: - Action Runners

    private func runSlotAction(_ slot: Int, _ body: () async throws -> Void) async {
        guard !busySlots.contains(slot), !listBusy else { return }
        busySlots.insert(slot)
        rowErrors[slot] = nil
        actionError = nil
        defer { busySlots.remove(slot) }
        do {
            try await body()
            await reloadAll()
        } catch {
            rowErrors[slot] = error.localizedDescription
        }
    }

    private func runListAction(successNotice: String?, _ body: () async throws -> Void) async {
        guard !listBusy else { return }
        listBusy = true
        pageError = nil
        actionError = nil
        defer { listBusy = false }
        do {
            try await body()
            if let successNotice { notice = successNotice }
            await reloadAll()
        } catch {
            actionError = error.localizedDescription
        }
    }
}
