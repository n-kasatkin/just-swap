import JustSwapCore
import SwiftUI

/// Antigravity autoswitch engine state, controls (on/off, strategy, pool, thresholds,
/// intervals), and recent events feed.
struct AntigravityAutoswitchTab: View {
    @Bindable var model: AntigravityAppModel
    @State private var showControls = true
    @State private var showEvents = true

    var body: some View {
        let autoswitchKeys = model.autoswitchSettings.filter { $0.key != AntigravityStrategyCard.key }
        let poolSetting = model.setting("antigravity.pool")
        let controlSettings = (poolSetting.map { [$0] } ?? []) + autoswitchKeys

        VStack(alignment: .leading, spacing: Theme.pad) {
            AntigravityLiveStateCard(model: model)
            if model.coordinatorState.pendingSwitch != nil
                || model.coordinatorState.actionRequiredMessage != nil {
                AntigravitySessionsCard(model: model)
            }
            if let err = model.configError { ErrorBanner(text: err) }

            CollapsibleSection(
                title: "Controls",
                count: activeControls(controlSettings),
                total: controlSettings.count + 5,
                expanded: $showControls
            ) {
                ToggleCard(
                    icon: "arrow.triangle.2.circlepath",
                    title: "Auto-switch",
                    description: model.autoswitchAvailable
                        ? "Moves to another Antigravity slot before the active one hits its limit"
                        : "Off for this run (--no-autoswitch)"
                ) {
                    Toggle("", isOn: Binding(
                        get: { model.autoswitchAvailable && model.autoEnabled },
                        set: { model.autoEnabled = $0 }
                    ))
                    .systemSwitch()
                    .disabled(!model.autoswitchAvailable)
                }
                AntigravityStrategyCard(model: model)
                AntigravityRunningSessionsCard(model: model)
                ForEach(controlSettings) { AntigravitySettingRow(model: model, setting: $0) }
            }

            CollapsibleSection(
                title: "Recent events",
                count: min(model.autoEvents.count, 8),
                total: model.autoEvents.count,
                expanded: $showEvents
            ) {
                if model.autoEvents.isEmpty {
                    EmptyState(icon: "tray", text: "No engine events in this session")
                } else {
                    Card {
                        ForEach(Array(model.autoEvents.prefix(8).enumerated()), id: \.offset) { _, ev in
                            let row = AntigravityEventRow.describe(ev)
                            HStack(alignment: .firstTextBaseline, spacing: Theme.gap) {
                                Image(systemName: row.icon).font(Theme.font(11))
                                    .foregroundStyle(row.tone == .warn || row.tone == .bad ? Theme.tone(row.tone) : Theme.muted)
                                    .frame(width: 16)
                                Text(row.text).font(Theme.font(11)).lineLimit(2)
                                Spacer(minLength: 4)
                                Text(Format.clock(ev.timestamp)).font(Theme.figures(10))
                                    .foregroundStyle(Theme.muted)
                            }
                        }
                    }
                }
            }
        }
        .task { if model.settings.isEmpty { await model.loadConfig() } }
    }

    private func activeControls(_ keys: [ConfigSetting]) -> Int {
        (model.autoEnabled && model.autoswitchAvailable ? 1 : 0)
            + (model.setting(AntigravityStrategyCard.key)?.isSet == true ? 1 : 0)
            + (model.setting(AntigravityRunningSessionsCard.policyKey)?.isSet == true ? 1 : 0)
            + (model.setting(AntigravityRunningSessionsCard.herdrKey)?.isSet == true ? 1 : 0)
            + (model.setting(AntigravityRunningSessionsCard.autoContinueKey)?.isSet == true ? 1 : 0)
            + keys.filter(\.isSet).count
    }
}

struct AntigravityLiveStateCard: View {
    @Bindable var model: AntigravityAppModel

    var body: some View {
        Card {
            HStack {
                Text("Engine").font(Theme.font(13, .medium))
                Spacer()
                StatusTag(text: stateText, tone: stateTone)
            }
            if let active = model.activeAccount {
                let fiveLine = model.fiveHourLine(active)
                let sevenLine = model.sevenDayLine(active)
                HStack(spacing: 4) {
                    Text("Active").font(Theme.font(11)).foregroundStyle(Theme.secondary)
                    Text(model.label(forSlot: active.number)).font(Theme.font(11, .medium))
                    Spacer()
                    Text("Switch at \(Format.percent(fiveLine)) · \(model.antigravitySettings.pool.rawValue)")
                        .font(Theme.font(11)).foregroundStyle(Theme.secondary)
                }
                if let usage = active.displayUsage {
                    poolMiniBar(label: "G 5h", pct: usage.gemini.fiveHour?.usedPct, line: fiveLine)
                    poolMiniBar(label: "G 7d", pct: usage.gemini.weekly?.usedPct, line: sevenLine)
                    if usage.thirdParty.hasAnyReading {
                        poolMiniBar(label: "3P 5h", pct: usage.thirdParty.fiveHour?.usedPct, line: fiveLine)
                        poolMiniBar(label: "3P 7d", pct: usage.thirdParty.weekly?.usedPct, line: sevenLine)
                    }
                }
            }
            HStack(alignment: .top, spacing: Theme.pad + 4) {
                Stat(
                    title: "Last poll",
                    value: model.lastPollAt.map { Format.clock($0, seconds: true) } ?? "—"
                )
                Stat(title: "Next poll", value: nextPoll)
                if let decision = model.lastDecision {
                    Stat(title: "Last decision", value: decision)
                }
            }
        }
    }

    @ViewBuilder
    private func poolMiniBar(label: String, pct: Double?, line: Double) -> some View {
        if let pct {
            HStack(spacing: Theme.gap) {
                Text(label).font(Theme.mono(10)).foregroundStyle(Theme.secondary)
                    .frame(width: Theme.scaled(30), alignment: .leading)
                UsageBar(pct: pct, color: Theme.bar(pct, line: line), line: line)
                Text(Format.percent(pct)).font(Theme.mono(11, .medium))
                    .foregroundStyle(pct >= 100 ? Theme.bad : Theme.primary)
                    .frame(width: Theme.windowValue, alignment: .trailing)
            }
        }
    }

    private var nextPoll: String {
        guard let until = model.nextPollAt else { return "—" }
        return until > Date() ? "in \(Format.countdown(to: until))" : Format.clock(until, seconds: true)
    }

    private var stateText: String {
        switch model.autoStatus {
        case .stopped: return model.autoswitchAvailable ? "Off" : "Disabled"
        case .starting: return "Starting"
        case .watching: return "Watching"
        case .error: return "Error"
        }
    }

    private var stateTone: SlotHealth.Tone {
        switch model.autoStatus {
        case .watching: return .good
        case .starting: return .warn
        case .error: return .bad
        case .stopped: return .neutral
        }
    }
}

struct AntigravityStrategyCard: View {
    static let key = "autoswitch.strategy"
    @Bindable var model: AntigravityAppModel
    @State private var showInfo = false

    var body: some View {
        let s = model.setting(Self.key)
        let current = s?.value.stringValue ?? s?.default?.stringValue ?? "best"
        Card {
            HStack(alignment: .center, spacing: Theme.gap) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(Theme.font(15)).foregroundStyle(Theme.secondary).frame(width: 16)
                Text("Strategy").font(Theme.font(13, .medium))
                Button { showInfo.toggle() } label: {
                    Image(systemName: "info.circle").font(Theme.font(12)).foregroundStyle(Theme.muted)
                }
                .buttonStyle(.plain)
                .help("What each strategy does")
                .accessibilityLabel("What each strategy does")
                .popover(isPresented: $showInfo, arrowEdge: .bottom) { StrategyInfoView(current: current) }
                Spacer(minLength: Theme.gap)
                AntigravityChoicePicker(model: model, key: Self.key) { StrategyInfo.entry($0)?.title ?? $0 }
                if s?.isSet == true {
                    Button { Task { await model.unsetConfig(key: Self.key) } } label: {
                        Image(systemName: "arrow.uturn.backward").font(Theme.font(11))
                    }
                    .buttonStyle(.plain).foregroundStyle(Theme.muted).help("Reset to default")
                }
            }
            if let text = StrategyInfo.summary(current) {
                Text(text).font(Theme.font(11)).foregroundStyle(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("\(Self.key) · \(current)").font(Theme.mono(10)).foregroundStyle(Theme.muted)
        }
    }
}

struct AntigravityRunningSessionsCard: View {
    static let policyKey = "antigravity.liveProcessPolicy"
    static let herdrKey = "antigravity.restartHerdrSessions"
    static let autoContinueKey = "antigravity.autoContinueOnQuotaInterrupt"
    @Bindable var model: AntigravityAppModel

    var body: some View {
        let policySetting = model.setting(Self.policyKey)
        let policy = model.antigravitySettings.liveProcessPolicy
        let allowsHerdr = policy.allowsHerdrRestartControl
        let allowsAutoContinue = allowsHerdr && model.antigravitySettings.restartHerdrSessions

        Card {
            HStack(alignment: .center, spacing: Theme.gap) {
                Image(systemName: "terminal")
                    .font(Theme.font(14)).foregroundStyle(Theme.secondary).frame(width: 16)
                Text("Running sessions").font(Theme.font(13, .medium))
                Spacer(minLength: Theme.gap)
                AntigravityChoicePicker(model: model, key: Self.policyKey) { raw in
                    AntigravityLiveProcessPolicy.parse(raw).policy.label
                }
                if policySetting?.isSet == true {
                    Button { Task { await model.unsetConfig(key: Self.policyKey) } } label: {
                        Image(systemName: "arrow.uturn.backward").font(Theme.font(11))
                    }
                    .buttonStyle(.plain).foregroundStyle(Theme.muted).help("Reset to Smart switch")
                }
            }

            Text(policy.summary)
                .font(Theme.font(11))
                .foregroundStyle(policy.isUnknown ? Theme.warn : Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if model.antigravitySettings.warnMigrationNoticePending {
                HStack(alignment: .top, spacing: Theme.gap) {
                    Image(systemName: "info.circle").font(Theme.font(11)).foregroundStyle(Theme.accentInk)
                    Text("Legacy 'Warn only' moved to Smart switch so active turns finish before switching.")
                        .font(Theme.font(10))
                        .foregroundStyle(Theme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    ChipButton(title: "Got it", icon: nil) {
                        Task { await model.acknowledgeWarnMigrationNotice() }
                    }
                }
                .padding(6)
                .background(Theme.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
            }

            Rectangle().fill(Theme.hairline).frame(height: 1)

            HStack(alignment: .center, spacing: Theme.gap) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Resume Herdr sessions")
                        .font(Theme.font(12, .medium))
                        .foregroundStyle(allowsHerdr ? Theme.primary : Theme.muted)
                    Text(allowsHerdr
                         ? "Resume verified idle Herdr panes by exact conversation ID after switching"
                         : "Smart switch only; your preference is preserved while inactive")
                        .font(Theme.font(10))
                        .foregroundStyle(Theme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Toggle("", isOn: Binding(
                    get: { model.antigravitySettings.restartHerdrSessions },
                    set: { v in Task { await model.setConfig(key: Self.herdrKey, value: v ? "true" : "false") } }
                ))
                .systemSwitch()
                .disabled(!allowsHerdr)
            }
            .opacity(allowsHerdr ? 1 : 0.6)

            HStack(alignment: .center, spacing: Theme.gap) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Auto-continue interrupted sessions on quota limit")
                        .font(Theme.font(12, .medium))
                        .foregroundStyle(allowsAutoContinue ? Theme.primary : Theme.muted)
                    Text(allowsAutoContinue
                         ? "Send one continuation prompt to working panes and revive in-flight subagents after a 429 switch"
                         : "Requires Smart switch and Resume Herdr sessions")
                        .font(Theme.font(10))
                        .foregroundStyle(Theme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Toggle("", isOn: Binding(
                    get: { model.antigravitySettings.autoContinueOnQuotaInterrupt },
                    set: { v in Task { await model.setConfig(key: Self.autoContinueKey, value: v ? "true" : "false") } }
                ))
                .systemSwitch()
                .disabled(!allowsAutoContinue)
            }
            .opacity(allowsAutoContinue ? 1 : 0.6)

            Text("\(Self.policyKey) · \(policy.rawValue)")
                .font(Theme.mono(10)).foregroundStyle(Theme.muted)
        }
    }
}

struct AntigravityChoicePicker: View {
    @Bindable var model: AntigravityAppModel
    var key: String
    var label: (String) -> String = { $0 }

    var body: some View {
        let s = model.setting(key)
        let current = s?.value.stringValue ?? ""
        let choices = s?.choices ?? [current].filter { !$0.isEmpty }
        Menu {
            ForEach(choices, id: \.self) { c in
                Button(label(c)) { Task { await model.setConfig(key: key, value: c) } }
            }
        } label: {
            HStack(spacing: 4) {
                Text(current.isEmpty ? "—" : label(current)).font(Theme.font(12, .medium))
                Image(systemName: "chevron.up.chevron.down").font(Theme.font(9, .medium)).foregroundStyle(Theme.secondary)
            }
            .padding(.horizontal, Theme.gap)
            .frame(height: 20)
            .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous).stroke(Theme.hairline, lineWidth: 1))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .fixedSize()
        .disabled(choices.count < 2)
    }
}

/// Schema-driven setting row for `AntigravitySettings` keys.
struct AntigravitySettingRow: View {
    @Bindable var model: AntigravityAppModel
    let setting: ConfigSetting
    @State private var text = ""
    @FocusState private var focused: Bool
    @State private var committed: String?

    var body: some View {
        Card {
            HStack(alignment: .center, spacing: Theme.gap) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(setting.name).font(Theme.font(13, .medium))
                    if let help = setting.help, !help.isEmpty {
                        Text(SettingRow.caption(help)).font(Theme.font(11)).foregroundStyle(Theme.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(caption).font(Theme.mono(10)).foregroundStyle(Theme.muted)
                }
                Spacer(minLength: 8)
                control
                if setting.isSet {
                    Button {
                        Task { await model.unsetConfig(key: setting.key) }
                    } label: {
                        Image(systemName: "arrow.uturn.backward").font(Theme.font(11))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.muted)
                    .help("Reset to default")
                }
            }
        }
        .onAppear { text = setting.value.cliValue ?? "" }
        .onChange(of: setting.value) { _, v in
            text = v.cliValue ?? ""
            committed = nil
        }
    }

    private var caption: String {
        var parts = [setting.key]
        if let d = setting.default { parts.append("default \(d)") }
        if let lo = setting.min, let hi = setting.max {
            parts.append("\(JSONScalar.number(lo))–\(JSONScalar.number(hi))")
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var control: some View {
        switch setting.effectiveKind {
        case "bool":
            Toggle("", isOn: Binding(
                get: { setting.value.boolValue == true },
                set: { v in Task { await model.setConfig(key: setting.key, value: v ? "true" : "false") } }
            ))
            .systemSwitch()
        case "choice":
            Picker("", selection: Binding(
                get: { setting.value.stringValue ?? "" },
                set: { v in Task { await model.setConfig(key: setting.key, value: v) } }
            )) {
                ForEach(setting.choices ?? [setting.value.stringValue ?? ""], id: \.self) { Text($0).tag($0) }
            }
            .labelsHidden().fixedSize()
            .font(Theme.font(12))
        default:
            TextField(setting.value == .null ? "unset" : "", text: $text)
                .textFieldStyle(.roundedBorder)
                .font(Theme.font(12).monospacedDigit())
                .frame(width: setting.effectiveKind == "string" ? 100 : 56)
                .multilineTextAlignment(.trailing)
                .focused($focused)
                .onSubmit(commit)
                .onChange(of: focused) { _, now in if !now { commit() } }
        }
    }

    private func commit() {
        let v = text.trimmingCharacters(in: .whitespaces)
        guard v != committed else { return }
        committed = v
        if v.isEmpty {
            if setting.isSet { Task { await model.unsetConfig(key: setting.key) } }
        } else if v != setting.value.cliValue {
            Task { await model.setConfig(key: setting.key, value: v) }
        }
    }
}

private enum AntigravityEventRow {
    static func describe(_ event: AntigravityAutoEvent) -> (icon: String, tone: SlotHealth.Tone, text: String) {
        switch event {
        case .poll(_, let activeSlot, _, _, _, _, let pool, let errors):
            let slotLabel = activeSlot.map { "#\($0)" } ?? "none"
            let errSuffix = errors.isEmpty ? "" : " (\(errors.count) err)"
            return ("antenna.radiowaves.left.and.right", errors.isEmpty ? .neutral : .warn, "Polled \(slotLabel) [\(pool.rawValue)]\(errSuffix)")
        case .switched(_, let trigger, let fromSlot, _, let toSlot, let toEmail, let warnings):
            let from = fromSlot.map { "#\($0)" } ?? "—"
            if warnings.isEmpty {
                return ("arrow.triangle.2.circlepath", .good, "Switched \(from) → #\(toSlot) (\(toEmail)) · \(trigger)")
            }
            return ("exclamationmark.triangle", .warn, "Partial switch \(from) → #\(toSlot) (\(toEmail)) · \(warnings.first ?? "")")
        case .noSwitch(_, let reason, let detail):
            return ("checkmark.circle", .neutral, detail.map { "\(reason): \($0)" } ?? reason)
        case .deferred(_, let reason, let pids):
            return ("pause.circle", .warn, "\(reason) (PID \(pids.map(String.init).joined(separator: ",")))")
        case .quarantined(_, let slot, let email, let reason):
            return ("nosign", .bad, "Quarantined #\(slot) (\(email)): \(reason)")
        case .unquarantined(_, let slot, let email):
            return ("checkmark.shield", .good, "Unquarantined #\(slot) (\(email))")
        case .allExhausted(_, let resetAt):
            let when = resetAt.map { " · resets \(Format.clock($0))" } ?? ""
            return ("hourglass", .bad, "All accounts exhausted\(when)")
        case .keychainDriftDetected(_, let expectedSlot, _, let actualEmail, let reasserted):
            let verb = reasserted ? "re-asserted" : "detected"
            return ("exclamationmark.triangle", .warn, "Keychain drift \(verb): expected #\(expectedSlot), found \(actualEmail ?? "empty")")
        case .sleep(_, let seconds, _):
            return ("moon.zzz", .neutral, "Sleeping \(Int(seconds))s")
        case .error(_, let message):
            return ("exclamationmark.octagon", .bad, message)
        }
    }
}
