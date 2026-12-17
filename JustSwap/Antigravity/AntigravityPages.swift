import AppKit
import JustSwapCore
import SwiftUI

/// Every Antigravity account with its priority tier; higher first.
struct AntigravityPrioritiesPage: View {
    @Bindable var model: AntigravityAppModel

    var body: some View {
        let rows = model.accounts.sorted { ($0.priority ?? 0, -$0.number) > ($1.priority ?? 0, -$1.number) }
        let strategy = model.antigravitySettings.strategy
        VStack(alignment: .leading, spacing: Theme.gap) {
            Text(strategy == "priority-consume-first"
                 ? "The Priority tiers strategy is on: the engine uses the highest tier first, then the soonest weekly reset within a tier."
                 : "Tiers are read only by the Priority tiers strategy (Autoswitch tab); the current strategy ignores them.")
                .font(Theme.font(11)).foregroundStyle(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let err = model.pageError { ErrorBanner(text: err) }
            if rows.isEmpty {
                EmptyState(icon: "list.number", text: "No Antigravity accounts yet")
            } else {
                Card {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { i, row in
                        if i > 0 { Rectangle().fill(Theme.hairline).frame(height: 1) }
                        HStack(spacing: Theme.gap) {
                            SlotTile(number: row.number, active: model.isActive(row), size: 20)
                            Text(row.shortName).font(Theme.font(13, .medium)).lineLimit(1)
                            if !row.isEnabled { Text("disabled").font(Theme.font(10)).foregroundStyle(Theme.muted) }
                            Spacer(minLength: 4)
                            if model.busySlots.contains(row.number) {
                                ProgressView().controlSize(.mini).scaleEffect(0.7).frame(width: 12, height: 12)
                            }
                            TierStepper(tier: row.priority ?? 0) { t in
                                Task { await model.setPriority(slot: row.number, tier: t == 0 ? nil : t) }
                            }
                            .disabled(model.busySlots.contains(row.number) || model.listBusy)
                        }
                        if let err = model.rowErrors[row.number] {
                            Text(err).font(Theme.font(10)).foregroundStyle(Theme.bad)
                        }
                    }
                }
            }
        }
    }
}

/// Unclaimed Keychain backups stashed during switch or drift detection.
struct AntigravityUnclaimedPage: View {
    @Bindable var model: AntigravityAppModel
    @State private var confirm: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.gap) {
            Text("Safety copies of a live Antigravity credential that could not be attributed to a managed slot. Purge one only when you no longer need it.")
                .font(Theme.font(11)).foregroundStyle(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let err = model.pageError { ErrorBanner(text: err) }
            if model.unclaimed.isEmpty {
                EmptyState(icon: "checkmark.circle", text: "No unclaimed credentials")
            } else {
                Card {
                    ForEach(Array(model.unclaimed.enumerated()), id: \.element.id) { i, e in
                        if i > 0 { Rectangle().fill(Theme.hairline).frame(height: 1) }
                        HStack(spacing: Theme.gap) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(e.email ?? e.id).font(Theme.mono(11)).lineLimit(1).truncationMode(.middle)
                                Text("\(e.reason) · \(Format.clock(e.stashedAt))")
                                    .font(Theme.font(10)).foregroundStyle(Theme.muted)
                            }
                            Spacer(minLength: 4)
                            if confirm == e.id {
                                ChipButton(title: "Purge", icon: "trash", tone: Theme.bad) {
                                    confirm = nil
                                    Task { await model.purgeUnclaimed(id: e.id) }
                                }
                                ChipButton(title: "Cancel", icon: nil) { confirm = nil }
                            } else {
                                ChipButton(title: "Purge…", icon: nil) { confirm = e.id }
                            }
                        }
                    }
                }
            }
        }
        .disabled(model.listBusy)
        .task { await model.loadUnclaimed() }
    }
}

/// Purge all Antigravity vault data behind a typed confirmation word.
struct AntigravityPurgePage: View {
    @Bindable var model: AntigravityAppModel
    @State private var typed = ""
    static let word = "purge"

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.gap) {
            Text("Removes every Antigravity account stored by just swap: Keychain backups, aliases, thresholds, priorities, usage cache, switch history, and settings. Your live agy login stays intact. This cannot be undone; Export first to keep a copy.")
                .font(Theme.font(11)).foregroundStyle(Theme.primary)
                .fixedSize(horizontal: false, vertical: true)
            if let err = model.pageError { ErrorBanner(text: err) }
            Card {
                FieldLine(label: "Type \(Self.word)") {
                    TextField(Self.word, text: $typed)
                        .textFieldStyle(.roundedBorder)
                        .font(Theme.mono(12))
                        .frame(width: 90)
                        .accessibilityLabel("Type \(Self.word) to confirm")
                }
                HStack {
                    Spacer()
                    if model.listBusy { ProgressView().controlSize(.mini).scaleEffect(0.7).frame(width: 12, height: 12) }
                    ChipButton(title: "Remove all Antigravity data", icon: "trash", tone: Theme.bad) {
                        Task {
                            if await model.purgeAll() {
                                typed = ""
                                model.open(nil)
                            }
                        }
                    }
                    .disabled(typed.trimmingCharacters(in: .whitespaces).lowercased() != Self.word || model.listBusy)
                }
            }
        }
    }
}

/// Interactive `agy login --no-browser` page: displays the OAuth URL with a Copy button
/// and a field to paste the authorization code or redirect URL back.
struct AntigravityLoginURLPage: View {
    @Bindable var model: AntigravityAppModel
    @State private var code = ""
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.gap) {
            Text("Open this link in the browser profile you want to sign in with, complete Google sign-in, then paste the authorization code or callback URL below.")
                .font(Theme.font(11)).foregroundStyle(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let err = model.pageError { ErrorBanner(text: err) }
            if let session = model.noBrowserSession {
                Card {
                    if let url = session.authURL {
                        Text(url.absoluteString)
                            .font(Theme.mono(10))
                            .foregroundStyle(Theme.primary)
                            .lineLimit(4)
                            .textSelection(.enabled)
                        HStack(spacing: 6) {
                            ChipButton(title: copied ? "Copied" : "Copy URL", icon: copied ? "checkmark" : "doc.on.doc", tone: Theme.accentInk) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(url.absoluteString, forType: .string)
                                copied = true
                            }
                            ChipButton(title: "Open in Browser", icon: "safari") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    } else if !session.initialOutput.isEmpty {
                        Text(session.initialOutput)
                            .font(Theme.mono(10))
                            .foregroundStyle(Theme.secondary)
                            .lineLimit(6)
                            .textSelection(.enabled)
                    }
                    Rectangle().fill(Theme.hairline).frame(height: 1)
                    FieldLine(label: "Code") {
                        TextField("Paste auth code or URL", text: $code)
                            .textFieldStyle(.roundedBorder)
                            .font(Theme.mono(11))
                            .accessibilityLabel("Authorization code or redirect URL")
                    }
                    HStack {
                        Spacer()
                        if model.listBusy {
                            ProgressView().controlSize(.mini).scaleEffect(0.7).frame(width: 12, height: 12)
                        }
                        ChipButton(title: "Cancel", icon: nil) {
                            code = ""
                            model.cancelSignInNoBrowser()
                        }
                        ChipButton(title: "Complete sign-in", icon: "checkmark", tone: Theme.accentInk) {
                            let submitted = code
                            Task {
                                if await model.completeSignInNoBrowser(code: submitted) {
                                    code = ""
                                }
                            }
                        }
                        .disabled(code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.listBusy)
                    }
                }
            } else {
                EmptyState(icon: "link", text: "No active sign-in session")
            }
        }
    }
}
