import AppKit
import JustSwapCore
import SwiftUI

struct AntigravityHistoryTab: View {
    @Bindable var model: AntigravityAppModel
    @State private var showRecent = true
    @State private var showOlder = false

    var body: some View {
        let all = model.history
        let recent = Array(all.prefix(12))
        let older = Array(all.dropFirst(12))
        VStack(alignment: .leading, spacing: Theme.pad) {
            SectionHeader(title: "Switch history", accessory: "arrow.clockwise", accessoryHelp: "Reload") {
                model.reloadHistoryAndLog()
            }
            if all.isEmpty {
                EmptyState(icon: "clock", text: "No Antigravity switches recorded yet")
            }
            if !recent.isEmpty {
                CollapsibleSection(title: "Recent", count: recent.count, total: all.count, expanded: $showRecent) {
                    rows(recent)
                }
            }
            if !older.isEmpty {
                CollapsibleSection(title: "Older", count: older.count, total: all.count, expanded: $showOlder) {
                    rows(older)
                }
            }
        }
    }

    private func rows(_ items: [AntigravitySwitchRecord]) -> some View {
        Card {
            ForEach(Array(items.enumerated()), id: \.element.id) { i, r in
                if i > 0 { Rectangle().fill(Theme.hairline).frame(height: 1) }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: Theme.gap) {
                        Image(systemName: r.warnings.isEmpty
                              ? (r.trigger == nil ? "hand.tap" : "arrow.triangle.2.circlepath")
                              : "exclamationmark.triangle")
                            .font(Theme.font(11))
                            .foregroundStyle(r.warnings.isEmpty
                                             ? (r.trigger == nil ? Theme.muted : Theme.secondary)
                                             : Theme.warn)
                            .frame(width: 16)
                        Text(slotLabel(slot: r.fromSlot, email: r.fromEmail))
                            .font(Theme.font(12)).foregroundStyle(Theme.secondary).lineLimit(1)
                        Image(systemName: "arrow.right").font(Theme.font(9)).foregroundStyle(Theme.muted)
                        Text(slotLabel(slot: r.toSlot, email: r.toEmail))
                            .font(Theme.font(12, .medium)).lineLimit(1)
                        Spacer(minLength: 4)
                        if let t = r.trigger {
                            Text(t).font(Theme.mono(10)).foregroundStyle(Theme.muted)
                        }
                        Text(Format.clock(r.date)).font(Theme.figures(11)).foregroundStyle(Theme.secondary)
                    }
                    if !r.warnings.isEmpty {
                        Text(r.warnings.joined(separator: " · "))
                            .font(Theme.font(10))
                            .foregroundStyle(Theme.warn)
                            .padding(.leading, 22)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    private func slotLabel(slot: Int?, email: String?) -> String {
        if let slot {
            return model.label(forSlot: slot)
        }
        if let email, !email.isEmpty {
            return email.split(separator: "@", maxSplits: 1).first.map(String.init) ?? email
        }
        return "—"
    }
}

struct AntigravityLogTab: View {
    @Bindable var model: AntigravityAppModel
    @State private var infoOnly = false

    var body: some View {
        let lines = model.parsedLogLines.filter {
            !infoOnly || ($0.level != "DEBUG" && !$0.message.lowercased().hasPrefix("usage "))
        }
        VStack(alignment: .leading, spacing: Theme.pad) {
            SectionHeader(
                title: "antigravity-swap.log",
                accessory: "arrow.up.forward.square",
                accessoryHelp: "Open in the default editor"
            ) {
                NSWorkspace.shared.open(model.vault.logURL)
            }
            ToggleCard(
                icon: "line.3.horizontal.decrease",
                title: "Hide usage lines",
                description: "Keep switches, warnings and errors only"
            ) {
                Toggle("", isOn: $infoOnly).systemSwitch()
            }
            if lines.isEmpty {
                EmptyState(icon: "doc.text", text: "The log is empty")
            } else {
                Card {
                    ForEach(lines.suffix(60).reversed()) { line in
                        VStack(alignment: .leading, spacing: 0) {
                            HStack(spacing: Theme.gap) {
                                if let d = line.date {
                                    Text(Format.clock(d, seconds: true)).font(Theme.figures(10))
                                        .foregroundStyle(Theme.muted)
                                }
                                if !line.level.isEmpty && line.level != "INFO" {
                                    Text(line.level).font(Theme.mono(9, .medium)).foregroundStyle(levelColor(line.level))
                                }
                            }
                            Text(line.message)
                                .font(Theme.mono(11))
                                .foregroundStyle(Theme.secondary)
                                .lineLimit(3)
                                .textSelection(.enabled)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    private func levelColor(_ level: String) -> Color {
        switch level {
        case "ERROR", "CRITICAL": return Theme.bad
        case "WARNING": return Theme.warn
        default: return Theme.muted
        }
    }
}
