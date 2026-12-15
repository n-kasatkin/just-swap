import JustSwapCore
import SwiftUI

/// The in-popover settings page: app switches, the status item, and every
/// `cswap config` key outside `autoswitch.*` (those live on the Autoswitch
/// tab), rendered from the core's schema (kind, bounds, choices, help).
struct SettingsPage: View {
    @Bindable var model: AppModel
    @Bindable var antigravity: AntigravityAppModel
    @AppStorage(MenuBarPrefs.logo) private var showLogo = true
    @AppStorage(MenuBarPrefs.account) private var showAccount = false
    @AppStorage(MenuBarPrefs.organization) private var showOrganization = false
    @AppStorage(MenuBarPrefs.fiveHour) private var showFiveHour = false
    @AppStorage(MenuBarPrefs.sevenDay) private var showSevenDay = false
    @AppStorage(MenuBarPrefs.hidden) private var iconHidden = false
    @AppStorage(MenuBarPrefs.separator) private var separator = TitleSeparator.standard
    @AppStorage(MenuBarPrefs.customSeparator) private var customSeparator = ""
    @AppStorage(MenuBarPrefs.followActiveClaude) private var followActiveClaude = true
    @AppStorage(MenuBarPrefs.followActiveAntigravity) private var followActiveAntigravity = true
    @AppStorage(MenuBarPrefs.pinnedAccounts) private var pinnedJSON = "[]"
    @AppStorage(MenuBarPrefs.hiddenAccounts) private var hiddenJSON = "[]"
    @AppStorage(MenuBarPrefs.antigravityShow3P) private var showAntigravity3P = false
    @AppStorage(AppPrefs.ignoreDisabled) private var ignoreDisabled = false
    @AppStorage(AppPrefs.showLogTab) private var showLogTab = false
    @Bindable private var textSize = TextSize.shared
    @State private var expanded: Set<String> = ["app", "menubar"]

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.pad) {
            if let err = model.configError { ErrorBanner(text: err) }

            CollapsibleSection(title: "App", count: appSetCount, total: 3, expanded: binding("app")) {
                ToggleCard(icon: "power", title: "Launch at login", description: "Start the menu bar app when you log in") {
                    Toggle("", isOn: Binding(get: { model.launchAtLogin }, set: { model.launchAtLogin = $0 }))
                        .systemSwitch()
                }
                ToggleCard(icon: "eye.slash", title: "Ignore disabled", description: "Refresh skips disabled accounts") {
                    Toggle("", isOn: $ignoreDisabled).systemSwitch()
                }
                ToggleCard(icon: "text.alignleft", title: "Show log tab", description: "The tail of claude-swap.log as a fourth tab") {
                    Toggle("", isOn: $showLogTab).systemSwitch()
                }
                ToggleCard(icon: "textformat.size", title: "Text size",
                           description: "Body text in points; the rest scales with it") {
                    HStack(spacing: 4) {
                        Text("\(Int(textSize.points)) pt").font(Theme.figures(12, .medium)).fixedSize()
                        Stepper("", value: $textSize.points, in: AppPrefs.textSizes, step: 1)
                            .labelsHidden().controlSize(.small)
                            .accessibilityLabel("Text size")
                            .accessibilityValue("\(Int(textSize.points)) points")
                    }
                }
            }

            CollapsibleSection(title: "Menu bar", count: menuBarSetCount, total: 9, expanded: binding("menubar")) {
                ToggleCard(icon: "circle.dotted.circle", title: "Show logo",
                           description: "The app mark. Comes back on its own when nothing else is shown.") {
                    Toggle("", isOn: $showLogo).systemSwitch()
                }
                ToggleCard(icon: "person.crop.circle", title: "Show account name",
                           description: "Alias or email name of visible accounts") {
                    Toggle("", isOn: $showAccount).systemSwitch()
                }
                ToggleCard(icon: "building.2", title: "Show organization name",
                           description: "Organization of visible accounts, when they have one") {
                    Toggle("", isOn: $showOrganization).systemSwitch()
                }
                ToggleCard(icon: "clock", title: "Show 5h %", description: "Usage of each visible account's 5-hour window") {
                    Toggle("", isOn: $showFiveHour).systemSwitch()
                }
                ToggleCard(icon: "calendar", title: "Show 7d %", description: "Usage of each visible account's 7-day window") {
                    Toggle("", isOn: $showSevenDay).systemSwitch()
                }
                ToggleCard(icon: "textformat", title: "Separator",
                           description: "Between the name, organization and percentages") {
                    separatorControl
                }
                ToggleCard(icon: "dot.radiowaves.left.and.right", title: "Follow active Claude",
                           description: "Automatically show the active Claude account in the menu bar") {
                    Toggle("", isOn: $followActiveClaude).systemSwitch()
                }
                ToggleCard(icon: "sparkles", title: "Follow active Antigravity",
                           description: "Automatically show the active Antigravity account in the menu bar") {
                    Toggle("", isOn: $followActiveAntigravity).systemSwitch()
                }
                ToggleCard(icon: "square.stack.3d.up", title: "Show Antigravity 3P in menu bar",
                           description: "Append Claude & GPT (3P) usage beside Gemini (Gemini-only by default)") {
                    Toggle("", isOn: $showAntigravity3P).systemSwitch()
                }
                if !model.accounts.isEmpty || !antigravity.accounts.isEmpty {
                    menuBarAccountsCard
                }
                ToggleCard(icon: "menubar.dock.rectangle", title: "Hide menu bar icon",
                           description: "Removes the icon; the app and autoswitch keep running. Open just swap again from Applications or Spotlight to get this window back.") {
                    Toggle("", isOn: $iconHidden).systemSwitch()
                }
            }

            ForEach(SettingsLayout.generalSections(model.settings), id: \.section) { group in
                CollapsibleSection(title: group.section.prefix(1).uppercased() + group.section.dropFirst(),
                                   count: group.settings.filter(\.isSet).count, total: group.settings.count,
                                   expanded: binding(group.section)) {
                    ForEach(group.settings) { SettingRow(model: model, setting: $0) }
                }
            }
            if !antigravity.generalSettings.isEmpty {
                let agSettings = antigravity.generalSettings
                CollapsibleSection(
                    title: "Antigravity",
                    count: agSettings.filter(\.isSet).count,
                    total: agSettings.count,
                    expanded: binding("antigravity")
                ) {
                    if let err = antigravity.configError { ErrorBanner(text: err) }
                    ForEach(agSettings) { AntigravitySettingRow(model: antigravity, setting: $0) }
                }
            }
            if model.settings.isEmpty && model.configError == nil {
                EmptyState(icon: "hourglass", text: "Loading settings…")
            }
            Text(aboutLine).font(Theme.figures(10)).foregroundStyle(Theme.muted)
                .frame(maxWidth: .infinity, alignment: .center)
        }
        .task {
            await model.loadConfig()
            await antigravity.loadConfig()
        }
    }

    private var menuBarAccountsCard: some View {
        let claudeRows = model.accounts.sorted { $0.number < $1.number }
        let agRows = antigravity.accounts.sorted { $0.number < $1.number }
        return Card {
            Text("Accounts in menu bar")
                .font(Theme.font(12, .medium))
                .foregroundStyle(Theme.primary)
            if !claudeRows.isEmpty {
                Text("Claude")
                    .font(Theme.font(10, .semibold))
                    .foregroundStyle(Theme.muted)
                ForEach(claudeRows) { row in
                    let key = MenuBarAccountVisibility.key(provider: .claude, email: row.email)
                    HStack(spacing: Theme.gap) {
                        SlotTile(number: row.number, active: row.active, size: 18)
                        Text(model.shortName(row))
                            .font(Theme.font(12, .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 4)
                        Toggle("", isOn: accountVisibilityBinding(key: key, isActive: row.active, followActive: followActiveClaude))
                            .systemSwitch()
                            .accessibilityLabel("Show Claude \(model.shortName(row)) in menu bar")
                    }
                }
            }
            if !claudeRows.isEmpty && !agRows.isEmpty {
                Rectangle().fill(Theme.hairline).frame(height: 1)
            }
            if !agRows.isEmpty {
                Text("Antigravity")
                    .font(Theme.font(10, .semibold))
                    .foregroundStyle(Theme.muted)
                ForEach(agRows) { acct in
                    let key = MenuBarAccountVisibility.key(provider: .antigravity, email: acct.email)
                    HStack(spacing: Theme.gap) {
                        SlotTile(number: acct.number, active: acct.active, size: 18)
                        Text(acct.shortName)
                            .font(Theme.font(12, .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 4)
                        Toggle("", isOn: accountVisibilityBinding(key: key, isActive: acct.active, followActive: followActiveAntigravity))
                            .systemSwitch()
                            .accessibilityLabel("Show Antigravity \(acct.shortName) in menu bar")
                    }
                }
            }
        }
    }

    private func accountVisibilityBinding(key: String, isActive: Bool, followActive: Bool) -> Binding<Bool> {
        Binding(
            get: {
                let vis = MenuBarAccountVisibility(pinnedJSON: pinnedJSON, hiddenJSON: hiddenJSON)
                return vis.isVisible(key: key, isActive: isActive, followActive: followActive)
            },
            set: { visible in
                var vis = MenuBarAccountVisibility(pinnedJSON: pinnedJSON, hiddenJSON: hiddenJSON)
                vis.setVisible(key: key, visible: visible, isActive: isActive, followActive: followActive)
                pinnedJSON = vis.pinnedJSON
                hiddenJSON = vis.hiddenJSON
            }
        )
    }

    /// A preset, or Custom with a field of up to `TitleSeparator.customMaxLength` characters.
    private var separatorControl: some View {
        HStack(spacing: 4) {
            if separator == TitleSeparator.customTag {
                TextField(TitleSeparator.standard, text: $customSeparator)
                    .textFieldStyle(.roundedBorder)
                    .font(Theme.font(12))
                    .frame(width: 36)
                    .onChange(of: customSeparator) { _, v in
                        if v.count > TitleSeparator.customMaxLength {
                            customSeparator = String(v.prefix(TitleSeparator.customMaxLength))
                        }
                    }
                    .accessibilityLabel("Custom separator")
            }
            Picker("", selection: Binding(
                get: { TitleSeparator.presets.contains(separator) || separator == TitleSeparator.customTag
                    ? separator : TitleSeparator.standard },
                set: { separator = $0 }
            )) {
                ForEach(TitleSeparator.presets, id: \.self) { p in
                    Text(p == " " ? "a b (space)" : "a\(p)b").tag(p)
                }
                Divider()
                Text("Custom…").tag(TitleSeparator.customTag)
            }
            .labelsHidden().fixedSize()
            .controlSize(.small)
            .accessibilityLabel("Separator")
        }
    }

    private var appSetCount: Int {
        [model.launchAtLogin, ignoreDisabled, showLogTab].filter { $0 }.count
    }

    private var menuBarSetCount: Int {
        [showLogo, showAccount, showOrganization, showFiveHour, showSevenDay,
         followActiveClaude, followActiveAntigravity, showAntigravity3P, iconHidden].filter { $0 }.count
    }

    private var aboutLine: String {
        let app = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        var parts = ["just swap \(app)"]
        if let v = model.coreVersion { parts.append(v) }
        if let c = model.coreCommit { parts.append("core \(c.prefix(10))") }
        return parts.joined(separator: " · ")
    }

    private func binding(_ key: String) -> Binding<Bool> {
        Binding(get: { expanded.contains(key) }, set: { if $0 { expanded.insert(key) } else { expanded.remove(key) } })
    }
}

struct SettingRow: View {
    @Bindable var model: AppModel
    let setting: ConfigSetting
    @State private var text = ""
    @FocusState private var focused: Bool
    /// The value last sent, so Return followed by focus loss writes once.
    @State private var committed: String?

    var body: some View {
        Card {
            HStack(alignment: .center, spacing: Theme.gap) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(setting.name).font(Theme.font(13, .medium))
                        if setting.isLocked { Image(systemName: "lock").font(Theme.font(10)).foregroundStyle(Theme.muted) }
                    }
                    if let help = setting.help, !help.isEmpty {
                        Text(Self.caption(help)).font(Theme.font(11)).foregroundStyle(Theme.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(caption).font(Theme.mono(10)).foregroundStyle(Theme.muted)
                }
                Spacer(minLength: 8)
                control
                if setting.isSet && !setting.isLocked {
                    Button {
                        Task { await model.unsetConfig(setting.key) }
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

    /// The core's one-sentence help reads as a caption: no trailing period.
    static func caption(_ help: String) -> String {
        let t = help.trimmingCharacters(in: .whitespaces)
        guard t.hasSuffix("."), !t.dropLast().contains(". ") else { return t }
        return String(t.dropLast())
    }

    private var caption: String {
        var parts = [setting.key]
        if let d = setting.default { parts.append("default \(d)") }
        if let lo = setting.min, let hi = setting.max {
            parts.append("\(JSONScalar.number(lo))–\(JSONScalar.number(hi))")
        }
        if setting.isLocked { parts.append("kept on: setup-token slots need it") }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var control: some View {
        switch setting.effectiveKind {
        case "bool":
            Toggle("", isOn: Binding(
                get: { setting.isLocked || setting.value.boolValue == true },
                set: { v in Task { await model.setConfig(setting.key, v ? "true" : "false") } }
            ))
            .systemSwitch()
            .disabled(setting.isLocked)
        case "choice":
            Picker("", selection: Binding(
                get: { setting.value.stringValue ?? "" },
                set: { v in Task { await model.setConfig(setting.key, v) } }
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
            if setting.isSet { Task { await model.unsetConfig(setting.key) } }
        } else if v != setting.value.cliValue {
            Task { await model.setConfig(setting.key, v) }
        }
    }
}
