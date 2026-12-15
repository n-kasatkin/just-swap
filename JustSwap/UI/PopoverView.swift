import AppKit
import JustSwapCore
import SwiftUI

/// The whole app: header, tabs and the tab content, or an inner page
/// (settings, account tools) with a back control in place of the tabs.
struct PopoverView: View {
    @Bindable var model: AppModel
    @Bindable var antigravity: AntigravityAppModel
    @AppStorage(AppPrefs.selectedProvider) private var providerRaw = ActiveProvider.claude.rawValue
    @AppStorage(AppPrefs.ignoreDisabled) private var ignoreDisabled = false
    @AppStorage(AppPrefs.showLogTab) private var showLogTab = false
    @State private var refreshHover = false

    private var provider: ActiveProvider {
        ActiveProvider(rawValue: providerRaw) ?? .claude
    }

    private var isSettingsOpen: Bool {
        (provider == .claude && model.page == .settings)
            || (provider == .antigravity && antigravity.page == .settings)
    }

    private var hasInnerPage: Bool {
        provider == .claude ? model.page != nil : antigravity.page != nil
    }

    private var currentLoadedAt: Date? {
        provider == .claude ? model.loadedAt : antigravity.loadedAt
    }

    private var currentRefreshing: Bool {
        provider == .claude ? model.refreshing : antigravity.refreshing
    }

    private var currentTab: PopoverTab {
        provider == .claude ? model.tab : antigravity.tab
    }

    private var claudeStatusTone: SlotHealth.Tone {
        guard let active = model.activeAccount else { return .neutral }
        return SlotHealth(row: active).tone
    }

    var body: some View {
        VStack(spacing: Theme.pad) {
            header
            if !hasInnerPage {
                providerBar
            }
            if provider == .claude, let page = model.page {
                PageBar(title: page.title) { model.open(nil) }
            } else if provider == .antigravity, let page = antigravity.page {
                PageBar(title: page.title) { antigravity.open(nil) }
            } else {
                tabBar
            }
            // As tall as the content up to 520 pt, then it scrolls. Sized from
            // the content's ideal height, never from a measured state, so the
            // window's size passes cannot feed back into it.
            ScrollView {
                content.frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.never)
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 520)
            .fixedSize(horizontal: false, vertical: true)
            footer
        }
        .padding(.horizontal, Theme.pad)
        .padding(.top, Theme.gap)
        .padding(.bottom, Theme.pad)
        .frame(width: Theme.popoverWidth)
        .background(Theme.background)
        .foregroundStyle(Theme.primary)
        .preferredColorScheme(Theme.scheme)
        .tint(Theme.accent)
        .onChange(of: showLogTab) { _, on in
            if !on && model.tab == .log { model.tab = .accounts }
            if !on && antigravity.tab == .log { antigravity.tab = .accounts }
        }
    }

    // MARK: header

    private var header: some View {
        ZStack {
            LogoMark(size: 28)
            HStack(spacing: 4) {
                VStack(alignment: .leading, spacing: -2) {
                    Text("Updated")
                        .font(Theme.font(11))
                        .foregroundStyle(Theme.muted)
                    Text(currentLoadedAt.map { Format.clock($0, seconds: true) } ?? "—")
                        .font(Theme.figures(11))
                        .foregroundStyle(Theme.secondary)
                }
                Spacer()
                refreshButton
                HeaderIconButton(icon: "gearshape", help: isSettingsOpen ? "Close settings" : "Settings",
                                 selected: isSettingsOpen) {
                    if provider == .claude {
                        model.open(model.page == .settings ? nil : .settings)
                    } else {
                        antigravity.open(antigravity.page == .settings ? nil : .settings)
                    }
                }
            }
        }
        .frame(height: 32)
    }

    private var providerBar: some View {
        HStack(spacing: 4) {
            ForEach(ActiveProvider.allCases) { p in
                let selected = provider == p
                let tone = p == .claude ? claudeStatusTone : antigravity.statusTone
                Button {
                    providerRaw = p.rawValue
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(Theme.tone(tone))
                            .frame(width: 6, height: 6)
                        Text(p.title)
                            .font(.system(size: min(Theme.pointSize(12), 14), weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(selected ? Theme.accentInk : Theme.muted)
                    .frame(maxWidth: .infinity)
                    .frame(height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(selected ? Theme.raised : .clear)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .stroke(selected ? Theme.hairline : .clear, lineWidth: 1)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(p.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.radius - 2, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius - 2, style: .continuous).stroke(Theme.hairline, lineWidth: 1))
        .animation(Theme.quick, value: providerRaw)
    }

    /// Probes every slot, or with "Ignore disabled" only the enabled ones
    /// and the active one. A bare glyph that spins while the probe runs.
    private var refreshButton: some View {
        Button {
            if provider == .claude {
                Task { await model.refresh() }
            } else {
                Task { await antigravity.refresh() }
            }
        } label: {
            TimelineView(.animation(paused: !currentRefreshing)) { tl in
                Image(systemName: "arrow.clockwise")
                    .font(Theme.font(16, .medium))
                    .foregroundStyle(refreshHover || currentRefreshing ? Theme.primary : Theme.secondary)
                    .rotationEffect(.degrees(currentRefreshing ? spinAngle(tl.date) : 0))
            }
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { refreshHover = $0 }
        .animation(Theme.quick, value: refreshHover)
        .help("Refresh \(provider.title)")
        .accessibilityLabel("Refresh")
        .accessibilityHint(ignoreDisabled ? "Probes every enabled slot and the active one" : "Probes every slot, disabled ones included")
        .disabled(currentRefreshing)
    }

    /// One turn per second.
    private func spinAngle(_ date: Date) -> Double {
        date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1) * 360
    }

    // MARK: tabs

    private var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(PopoverTab.visible(showLog: showLogTab)) { t in
                let selected = currentTab == t
                Button {
                    if provider == .claude {
                        model.tab = t
                    } else {
                        antigravity.tab = t
                    }
                } label: {
                    HStack(spacing: 4) {
                        // The tab is a fixed 24 pt tall and ~82 pt wide with four tabs: the type stops
                        // growing at 14 pt and the icons give way to the titles.
                        if !showLogTab { Image(systemName: t.icon).font(.system(size: min(Theme.pointSize(13), 14))) }
                        Text(t.title).font(.system(size: min(Theme.pointSize(12), 14), weight: .medium))
                            .lineLimit(1).minimumScaleFactor(0.7)
                    }
                    .foregroundStyle(selected ? Theme.accentInk : Theme.muted)
                    .frame(maxWidth: .infinity)
                    .frame(height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(selected ? Theme.raised : .clear)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(selected ? Theme.hairline : .clear, lineWidth: 1)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(t.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(4)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).stroke(Theme.hairline, lineWidth: 1))
        .animation(Theme.quick, value: currentTab)
    }

    @ViewBuilder private var content: some View {
        VStack(alignment: .leading, spacing: Theme.pad) {
            if provider == .claude {
                if model.page == nil, let err = model.refreshError ?? model.actionError {
                    ErrorBanner(text: err)
                }
                switch model.page {
                case .settings: SettingsPage(model: model, antigravity: antigravity)
                case .unclaimed: UnclaimedPage(model: model)
                case .mappings: MappingsPage(model: model)
                case .priorities: PrioritiesPage(model: model)
                case .addToken: AddTokenPage(model: model)
                case .purge: PurgePage(model: model)
                case nil:
                    switch model.tab {
                    case .accounts: AccountsTab(model: model)
                    case .autoswitch: AutoswitchTab(model: model)
                    case .history: HistoryTab(model: model)
                    case .log: LogTab(model: model)
                    }
                }
            } else {
                if antigravity.page == nil, let err = antigravity.refreshError ?? antigravity.actionError {
                    ErrorBanner(text: err)
                }
                switch antigravity.page {
                case .settings: SettingsPage(model: model, antigravity: antigravity)
                case .priorities: AntigravityPrioritiesPage(model: antigravity)
                case .unclaimed: AntigravityUnclaimedPage(model: antigravity)
                case .purge: AntigravityPurgePage(model: antigravity)
                case .loginURL: AntigravityLoginURLPage(model: antigravity)
                case nil:
                    switch antigravity.tab {
                    case .accounts: AntigravityAccountsTab(model: antigravity)
                    case .autoswitch: AntigravityAutoswitchTab(model: antigravity)
                    case .history: AntigravityHistoryTab(model: antigravity)
                    case .log: AntigravityLogTab(model: antigravity)
                    }
                }
            }
        }
    }

    // MARK: footer

    private var footer: some View {
        FooterButton(title: "Quit just swap", icon: "power") { NSApp.terminate(nil) }
    }
}

/// An icon-only header button: refresh's sibling.
struct HeaderIconButton: View {
    var icon: String
    var help: String
    var selected = false
    var action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(Theme.font(16, .medium))
                .foregroundStyle(selected ? Theme.accentInk : hover ? Theme.primary : Theme.secondary)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(Theme.quick, value: hover)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// Stands in for the tab bar on an inner page: back control and the page title.
struct PageBar: View {
    var title: String
    var back: () -> Void

    var body: some View {
        HStack(spacing: Theme.gap) {
            Button(action: back) {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left").font(Theme.font(12, .semibold))
                    Text("Back").font(Theme.font(12, .medium))
                }
                .foregroundStyle(Theme.accentInk)
                .padding(.horizontal, Theme.gap)
                .frame(height: 24)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("Back")
            Text(title).font(Theme.font(13, .medium)).lineLimit(1)
            Spacer()
        }
        .padding(4)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).stroke(Theme.hairline, lineWidth: 1))
    }
}

struct ErrorBanner: View {
    var text: String

    var body: some View {
        HStack(alignment: .top, spacing: Theme.gap) {
            Image(systemName: "exclamationmark.triangle").font(Theme.font(12)).foregroundStyle(Theme.warn)
                .frame(width: 16)
            Text(text).font(Theme.font(11)).foregroundStyle(Theme.primary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .padding(Theme.pad)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.warn.opacity(0.10), in: RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).stroke(Theme.warn.opacity(0.20), lineWidth: 1))
    }
}
