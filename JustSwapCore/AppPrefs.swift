import Foundation

/// Active provider selected in the popover and multi-provider menu bar.
public enum ActiveProvider: String, CaseIterable, Identifiable, Sendable {
    case claude
    case antigravity

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .claude: return "Claude"
        case .antigravity: return "Antigravity"
        }
    }
}

/// UserDefaults keys for the status item, one per switch on the settings page.
public enum MenuBarPrefs {
    public static let logo = "menuBarShowLogo"
    public static let account = "menuBarShowAccount"
    public static let organization = "menuBarShowOrganization"
    public static let fiveHour = "menuBarShowFiveHour"
    public static let sevenDay = "menuBarShowSevenDay"
    /// Removes the status item; reopening the app shows the popover in a window.
    public static let hidden = "menuBarIconHidden"
    /// A `TitleSeparator` preset or its custom tag, and the custom string.
    public static let separator = "menuBarSeparator"
    public static let customSeparator = "menuBarSeparatorCustom"
    /// Multi-provider menu bar visibility controls.
    public static let followActiveClaude = "menuBarFollowActiveClaude"
    public static let followActiveAntigravity = "menuBarFollowActiveAntigravity"
    public static let pinnedAccounts = "menuBarPinnedAccounts"
    public static let hiddenAccounts = "menuBarHiddenAccounts"
    public static let antigravityShow3P = "menuBarAntigravityShow3P"

    public static var defaults: [String: Any] {
        let d = MenuBarItems()
        return [
            logo: d.logo, account: d.account, organization: d.organization,
            fiveHour: d.fiveHour, sevenDay: d.sevenDay, hidden: false,
            separator: TitleSeparator.standard, customSeparator: "",
            followActiveClaude: true, followActiveAntigravity: true,
            pinnedAccounts: "[]", hiddenAccounts: "[]",
            antigravityShow3P: false,
        ]
    }

    /// Registration is process-wide, whichever UserDefaults instance it goes through.
    public static func register(_ ud: UserDefaults = .standard) {
        ud.register(defaults: defaults)
        migrate(ud)
    }

    /// One-time move from `titleMode` + `showAccountName`: only values the
    /// user actually stored count, then the old keys go.
    private static func migrate(_ ud: UserDefaults) {
        let mode = ud.string(forKey: "titleMode")
        let account = ud.object(forKey: "showAccountName") as? Bool
        guard mode != nil || account != nil else { return }
        let items = MenuBarItems.migrated(titleMode: mode, showAccountName: account)
        ud.set(items.logo, forKey: logo)
        ud.set(items.account, forKey: Self.account)
        ud.set(items.organization, forKey: organization)
        ud.set(items.fiveHour, forKey: fiveHour)
        ud.set(items.sevenDay, forKey: sevenDay)
        ud.removeObject(forKey: "titleMode")
        ud.removeObject(forKey: "showAccountName")
    }
}

/// App switches on the settings page that are not about the status item.
public enum AppPrefs {
    /// Refresh skips disabled slots.
    public static let ignoreDisabled = "refreshIgnoresDisabled"
    /// Shows the Log tab.
    public static let showLogTab = "showLogTab"
    public static let autoSwitchEnabled = "autoSwitchEnabled"
    public static let antigravityAutoSwitchEnabled = "antigravityAutoSwitchEnabled"
    public static let selectedProvider = "selectedProvider"
    /// Popover body text in points; every font scales from it.
    public static let textSize = "textSize"
    public static let textSizes: ClosedRange<Double> = 11...16
    public static let defaultTextSize: Double = 13

    public static let defaults: [String: Bool] = [
        autoSwitchEnabled: true,
        ignoreDisabled: false,
        showLogTab: false,
    ]

    public static func register(_ ud: UserDefaults = .standard) {
        ud.register(defaults: defaults)
        ud.register(defaults: [
            antigravityAutoSwitchEnabled: true,
            selectedProvider: ActiveProvider.claude.rawValue,
        ])
    }
}

/// Pure value-type resolver for per-account menu bar visibility across providers.
public struct MenuBarAccountVisibility: Equatable, Sendable {
    public var pinned: Set<String>
    public var hidden: Set<String>

    public init(pinned: Set<String> = [], hidden: Set<String> = []) {
        self.pinned = pinned
        self.hidden = hidden
    }

    public init(pinnedJSON: String, hiddenJSON: String) {
        self.pinned = Set(Self.decodeList(pinnedJSON))
        self.hidden = Set(Self.decodeList(hiddenJSON))
    }

    public var pinnedJSON: String { Self.encodeList(pinned) }
    public var hiddenJSON: String { Self.encodeList(hidden) }

    public static func key(provider: ActiveProvider, email: String) -> String {
        "\(provider.rawValue):\(email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
    }

    public func isVisible(key: String, isActive: Bool, followActive: Bool) -> Bool {
        if hidden.contains(key) { return false }
        if pinned.contains(key) { return true }
        return isActive && followActive
    }

    public mutating func setVisible(key: String, visible: Bool, isActive: Bool, followActive: Bool) {
        if visible {
            hidden.remove(key)
            if isActive && followActive {
                pinned.remove(key)
            } else {
                pinned.insert(key)
            }
        } else {
            pinned.remove(key)
            if isActive && followActive {
                hidden.insert(key)
            } else {
                hidden.remove(key)
            }
        }
    }

    private static func decodeList(_ json: String) -> [String] {
        guard let data = json.data(using: .utf8),
              let arr = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return arr
    }

    private static func encodeList(_ set: Set<String>) -> String {
        let sorted = set.sorted()
        guard let data = try? JSONEncoder().encode(sorted),
              let str = String(data: data, encoding: .utf8) else {
            return "[]"
        }
        return str
    }
}

/// The popover's tabs. Log is hidden unless "Show log tab" is on.
public enum PopoverTab: String, CaseIterable, Identifiable, Sendable {
    case accounts, autoswitch, history, log
    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .accounts: return "Accounts"
        case .autoswitch: return "Autoswitch"
        case .history: return "History"
        case .log: return "Log"
        }
    }

    public var icon: String {
        switch self {
        case .accounts: return "person.2"
        case .autoswitch: return "arrow.triangle.2.circlepath"
        case .history: return "clock.arrow.circlepath"
        case .log: return "text.alignleft"
        }
    }

    public static func visible(showLog: Bool) -> [PopoverTab] {
        showLog ? allCases : allCases.filter { $0 != .log }
    }

    /// `--tab` values; the old names open the tabs that took their place.
    public init?(argument: String) {
        switch argument.lowercased() {
        case "slots", "tokens": self = .accounts
        default: self.init(rawValue: argument.lowercased())
        }
    }
}

/// Where each `cswap config` key is edited: `autoswitch.*` on the Autoswitch
/// tab, everything else on the settings page, sections in schema order.
public enum SettingsLayout {
    public static let autoswitchSection = "autoswitch"

    public static func autoswitch(_ settings: [ConfigSetting]) -> [ConfigSetting] {
        settings.filter { $0.section == autoswitchSection }
    }

    public static func generalSections(_ settings: [ConfigSetting]) -> [(section: String, settings: [ConfigSetting])] {
        var order: [String] = []
        for s in settings where s.section != autoswitchSection && !order.contains(s.section) { order.append(s.section) }
        return order.map { sec in (sec, settings.filter { $0.section == sec }) }
    }
}
