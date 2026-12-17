import AppKit
import JustSwapCore
import SwiftUI
import UniformTypeIdentifiers

/// Antigravity accounts list: Gemini-first with both pools (Gemini + Claude & GPT 3P)
/// visible on every row, inline expansion for full gauges & actions, and drag-drop reorder.
struct AntigravityAccountsTab: View {
    @Bindable var model: AntigravityAppModel
    @State private var expanded: Set<String> = []
    @State private var dragSourceSlot: Int?
    @State private var dropTargetSlot: Int?
    @State private var addOpen = false

    var body: some View {
        let rows = model.accounts.sorted { $0.number < $1.number }
        VStack(alignment: .leading, spacing: Theme.gap) {
            HStack(spacing: Theme.gap) {
                Text("Accounts").font(Theme.font(13, .medium))
                if model.listBusy {
                    ProgressView().controlSize(.mini).scaleEffect(0.7).frame(width: 12, height: 12)
                }
                Spacer()
                AddAccountButton(open: $addOpen, disabled: model.listBusy)
                AntigravityListToolsMenu(model: model)
            }
            if addOpen { AntigravityAddAccountMenu(model: model, open: $addOpen) }
            if let err = model.pageError { ErrorBanner(text: err) }
            if let warn = model.liveProcessWarning { ErrorBanner(text: warn) }
            if model.coordinatorState.pendingSwitch != nil
                || model.coordinatorState.actionRequiredMessage != nil {
                AntigravitySessionsCard(model: model)
            }
            if let note = model.notice {
                Text(note).font(Theme.font(11)).foregroundStyle(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if rows.isEmpty {
                EmptyState(
                    icon: model.loadedAt == nil ? "hourglass" : "person.crop.circle.badge.plus",
                    text: model.loadedAt == nil ? "Loading Antigravity accounts…" : "No Antigravity accounts yet: use Add account"
                )
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { i, row in
                        let slot = row.number
                        let movesUp = (dragSourceSlot.flatMap { s in rows.firstIndex { $0.number == s } } ?? i) > i
                        if i > 0 { Rectangle().fill(Theme.hairline).frame(height: 1) }
                        AntigravityAccountRowView(
                            model: model,
                            row: row,
                            expanded: Binding(
                                get: { expanded.contains(row.id) },
                                set: { if $0 { expanded.insert(row.id) } else { expanded.remove(row.id) } }
                            ),
                            onDragStart: { dragSourceSlot = slot }
                        )
                        .overlay(alignment: movesUp ? .top : .bottom) {
                            if dropTargetSlot == slot, dragSourceSlot != slot, !model.listBusy {
                                Rectangle().fill(Theme.accent).frame(height: 2)
                            }
                        }
                        .onDrop(of: [.justSwapAccount], isTargeted: Binding(
                            get: { dropTargetSlot == slot },
                            set: { on in if on { dropTargetSlot = slot } else if dropTargetSlot == slot { dropTargetSlot = nil } }
                        )) { _ in
                            defer { dragSourceSlot = nil; dropTargetSlot = nil }
                            guard let source = dragSourceSlot, source != slot, !model.listBusy else { return false }
                            Task { await model.move(from: source, to: slot) }
                            return true
                        }
                    }
                }
                .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
                .clipShape(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).stroke(Theme.hairline, lineWidth: 1))
                Text("Drag a row onto another to move it there")
                    .font(Theme.font(10)).foregroundStyle(Theme.muted)
            }
        }
    }
}

struct AntigravityAddAccountMenu: View {
    @Bindable var model: AntigravityAppModel
    @Binding var open: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            MenuRow(
                icon: "person.crop.circle.badge.plus",
                title: "Add current Antigravity account",
                detail: "Capture the account agy is currently signed in to"
            ) {
                open = false
                Task { await model.addCurrent() }
            }
            MenuRow(
                icon: "globe",
                title: "Sign in new account…",
                detail: "Opens Google sign-in in your default browser (agy login)"
            ) {
                open = false
                Task { await model.signInInteractive() }
            }
            MenuRow(
                icon: "link",
                title: "Sign in via URL (choose browser profile)…",
                detail: "Copy the OAuth link and paste the code back (agy login --no-browser)"
            ) {
                open = false
                Task { await model.startSignInNoBrowser() }
            }
        }
        .padding(4)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).stroke(Theme.hairline, lineWidth: 1))
    }
}

struct AntigravityListToolsMenu: View {
    @Bindable var model: AntigravityAppModel

    var body: some View {
        Menu {
            Button("Priorities…") { model.open(.priorities) }
            Button("Unclaimed credentials…") { model.open(.unclaimed) }
            Divider()
            Button("Export accounts…") { exportAccounts() }
            Button("Import accounts…") { importAccounts() }
            Divider()
            Button("Purge all…", role: .destructive) { model.open(.purge) }
        } label: {
            Image(systemName: "ellipsis.circle").font(Theme.font(15)).foregroundStyle(Theme.secondary)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(model.listBusy)
        .help("Import, export and account tools")
        .accessibilityLabel("Account tools")
    }

    private func exportAccounts() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "antigravity-accounts.json"
        panel.allowedContentTypes = [.json]
        panel.message = "The file holds every Antigravity account's credentials in plain text. Keep it private."
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await model.exportJSON(to: url) }
    }

    private func importAccounts() {
        guard let url = Panels.openJSON(message: "Choose a file made by Export accounts. Existing accounts are kept as they are.") else { return }
        Task { await model.importJSON(from: url) }
    }
}

// MARK: - Running Sessions & Pending Switch Card

struct AntigravitySessionsCard: View {
    @Bindable var model: AntigravityAppModel

    var body: some View {
        let state = model.coordinatorState
        let actionMessage = state.actionRequiredMessage?.isEmpty == false ? state.actionRequiredMessage : nil
        if state.pendingSwitch != nil || actionMessage != nil {
            Card {
                if let pending = state.pendingSwitch {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: Theme.gap) {
                            Text("Switching to \(shortLabel(for: pending)) when ready")
                                .font(Theme.font(11, .medium))
                                .foregroundStyle(Theme.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 4)
                            ChipButton(title: "Cancel", icon: "xmark") {
                                Task { await model.cancelPendingSwitch() }
                            }
                            .fixedSize()
                        }
                        if let delay = state.delayReason, !delay.isEmpty {
                            Text(delay)
                                .font(Theme.font(10))
                                .foregroundStyle(Theme.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }

                if let action = actionMessage {
                    let resumable = state.sessions.filter { $0.state == .actionRequired && $0.canResume }
                    if resumable.count == 1, let session = resumable.first {
                        HStack(alignment: .center, spacing: Theme.gap) {
                            Text(action)
                                .font(Theme.font(11))
                                .foregroundStyle(Theme.bad)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 4)
                            ChipButton(title: "Resume", icon: "play.fill", tone: Theme.accentInk) {
                                Task { await model.resumeSession(id: session.id) }
                            }
                            .fixedSize()
                        }
                    } else {
                        Text(action)
                            .font(Theme.font(11))
                            .foregroundStyle(Theme.bad)
                            .fixedSize(horizontal: false, vertical: true)
                        if !resumable.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(resumable) { session in
                                    ChipButton(title: "Resume \(session.label)", icon: "play.fill", tone: Theme.accentInk) {
                                        Task { await model.resumeSession(id: session.id) }
                                    }
                                    .fixedSize()
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func shortLabel(for pending: AntigravityPendingSwitch) -> String {
        if let acct = model.accounts.first(where: { $0.number == pending.targetSlot }) {
            return "#\(pending.targetSlot) · \(acct.shortName)"
        }
        let prefix = pending.targetEmail.split(separator: "@").first.map(String.init) ?? pending.targetEmail
        return prefix.isEmpty ? "#\(pending.targetSlot)" : "#\(pending.targetSlot) · \(prefix)"
    }
}

// MARK: - Account Row (Gemini-first + 3P visible)

struct AntigravityAccountRowView: View {
    @Bindable var model: AntigravityAppModel
    let row: AntigravityAccount
    @Binding var expanded: Bool
    var onDragStart: () -> Void = {}
    @State private var hover = false

    var body: some View {
        let health = row.health(for: model.antigravitySettings.pool)
        let status = health.label { Format.clock($0) }
        let active = model.isActive(row)
        let inHerdr = active && !model.herdrSessions.isEmpty
        let role = [row.active ? "Launch default" : nil, inHerdr ? "Active in Herdr" : nil]
            .compactMap { $0 }.joined(separator: ", ")
        let usage = row.displayUsage
        let gFiveCell = usage?.gemini.fiveHour?.asWindowCell ?? SlotSummary.WindowCell(nil, pct: nil)
        let gSevenCell = usage?.gemini.weekly?.asWindowCell ?? SlotSummary.WindowCell(nil, pct: nil)
        let fiveLine = model.fiveHourLine(row)
        let sevenLine = model.sevenDayLine(row)
        let isProbing = model.probingSlots.contains(row.number) || row.usageFetchInFlight
        let isVerifying = model.verifyingAccounts.contains(row.id)

        VStack(alignment: .leading, spacing: Theme.gap) {
            HStack(spacing: 6) {
                HStack(spacing: 6) {
                    SlotTile(number: row.number, active: active, size: 20, surface: rowSurface)
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(row.shortName)
                                .font(Theme.font(13, .medium))
                                .lineLimit(1)
                                .truncationMode(.tail)
                            if let verifyURL = health.verificationURL, isVerifying {
                                VerifyInlineButton(accountName: row.shortName, isVerifying: true) {
                                    model.openVerification(accountID: row.id, url: verifyURL)
                                }
                            } else if let verifyURL = health.verificationURL, !isProbing {
                                VerifyInlineButton(accountName: row.shortName, isVerifying: false) {
                                    model.openVerification(accountID: row.id, url: verifyURL)
                                }
                            } else if let glyph = health.glyph, !isProbing {
                                Image(systemName: glyph)
                                    .font(Theme.font(11, .medium))
                                    .foregroundStyle(Theme.tone(health.tone))
                                    .help(status)
                            }
                            if !isVerifying {
                                freshness(isProbing: isProbing).fixedSize()
                            }
                        }
                        if active != row.active {
                            Text(role).font(Theme.font(10)).foregroundStyle(Theme.secondary)
                        }
                        thirdPartyCompactReadout(usage: usage, fiveLine: fiveLine, sevenLine: sevenLine)
                    }
                    Spacer(minLength: 0)
                    VStack(alignment: .leading, spacing: 0) {
                        WindowCellView(label: "5h", cell: gFiveCell, line: fiveLine, dimmed: row.isStale)
                        WindowCellView(label: "7d", cell: gSevenCell, line: sevenLine, dimmed: row.isStale)
                    }
                    .layoutPriority(1)
                }
                .opacity(row.isEnabled ? 1 : 0.5)
                .contentShape(Rectangle())
                .onTapGesture { withAnimation(.easeOut(duration: 0.2)) { expanded.toggle() } }
                .onDrag {
                    onDragStart()
                    let provider = NSItemProvider()
                    provider.registerDataRepresentation(forTypeIdentifier: UTType.justSwapAccount.identifier,
                                                        visibility: .ownProcess) { done in
                        done(Data(), nil)
                        return nil
                    }
                    return provider
                } preview: {
                    Text(row.shortName).font(Theme.font(13, .medium)).padding(6)
                        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.controlRadius))
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(row.shortName), \(role.isEmpty ? "" : role + ", ")\(status)")
                .accessibilityAddTraits(.isButton)
                .accessibilityHint(expanded ? "Hides the details" : "Shows the details and actions")
                .accessibilityAction { expanded.toggle() }
                .accessibilityActions {
                    if let verifyURL = health.verificationURL {
                        Button("Verify in Browser") {
                            model.openVerification(accountID: row.id, url: verifyURL)
                        }
                    }
                }

                Toggle("", isOn: Binding(
                    get: { row.isEnabled },
                    set: { enabled in Task { await model.setDisabled(slot: row.number, disabled: !enabled) } }
                ))
                .systemSwitch()
                .disabled(model.busySlots.contains(row.number) || model.listBusy)
                .help(row.isEnabled ? "In auto-rotation" : "Held out of auto-rotation")
                .accessibilityLabel("\(row.shortName) in rotation")
            }
            .frame(minHeight: 34)

            if let err = model.rowErrors[row.number] { ErrorBanner(text: err) }
            if expanded { AntigravityAccountDetails(model: model, row: row) }
        }
        .padding(.horizontal, Theme.gap)
        .padding(.vertical, 3)
        .background(rowSurface)
        .onHover { hover = $0 }
        .animation(Theme.quick, value: hover)
    }

    private var rowSurface: Color { hover || expanded ? Theme.background : Theme.card }

    @ViewBuilder
    private func freshness(isProbing: Bool) -> some View {
        if isProbing {
            let lift = Theme.pointSize(11) * 0.36
            ProgressView().controlSize(.mini).scaleEffect(0.6).frame(width: 10, height: 11)
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + lift }
                .accessibilityLabel("Checking")
        } else if let f = SlotSummary.freshness(row.lastAttemptAt) {
            Text(f)
                .font(Theme.mono(11))
                .foregroundStyle(row.isStale ? Theme.warn : Theme.muted)
                .help(row.isStale
                      ? "Last good reading; the current one is unavailable"
                      : row.lastAttemptAt.map { "Checked \(Format.clock($0, seconds: true))" } ?? "")
        }
    }

    private func thirdPartyCompactReadout(usage: AntigravityUsage?, fiveLine: Double, sevenLine: Double) -> some View {
        let p5 = usage?.thirdParty.fiveHour?.usedPct
        let p7 = usage?.thirdParty.weekly?.usedPct
        let s5 = p5.map(Format.percent) ?? "–"
        let s7 = p7.map(Format.percent) ?? "–"
        let tint = thirdPartyTint(p5: p5, p7: p7, fiveLine: fiveLine, sevenLine: sevenLine)
        return Text("3P \(s5) · \(s7)")
            .font(Theme.mono(10))
            .foregroundStyle(tint.opacity(row.isStale ? 0.6 : 1))
            .lineLimit(1)
            .help("Claude & GPT (3P): 5h \(s5), 7d \(s7)")
    }

    private func thirdPartyTint(p5: Double?, p7: Double?, fiveLine: Double, sevenLine: Double) -> Color {
        if (p5 ?? 0) >= 100 || (p7 ?? 0) >= 100 { return Theme.bad }
        if (p5 ?? -1) >= fiveLine - 10 || (p7 ?? -1) >= sevenLine - 10 { return Theme.warn }
        return Theme.muted
    }
}

// MARK: - Inline Verification Pill

private struct VerifyInlineButton: View {
    let accountName: String
    let isVerifying: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        let pillFont = Font.system(size: min(Theme.pointSize(10), 11), weight: .semibold)
        Button(action: action) {
            HStack(spacing: isVerifying ? 3 : 2) {
                if isVerifying {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.65)
                        .frame(width: 10, height: 10)
                    Text("Checking…")
                        .font(pillFont)
                } else {
                    Text("Verify")
                        .font(pillFont)
                    Image(systemName: "arrow.up.right")
                        .font(pillFont)
                }
            }
            .foregroundStyle(Theme.warn)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(
                Theme.warn.opacity(hover ? 0.24 : 0.14),
                in: RoundedRectangle(cornerRadius: 4, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { hover = $0 }
        .animation(Theme.quick, value: hover)
        .help(isVerifying
              ? "Waiting for Google verification to take effect — click to re-open link"
              : "Google requires account verification — click to open in browser")
        .accessibilityLabel(isVerifying
                            ? "Waiting for verification of \(accountName) — click to re-open link"
                            : "Verify \(accountName) in browser")
    }
}

// MARK: - Expanded Details

struct AntigravityAccountDetails: View {
    @Bindable var model: AntigravityAppModel
    let row: AntigravityAccount

    @AppStorage(MenuBarPrefs.followActiveAntigravity) private var followActive = true
    @AppStorage(MenuBarPrefs.pinnedAccounts) private var pinnedJSON = "[]"
    @AppStorage(MenuBarPrefs.hiddenAccounts) private var hiddenJSON = "[]"

    var body: some View {
        let usage = row.displayUsage
        let health = row.health(for: model.antigravitySettings.pool)
        let fiveLine = model.fiveHourLine(row)
        let sevenLine = model.sevenDayLine(row)
        let isProbing = model.probingSlots.contains(row.number) || row.usageFetchInFlight
        let isVerifying = model.verifyingAccounts.contains(row.id)

        VStack(alignment: .leading, spacing: Theme.gap) {
            HStack(spacing: 6) {
                Text(row.email)
                    .font(Theme.font(11))
                    .foregroundStyle(Theme.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let tier = row.tier, !tier.isEmpty {
                    Text(tier)
                        .font(Theme.font(10, .medium))
                        .foregroundStyle(Theme.accentInk)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Theme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
            }

            if let verifyURL = health.verificationURL, isVerifying {
                StatusTag(text: "Waiting for verification…", tone: .warn)
                Text("Checking Google automatically every few seconds…")
                    .font(Theme.font(11))
                    .foregroundStyle(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ChipButton(title: "Re-open Link", icon: "safari", tone: Theme.warn) {
                    model.openVerification(accountID: row.id, url: verifyURL)
                }
                .help("Re-open Google's account verification page in your browser")
            } else if health != .healthy && !isProbing {
                StatusTag(text: health.label { Format.clock($0) }, tone: health.tone)
                if let detail = health.detail {
                    Text(detail).font(Theme.font(11)).foregroundStyle(Theme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let verifyURL = health.verificationURL {
                    ChipButton(title: "Verify in Browser", icon: "safari", tone: Theme.warn) {
                        model.openVerification(accountID: row.id, url: verifyURL)
                    }
                    .help("Open Google's account verification page in your browser")
                }
            }

            if let usage, usage.hasAnyReading {
                // Primary pool: Gemini Models
                VStack(alignment: .leading, spacing: 4) {
                    Text("Gemini Models")
                        .font(Theme.font(11, .semibold))
                        .foregroundStyle(Theme.primary)
                    WindowRow(
                        label: "5h",
                        window: usage.gemini.fiveHour?.asUsageWindow,
                        line: fiveLine,
                        spent: usage.gemini.fiveHour?.isSpent == true,
                        dimmed: row.isStale
                    )
                    if row.active {
                        let spark = model.sparkline(for: row)
                        if spark.count > 1 {
                            Sparkline(values: spark)
                                .padding(.leading, Theme.windowLabel + Theme.gap)
                                .padding(.trailing, Theme.windowValue + Theme.gap)
                                .help("Gemini 5h usage over the last 24 hours")
                        }
                    }
                    WindowRow(
                        label: "7d",
                        window: usage.gemini.weekly?.asUsageWindow,
                        line: sevenLine,
                        spent: usage.gemini.weekly?.isSpent == true,
                        dimmed: row.isStale,
                        pace: usage.gemini.weekly?.expectedPct
                    )
                    if let gw = usage.gemini.weekly?.asUsageWindow,
                       let pace = SlotSummary.paceLine(gw, clock: { Format.clock($0) }) {
                        Text(pace)
                            .font(Theme.font(10))
                            .foregroundStyle(usage.gemini.weekly?.aheadOfPace == true ? Theme.warn : Theme.muted)
                            .padding(.leading, Theme.windowLabel + Theme.gap)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                // Secondary pool: Claude & GPT Models
                VStack(alignment: .leading, spacing: 4) {
                    Text("Claude & GPT Models")
                        .font(Theme.font(11, .medium))
                        .foregroundStyle(Theme.secondary)
                    WindowRow(
                        label: "5h",
                        window: usage.thirdParty.fiveHour?.asUsageWindow,
                        line: fiveLine,
                        spent: usage.thirdParty.fiveHour?.isSpent == true,
                        dimmed: row.isStale
                    )
                    WindowRow(
                        label: "7d",
                        window: usage.thirdParty.weekly?.asUsageWindow,
                        line: sevenLine,
                        spent: usage.thirdParty.weekly?.isSpent == true,
                        dimmed: row.isStale,
                        pace: usage.thirdParty.weekly?.expectedPct
                    )
                    if let tw = usage.thirdParty.weekly?.asUsageWindow,
                       let pace = SlotSummary.paceLine(tw, clock: { Format.clock($0) }) {
                        Text(pace)
                            .font(Theme.font(10))
                            .foregroundStyle(usage.thirdParty.weekly?.aheadOfPace == true ? Theme.warn : Theme.muted)
                            .padding(.leading, Theme.windowLabel + Theme.gap)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else {
                Text("No usage reading yet").font(Theme.font(11)).foregroundStyle(Theme.secondary)
            }

            HStack(alignment: .top, spacing: Theme.pad + 4) {
                Stat(
                    title: "Last check",
                    value: row.lastAttemptAt.map { Format.clock($0, seconds: true) } ?? "—",
                    sub: row.lastAttemptAt.map { Format.ago($0) }
                )
                if row.isEnabled {
                    Stat(
                        title: "Next",
                        value: row.nextAttemptAt.map { Format.clock($0) } ?? "on poll",
                        sub: row.nextAttemptAt.map { $0 > Date() ? "in \(Format.countdown(to: $0))" : "due" }
                    )
                }
                if let exp = row.loginExpiresAt {
                    Stat(
                        title: "Auth expires",
                        value: Format.clock(exp),
                        sub: exp > Date() ? "in \(Format.countdown(to: exp))" : "expired"
                    )
                }
            }

            // Inline menu bar visibility toggle
            HStack(spacing: Theme.gap) {
                Text("Show in menu bar")
                    .font(Theme.font(11, .medium))
                    .foregroundStyle(Theme.secondary)
                Spacer()
                Toggle("", isOn: menuBarBinding).systemSwitch()
                    .accessibilityLabel("Show \(row.shortName) in menu bar")
            }

            Rectangle().fill(Theme.hairline).frame(height: 1)
            AntigravityAccountActions(model: model, row: row)
        }
        .padding(.leading, 26)
        .padding(.bottom, Theme.gap)
    }

    private var menuBarBinding: Binding<Bool> {
        let key = MenuBarAccountVisibility.key(provider: .antigravity, email: row.email)
        return Binding(
            get: {
                let vis = MenuBarAccountVisibility(pinnedJSON: pinnedJSON, hiddenJSON: hiddenJSON)
                return vis.isVisible(key: key, isActive: row.active, followActive: followActive)
            },
            set: { visible in
                var vis = MenuBarAccountVisibility(pinnedJSON: pinnedJSON, hiddenJSON: hiddenJSON)
                vis.setVisible(key: key, visible: visible, isActive: row.active, followActive: followActive)
                pinnedJSON = vis.pinnedJSON
                hiddenJSON = vis.hiddenJSON
            }
        )
    }
}

// MARK: - Inline Actions

struct AntigravityAccountActions: View {
    @Bindable var model: AntigravityAppModel
    let row: AntigravityAccount
    @State private var alias = ""
    @State private var threshold = ""
    @State private var confirmRemove = false
    @FocusState private var focus: Field?

    enum Field { case alias, threshold }

    var body: some View {
        let busy = model.busySlots.contains(row.number) || model.listBusy
        let isProbing = model.probingSlots.contains(row.number)

        VStack(alignment: .leading, spacing: 6) {
            FieldLine(label: "Alias") {
                TextField(row.email.split(separator: "@").first.map(String.init) ?? "Alias", text: $alias)
                    .textFieldStyle(.roundedBorder).font(Theme.font(12)).frame(width: 120)
                    .focused($focus, equals: .alias)
                    .onSubmit(commitAlias)
                    .accessibilityLabel("Alias")
                Text("letters, digits, . - _").font(Theme.font(10)).foregroundStyle(Theme.muted)
            }
            FieldLine(label: "Switch at") {
                TextField(JSONScalar.number(model.antigravitySettings.threshold).description, text: $threshold)
                    .textFieldStyle(.roundedBorder).font(Theme.font(12).monospacedDigit()).frame(width: 52)
                    .multilineTextAlignment(.trailing)
                    .focused($focus, equals: .threshold)
                    .onSubmit(commitThreshold)
                    .accessibilityLabel("Switch-away threshold for this account")
                Text(row.threshold == nil ? "% · global default" : "% · own line, 50–99.9")
                    .font(Theme.font(10)).foregroundStyle(Theme.muted)
            }
            FieldLine(label: "Priority") {
                TierStepper(tier: row.priority ?? 0) { t in
                    Task { await model.setPriority(slot: row.number, tier: t == 0 ? nil : t) }
                }
                Text("higher first · priority strategy only").font(Theme.font(10)).foregroundStyle(Theme.muted)
            }
            HStack(spacing: 6) {
                if !row.active {
                    ChipButton(title: "Switch to", icon: "arrow.left.arrow.right") {
                        Task { await model.switchTo(slot: row.number) }
                    }
                } else if model.needsAgySync(row) {
                    ChipButton(title: "Sync to agy", icon: "arrow.triangle.2.circlepath") {
                        Task { await model.switchTo(slot: row.number) }
                    }
                }
                ChipButton(title: "Refresh", icon: "arrow.clockwise") {
                    Task { await model.refreshSlot(row.number) }
                }
                .disabled(isProbing)
                Menu {
                    ForEach(model.accounts.filter { $0.number != row.number }.sorted { $0.number < $1.number }) { other in
                        Button(model.label(forSlot: other.number)) {
                            Task { await model.swap(a: row.number, b: other.number) }
                        }
                    }
                } label: {
                    ChipLabel(title: "Swap with…", icon: "arrow.up.arrow.down")
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .disabled(model.accounts.count < 2)
                Spacer(minLength: 0)
                if busy { ProgressView().controlSize(.mini).scaleEffect(0.7).frame(width: 12, height: 12) }
            }
            HStack(spacing: 6) {
                ChipButton(title: "Re-auth", icon: "person.badge.key") {
                    Task { await model.reauthenticate(slot: row.number) }
                }
                ChipButton(title: "Remove", icon: "trash", tone: Theme.bad) {
                    confirmRemove.toggle()
                }
            }
            if confirmRemove {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Remove slot \(row.number) (\(row.email))? Its stored Keychain backup is deleted\(row.active ? "; agy stays signed in to it" : "").")
                        .font(Theme.font(11)).foregroundStyle(Theme.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 6) {
                        ChipButton(title: "Remove \(row.shortName)", icon: "trash", tone: Theme.bad) {
                            confirmRemove = false
                            Task { await model.remove(slot: row.number) }
                        }
                        ChipButton(title: "Cancel", icon: nil) { confirmRemove = false }
                    }
                }
                .padding(Theme.gap)
                .background(Theme.bad.opacity(0.06), in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
            }
        }
        .disabled(busy)
        .onAppear(perform: syncFields)
        .onChange(of: row) { _, _ in syncFields() }
        .onChange(of: focus) { old, _ in
            if old == .alias { commitAlias() }
            if old == .threshold { commitThreshold() }
        }
    }

    private func syncFields() {
        alias = row.alias ?? ""
        threshold = row.threshold.map { JSONScalar.number($0).description } ?? ""
    }

    private func commitAlias() {
        let v = alias.trimmingCharacters(in: .whitespaces)
        guard v != (row.alias ?? "") else { return }
        Task { await model.setAlias(slot: row.number, alias: v.isEmpty ? nil : v) }
    }

    private func commitThreshold() {
        let v = threshold.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "%", with: "")
        let current = row.threshold.map { JSONScalar.number($0).description } ?? ""
        guard v != current else { return }
        if v.isEmpty {
            Task { await model.setThreshold(slot: row.number, pct: nil) }
        } else if let pct = Double(v) {
            Task { await model.setThreshold(slot: row.number, pct: pct) }
        } else {
            model.rowErrors[row.number] = "Switch at takes a number from 50 to 99.9"
        }
    }
}

// MARK: - Quota Bucket Bridge to Shared Gauge Components

private extension AntigravityQuotaBucket {
    var asUsageWindow: UsageWindow {
        var w = UsageWindow(
            pct: usedPct,
            resetsAt: resetAt.map(AntigravityISO8601.format)
        )
        w.expectedPct = expectedPct
        w.aheadOfPace = aheadOfPace
        w.projectedExhaustionAt = projectedExhaustionAt.map(AntigravityISO8601.format)
        w.willLastToReset = willLastToReset
        w.name = name
        return w
    }

    var asWindowCell: SlotSummary.WindowCell {
        SlotSummary.WindowCell(asUsageWindow, pct: isSpent ? 100 : usedPct)
    }
}
