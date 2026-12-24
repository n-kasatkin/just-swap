import AppKit
import JustSwapCore
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor let model = AppModel()
    @MainActor let antigravity = AntigravityAppModel()
    private var previewWindow: NSWindow?
    private var reopenWindow: NSWindow?
    private var signalSources: [DispatchSourceSignal] = []

    @MainActor func applicationDidFinishLaunching(_ notification: Notification) {
        applyProviderLaunchArgument()
        installTerminationSignals()
        model.start()
        antigravity.showWindow = { [weak self] in self?.showReopenWindow() }
        antigravity.start()
        if model.options.previewWindow {
            showPreviewWindow()
        } else if !UserDefaults.standard.bool(forKey: "loginItemDefaultApplied") {
            // Launch at login is on by default; applied once so turning it off sticks.
            model.launchAtLogin = true
            UserDefaults.standard.set(true, forKey: "loginItemDefaultApplied")
        }
    }

    @MainActor private func applyProviderLaunchArgument() {
        let args = ProcessInfo.processInfo.arguments
        if let idx = args.firstIndex(of: "--provider"), idx + 1 < args.count,
           let provider = ActiveProvider(rawValue: args[idx + 1].lowercased()) {
            UserDefaults.standard.set(provider.rawValue, forKey: AppPrefs.selectedProvider)
        }
    }

    /// Development: the popover content in an ordinary, capturable window;
    /// prints its window number for `screencapture -l`.
    @MainActor private func showPreviewWindow() {
        let w = Self.popoverWindow(model: model, antigravity: antigravity)
        w.title = "just swap"
        w.styleMask = [.titled, .closable, .fullSizeContentView]
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        [.closeButton, .miniaturizeButton, .zoomButton].forEach { w.standardWindowButton($0)?.isHidden = true }
        w.isMovableByWindowBackground = true
        w.isReleasedWhenClosed = false
        w.center()
        w.makeKeyAndOrderFront(nil)
        NSApp.activate()
        // Once the first core reads have landed.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { Self.fit(w) }
        previewWindow = w
        print("PREVIEW_WINDOW_ID=\(w.windowNumber)")
        fflush(stdout)
    }

    /// `kill`, logout and Ctrl-C quit through `terminate`, so the auto loop
    /// is stopped as on a normal quit. A no-op handler rather than SIG_IGN:
    /// an ignored disposition would be inherited by the spawned core.
    @MainActor private func installTerminationSignals() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig) { _ in }
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            signalSources.append(source)
        }
    }

    /// With the status item hidden, reopening the app (Applications, Spotlight,
    /// `open`) shows the popover content in a small window: with no status
    /// item there is nothing else to click.
    @MainActor func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if UserDefaults.standard.bool(forKey: MenuBarPrefs.hidden) { showReopenWindow() }
        return true
    }

    @MainActor private func showReopenWindow() {
        if reopenWindow == nil {
            let w = Self.popoverWindow(model: model, antigravity: antigravity)
            w.title = "just swap"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.center()
            reopenWindow = w
        }
        NSApp.activate()
        reopenWindow?.makeKeyAndOrderFront(nil)
        if let w = reopenWindow { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { Self.fit(w) } }
    }

    /// A window holding the popover content. The hosting view sits inside a
    /// plain container, so SwiftUI never sizes the window itself (its min-size
    /// pass looped with the popover's layout); the window takes the content's
    /// height on every `fit` call and whenever that height changes (a row
    /// opens, a page swaps). The content is sized from its ideal height
    /// (`PopoverView`), so the resize cannot change it again.
    @MainActor private static func popoverWindow(model: AppModel, antigravity: AntigravityAppModel) -> NSWindow {
        let measured = MeasuredHeight()
        // The height goes to a plain object: reading it never invalidates the view.
        let host = NSHostingView(rootView: AnyView(PopoverView(model: model, antigravity: antigravity)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measured.height = $0 }
            .frame(maxHeight: .infinity, alignment: .top)
            .background(Theme.background)))
        host.sizingOptions = []
        host.safeAreaRegions = []
        let size = NSSize(width: Theme.popoverWidth, height: 560)
        let container = NSView(frame: NSRect(origin: .zero, size: size))
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable],
                         backing: .buffered, defer: false)
        w.contentView = container
        measuredHeights[ObjectIdentifier(w)] = measured
        measured.onChange = { [weak w] in
            // After the layout pass that reported it, never inside it.
            DispatchQueue.main.async { if let w { fit(w) } }
        }
        return w
    }

    @MainActor private static var measuredHeights: [ObjectIdentifier: MeasuredHeight] = [:]

    /// Resizes a popover window to its content's height, keeping the top edge.
    @MainActor private static func fit(_ w: NSWindow) {
        guard let h = measuredHeights[ObjectIdentifier(w)]?.height, h > 0 else { return }
        // A full-size content view runs under the transparent title bar.
        let height = w.styleMask.contains(.fullSizeContentView)
            ? h : w.frameRect(forContentRect: NSRect(x: 0, y: 0, width: Theme.popoverWidth, height: h)).height
        guard abs(w.frame.height - height) > 0.5 else { return }
        w.setFrame(NSRect(x: w.frame.minX, y: w.frame.maxY - height, width: w.frame.width, height: height), display: true)
    }

    @MainActor func applicationWillTerminate(_ notification: Notification) {
        model.shutdown()
        antigravity.shutdown()
    }
}

/// The popover content's last laid-out height, for sizing its window.
@MainActor
final class MeasuredHeight {
    var height: CGFloat = 0 {
        didSet { if abs(height - oldValue) > 0.5 { onChange?() } }
    }
    var onChange: (() -> Void)?
}

@main
struct JustSwapApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @AppStorage(MenuBarPrefs.hidden) private var iconHidden = false

    private var iconShown: Binding<Bool> {
        Binding(get: { !iconHidden }, set: { iconHidden = !$0 })
    }

    var body: some Scene {
        MenuBarExtra(isInserted: iconShown) {
            PopoverView(model: delegate.model, antigravity: delegate.antigravity)
        } label: {
            StatusLabel(model: delegate.model, antigravity: delegate.antigravity)
        }
        .menuBarExtraStyle(.window)
    }
}

/// Status item: the logo and the parts picked in Settings > Menu bar.
struct StatusLabel: View {
    let model: AppModel
    let antigravity: AntigravityAppModel
    @AppStorage(MenuBarPrefs.logo) private var logo = true
    @AppStorage(MenuBarPrefs.account) private var account = false
    @AppStorage(MenuBarPrefs.organization) private var organization = false
    @AppStorage(MenuBarPrefs.fiveHour) private var fiveHour = false
    @AppStorage(MenuBarPrefs.sevenDay) private var sevenDay = false
    @AppStorage(MenuBarPrefs.separator) private var separator = TitleSeparator.standard
    @AppStorage(MenuBarPrefs.customSeparator) private var customSeparator = ""
    @AppStorage(MenuBarPrefs.followActiveClaude) private var followActiveClaude = true
    @AppStorage(MenuBarPrefs.followActiveAntigravity) private var followActiveAntigravity = true
    @AppStorage(MenuBarPrefs.pinnedAccounts) private var pinnedJSON = "[]"
    @AppStorage(MenuBarPrefs.hiddenAccounts) private var hiddenJSON = "[]"
    @AppStorage(MenuBarPrefs.antigravityShow3P) private var showAntigravity3P = false
    private static let glyph = LogoArt.templateImage()

    var body: some View {
        let sep = TitleSeparator.resolve(choice: separator, custom: customSeparator)
        let t = title(separator: sep)
        if t.segments.isEmpty {
            Image(nsImage: Self.glyph)
        } else {
            Image(nsImage: MenuBarStripRenderer.render(logo: t.logo, segments: t.segments, separator: sep))
        }
    }

    private func title(separator resolvedSeparator: String) -> StatusTitle {
        let items = MenuBarItems(logo: logo, account: account, organization: organization,
                                 fiveHour: fiveHour, sevenDay: sevenDay)
        let vis = MenuBarAccountVisibility(pinnedJSON: pinnedJSON, hiddenJSON: hiddenJSON)
        var entries: [MenuBarEntry] = []

        for row in (model.list?.accounts ?? []).sorted(by: { $0.number < $1.number }) {
            let key = MenuBarAccountVisibility.key(provider: .claude, email: row.email)
            guard vis.isVisible(key: key, isActive: row.active, followActive: followActiveClaude) else { continue }
            entries.append(MenuBarEntry(
                provider: .claude,
                accountKey: key,
                shortName: model.shortName(row),
                organization: model.organization(row),
                primaryFiveHour: row.displayUsage?.fiveHour?.pct,
                primarySevenDay: row.displayUsage?.sevenDay?.pct,
                isActive: row.active
            ))
        }

        for acct in antigravity.accounts.sorted(by: { $0.number < $1.number }) {
            let key = MenuBarAccountVisibility.key(provider: .antigravity, email: acct.email)
            guard vis.isVisible(key: key, isActive: acct.active, followActive: followActiveAntigravity) else { continue }
            entries.append(MenuBarEntry(
                provider: .antigravity,
                accountKey: key,
                shortName: acct.shortName,
                organization: nil,
                primaryFiveHour: acct.displayUsage?.gemini.fiveHour?.usedPct,
                primarySevenDay: acct.displayUsage?.gemini.weekly?.usedPct,
                secondaryFiveHour: acct.displayUsage?.thirdParty.fiveHour?.usedPct,
                secondarySevenDay: acct.displayUsage?.thirdParty.weekly?.usedPct,
                isActive: acct.active
            ))
        }

        return StatusTitle.composeMulti(
            items,
            entries: entries,
            showAntigravity3P: showAntigravity3P,
            separator: resolvedSeparator
        )
    }
}
