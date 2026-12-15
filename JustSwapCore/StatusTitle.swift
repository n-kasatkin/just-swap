import Foundation

/// What the menu bar status item shows; each part is independent.
public struct MenuBarItems: Equatable, Sendable {
    public var logo: Bool
    public var account: Bool
    public var organization: Bool
    public var fiveHour: Bool
    public var sevenDay: Bool

    public init(logo: Bool = true, account: Bool = false, organization: Bool = false,
                fiveHour: Bool = false, sevenDay: Bool = false) {
        self.logo = logo
        self.account = account
        self.organization = organization
        self.fiveHour = fiveHour
        self.sevenDay = sevenDay
    }

    /// The items the pre-checkbox settings stood for: `titleMode` (none, 5h,
    /// 7d, both) and `showAccountName`, with their old defaults for a missing value.
    public static func migrated(titleMode: String?, showAccountName: Bool?) -> MenuBarItems {
        let mode = titleMode ?? "5h"
        return MenuBarItems(account: showAccountName ?? true,
                            fiveHour: mode == "5h" || mode == "both",
                            sevenDay: mode == "7d" || mode == "both")
    }
}

/// What goes between the text parts of the status item: a preset or a short custom string.
public enum TitleSeparator {
    public static let standard = " · "
    public static let presets = [" · ", " | ", " / ", " — ", " "]
    /// The stored choice that selects the custom string.
    public static let customTag = "custom"
    public static let customMaxLength = 3

    /// The separator for a stored choice: a preset as is, the custom string cut
    /// to `customMaxLength`, and the standard one for an empty custom string or
    /// an unknown choice.
    public static func resolve(choice: String?, custom: String?) -> String {
        if choice == customTag {
            let c = String((custom ?? "").prefix(customMaxLength))
            return c.isEmpty ? standard : c
        }
        if let choice, presets.contains(choice) { return choice }
        return standard
    }
}

public struct MenuBarEntry: Equatable, Sendable {
    public var provider: ActiveProvider
    public var accountKey: String
    public var shortName: String
    public var organization: String?
    public var primaryFiveHour: Double?
    public var primarySevenDay: Double?
    public var secondaryFiveHour: Double?
    public var secondarySevenDay: Double?
    public var isActive: Bool

    public init(
        provider: ActiveProvider,
        accountKey: String,
        shortName: String,
        organization: String? = nil,
        primaryFiveHour: Double? = nil,
        primarySevenDay: Double? = nil,
        secondaryFiveHour: Double? = nil,
        secondarySevenDay: Double? = nil,
        isActive: Bool = false
    ) {
        self.provider = provider
        self.accountKey = accountKey
        self.shortName = shortName
        self.organization = organization
        self.primaryFiveHour = primaryFiveHour
        self.primarySevenDay = primarySevenDay
        self.secondaryFiveHour = secondaryFiveHour
        self.secondarySevenDay = secondarySevenDay
        self.isActive = isActive
    }
}

public struct StatusTitle: Equatable, Sendable {
    public struct Segment: Equatable, Sendable {
        public var provider: ActiveProvider
        public var text: String

        public init(provider: ActiveProvider, text: String) {
            self.provider = provider
            self.text = text
        }
    }

    public var logo: Bool
    public var text: String?
    public var segments: [Segment]

    public init(logo: Bool, text: String?, segments: [Segment] = []) {
        self.logo = logo
        self.text = text
        self.segments = segments
    }

    /// Composes the status item for the active slot, `separator` between
    /// every visible text part. A window without a reading shows "–"; with no
    /// slot loaded only the logo can show. The logo comes back whenever
    /// nothing else would, so the item is never empty.
    public static func compose(_ items: MenuBarItems, account: String?, organization: String?,
                               usage: Usage?, hasActive: Bool,
                               separator: String = TitleSeparator.standard) -> StatusTitle {
        var parts: [String] = []
        if hasActive {
            if items.account, let a = account, !a.isEmpty { parts.append(a) }
            if items.organization, let o = organization, !o.isEmpty { parts.append(o) }
            if items.fiveHour { parts.append(percent(usage?.fiveHour)) }
            if items.sevenDay { parts.append(percent(usage?.sevenDay)) }
        }
        let text = parts.isEmpty ? nil : parts.joined(separator: separator)
        return StatusTitle(logo: items.logo || text == nil, text: text)
    }

    /// Composes the status item across one or more visible multi-provider accounts.
    /// Antigravity entries show Gemini by default and optionally append `3P` when
    /// `showAntigravity3P` is true. Falls back to the logo whenever text is empty.
    public static func composeMulti(_ items: MenuBarItems, entries: [MenuBarEntry],
                                    showAntigravity3P: Bool = false,
                                    separator: String = TitleSeparator.standard) -> StatusTitle {
        var segments: [Segment] = []
        for entry in entries {
            var parts: [String] = []
            if items.account, !entry.shortName.isEmpty { parts.append(entry.shortName) }
            if items.organization, let o = entry.organization, !o.isEmpty { parts.append(o) }
            if entry.provider == .antigravity && showAntigravity3P && (items.fiveHour || items.sevenDay) {
                var gParts: [String] = []
                var tParts: [String] = []
                if items.fiveHour {
                    gParts.append(percentValue(entry.primaryFiveHour))
                    tParts.append(percentValue(entry.secondaryFiveHour))
                }
                if items.sevenDay {
                    gParts.append(percentValue(entry.primarySevenDay))
                    tParts.append(percentValue(entry.secondarySevenDay))
                }
                let gText = "G " + gParts.joined(separator: "·")
                let tText = "3P " + tParts.joined(separator: "·")
                parts.append("\(gText) / \(tText)")
            } else {
                if items.fiveHour { parts.append(percentValue(entry.primaryFiveHour)) }
                if items.sevenDay { parts.append(percentValue(entry.primarySevenDay)) }
            }
            if !parts.isEmpty {
                segments.append(Segment(provider: entry.provider, text: parts.joined(separator: separator)))
            }
        }
        let text = segments.isEmpty ? nil : segments.map(\.text).joined(separator: separator)
        return StatusTitle(logo: items.logo || text == nil, text: text, segments: segments)
    }

    private static func percent(_ w: UsageWindow?) -> String {
        percentValue(w?.pct)
    }

    private static func percentValue(_ v: Double?) -> String {
        v.map(Format.percent) ?? "–"
    }
}

extension AccountRow {
    /// Alias, else the email's local part: short enough for the menu bar.
    public var shortName: String {
        if let a = alias, !a.isEmpty { return a }
        return email.split(separator: "@", maxSplits: 1).first.map(String.init) ?? email
    }
}
