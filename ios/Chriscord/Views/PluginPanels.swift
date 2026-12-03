import SwiftUI
import UIKit

// The server's plugins, from the puzzle piece in the chat's header (the
// desktop's plugin tray): a list of them, and each one's own card with its
// panel — what it's showing (the music player's now playing, its buttons,
// its queue), drawn from the blocks it describes. Plugins never run code
// in the app.

/// The list, then a plugin's card in the same sheet.
struct PluginsSheet: View {
    /// Puts "/<id> " in the message box, for a plugin's commands.
    let startCommand: (ServerPlugin) -> Void
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var openID: String?

    var body: some View {
        Group {
            if let id = openID, let plugin = store.plugins.first(where: { $0.id == id }) {
                PluginCard(plugin: plugin,
                           back: store.plugins.count > 1 ? { withAnimation(.easeOut(duration: 0.2)) { openID = nil } } : nil,
                           startCommand: { p in dismiss(); startCommand(p) })
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            } else {
                list.transition(.move(edge: .leading).combined(with: .opacity))
            }
        }
        .background(store.palette.bgMid.ignoresSafeArea())
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(store.palette.bgMid)
        .presentationCornerRadius(24)
        .onAppear {
            // Just one plugin: straight to it.
            if store.plugins.count == 1, let only = store.plugins.first, only.panel != nil { openID = only.id }
        }
        .onChange(of: openID) { _, id in store.openPluginPanel = id }
        .onDisappear { store.openPluginPanel = nil }
    }

    private var list: some View {
        let p = store.palette
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Plugins").font(.title2.weight(.heavy)).foregroundStyle(p.textStrong)
                    Text("run by this server").font(.subheadline).foregroundStyle(p.textMuted)
                }
                .padding(.horizontal, 20)
                .padding(.top, 22)
                .padding(.bottom, 12)
                VStack(spacing: 0) {
                    ForEach(store.plugins) { plugin in
                        Button {
                            if plugin.panel != nil {
                                withAnimation(.easeOut(duration: 0.2)) { openID = plugin.id }
                            } else {
                                dismiss()
                                startCommand(plugin)
                            }
                        } label: {
                            row(plugin)
                        }
                        .buttonStyle(RowPressStyle(highlight: p.bgLight))
                        if plugin.id != store.plugins.last?.id {
                            Rectangle().fill(p.border).frame(height: 1).padding(.leading, 70)
                        }
                    }
                }
                .background(p.bgDark, in: RoundedRectangle(cornerRadius: 14))
                .padding(.horizontal, 14)
                Text("Plugins run on the server: whoever runs it can see what you send them, and any channel the signed member list lets them read. They can play into calls but never hear them. Type / in a channel for their commands.")
                    .font(.caption)
                    .foregroundStyle(p.textMuted)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)
            }
        }
    }

    private func row(_ plugin: ServerPlugin) -> some View {
        let p = store.palette
        return HStack(spacing: 12) {
            PluginIcon(plugin: plugin, size: 42)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(plugin.title).font(.body.weight(.semibold)).foregroundStyle(p.textStrong).lineLimit(1)
                    if !plugin.running {
                        Text("not running").font(.caption2.weight(.bold)).foregroundStyle(p.textMuted)
                    }
                }
                HStack(spacing: 4) {
                    if !plugin.commandList.isEmpty {
                        Text("/\(plugin.id)").font(.caption.monospaced()).foregroundStyle(store.palette.accent)
                    }
                    if let d = plugin.description, !d.isEmpty {
                        Text(d).font(.caption).foregroundStyle(p.textMuted).lineLimit(2)
                    }
                }
            }
            Spacer(minLength: 0)
            Icon("chevron_right", size: 18).foregroundStyle(p.textMuted)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
    }
}

/// A plugin's icon: the picture it ships, else its account's picture (the
/// coloured circle with its initial by default), as on the desktop.
struct PluginIcon: View {
    let plugin: ServerPlugin
    var size: CGFloat = 36
    @Environment(ChatStore.self) private var store

    private var shipped: UIImage? {
        guard let icon = plugin.icon, icon.hasPrefix("data:image/"),
              let comma = icon.firstIndex(of: ","),
              let data = Data(base64Encoded: String(icon[icon.index(after: comma)...])) else { return nil }
        return UIImage(data: data)
    }

    var body: some View {
        if let img = shipped {
            Image(uiImage: img).resizable().interpolation(.high).scaledToFit()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
        } else if let u = plugin.username {
            AvatarView(username: u, size: size)
        } else {
            Circle().fill(AvatarView.color(for: plugin.title))
                .frame(width: size, height: size)
                .overlay(Text(String(plugin.title.prefix(1)).uppercased())
                    .font(.system(size: size * 0.45, weight: .bold)).foregroundStyle(.white))
        }
    }
}

// MARK: - A plugin's card

struct PluginCard: View {
    let plugin: ServerPlugin
    var back: (() -> Void)?
    let startCommand: (ServerPlugin) -> Void
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let p = store.palette
        let shown = store.panelFor(plugin.id)
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                if let u = plugin.username { volume(u) }
                VStack(alignment: .leading, spacing: 12) {
                    if !plugin.running {
                        muted("\(plugin.title) isn’t running right now.")
                    } else if let shown, !(shown.shown.panel.blocks ?? []).isEmpty {
                        PanelBlocksView(plugin: plugin, shown: shown.shown, board: shown.board)
                    } else {
                        muted("Nothing to show yet.")
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(p.bgDark, in: RoundedRectangle(cornerRadius: 14))
                if let r = store.pluginReply, r.inPanel, r.plugin == plugin.id {
                    PluginReplyView(reply: r).padding(.horizontal, -12)
                }
                if !plugin.commandList.isEmpty {
                    Button { startCommand(plugin) } label: {
                        HStack(spacing: 4) {
                            Text("Or type")
                            Text("/\(plugin.id)").font(.footnote.monospaced()).foregroundStyle(store.palette.accent)
                            Text("in a channel for its commands.")
                        }
                        .font(.footnote)
                        .foregroundStyle(p.textMuted)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 18)
            .padding(.bottom, 24)
            .animation(.easeOut(duration: 0.2), value: store.pluginReply)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private var header: some View {
        let p = store.palette
        return HStack(spacing: 12) {
            if let back {
                Button(action: back) {
                    Icon("arrow_back", size: 22).foregroundStyle(p.textMuted).frame(width: 32, height: 40)
                }
                .buttonStyle(ChromePressStyle())
                .accessibilityLabel("All plugins")
            }
            PluginIcon(plugin: plugin, size: 56)
            VStack(alignment: .leading, spacing: 4) {
                Text(plugin.title).font(.title2.weight(.heavy)).foregroundStyle(p.textStrong).lineLimit(1)
                HStack(spacing: 6) {
                    Text("PLUGIN")
                        .font(.system(size: 10, weight: .heavy))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(p.accent, in: RoundedRectangle(cornerRadius: 4))
                    if plugin.encrypted {
                        IconLabel("End-to-end encrypted", icon: "lock", size: 12, spacing: 3)
                            .font(.caption2)
                            .foregroundStyle(p.textMuted)
                    }
                }
                if let d = plugin.description, !d.isEmpty {
                    Text(d).font(.caption).foregroundStyle(p.textMuted).lineLimit(3)
                }
            }
            Spacer(minLength: 0)
        }
    }

    /// How loud it is in calls, for you (the same setting as in the call).
    private func volume(_ user: String) -> some View {
        let p = store.palette
        let call = store.call
        let a = call.audio(user)
        return HStack(spacing: 10) {
            Button { call.toggleLocalMute(user) } label: {
                Icon(a.muted ? "volume_off" : "volume_up", size: 20)
                    .foregroundStyle(a.muted ? Color.ccRed : p.text)
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(ChromePressStyle())
            .accessibilityLabel(a.muted ? "Unmute, just for you" : "Mute, just for you")
            Slider(value: Binding(get: { call.audio(user).volume },
                                  set: { v in
                                      call.setVolume((v * 100).rounded() / 100, for: user)
                                      if call.audio(user).muted, v > 0 { call.toggleLocalMute(user) } // turning it up unmutes
                                  }),
                   in: 0...2)
                .tint(p.accent)
                .opacity(a.muted ? 0.4 : 1)
            Text("\(Int((a.volume * 100).rounded()))%")
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(p.textMuted)
                .frame(width: 44, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(p.bgDark, in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(plugin.title)'s volume in calls, just for you")
    }

    private func muted(_ s: String) -> some View {
        Text(s).font(.subheadline).foregroundStyle(store.palette.textMuted)
    }
}

// MARK: - The blocks

/// A panel's blocks (the desktop's renderPanelBlocks): title, text,
/// progress, buttons, input, list — at most 40, anything else skipped.
struct PanelBlocksView: View {
    let plugin: ServerPlugin
    let shown: ShownPanel
    let board: String
    @Environment(ChatStore.self) private var store
    @Environment(\.openURL) private var openURL

    var body: some View {
        let blocks = Array((shown.panel.blocks ?? []).prefix(40))
        ForEach(Array(blocks.enumerated()), id: \.offset) { _, b in
            block(b)
        }
    }

    @ViewBuilder private func block(_ b: PanelBlock) -> some View {
        let p = store.palette
        switch b.type {
        case "title":
            VStack(alignment: .leading, spacing: 2) {
                if let link = b.link, link.lowercased().hasPrefix("http"), let url = URL(string: link) {
                    Button { openURL(url) } label: {
                        Text(b.text ?? "").font(.headline).foregroundStyle(p.textStrong).underline()
                            .multilineTextAlignment(.leading)
                    }
                    .buttonStyle(.plain)
                } else {
                    Text(b.text ?? "").font(.headline).foregroundStyle(p.textStrong)
                }
                if let sub = b.sub, !sub.isEmpty {
                    Text(sub).font(.subheadline).foregroundStyle(p.textMuted)
                }
            }
        case "text":
            Text(b.text ?? "")
                .font(.subheadline)
                .foregroundStyle(b.style == "muted" ? p.textMuted : p.text)
                .fixedSize(horizontal: false, vertical: true)
        case "progress":
            PanelProgress(block: b, at: shown.at)
        case "buttons":
            let buttons = Array((b.buttons ?? []).prefix(8))
            HStack(spacing: 8) {
                ForEach(Array(buttons.enumerated()), id: \.offset) { _, x in
                    PanelButtonView(button: x, compact: false) { act(x.action, x.value ?? "") }
                }
            }
            .frame(maxWidth: .infinity)
        case "input":
            PanelInput(block: b) { value in act(b.action, value) }
        case "list":
            PanelList(block: b) { x in act(x.action, x.value ?? "") }
        default:
            EmptyView()
        }
    }

    private func act(_ action: String?, _ value: String) {
        guard let action, !action.isEmpty else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        Task { await store.pluginAction(plugin, action: action, value: value, board: board) }
    }
}

/// A button a plugin describes: its icon (one of the app's) or its label.
struct PanelButtonView: View {
    let button: PanelButton
    var compact: Bool
    let tap: () -> Void
    @Environment(ChatStore.self) private var store
    @State private var busy = false

    private var iconName: String? {
        guard let i = button.icon, !i.isEmpty, UIImage(named: "mi-\(i)") != nil else { return nil }
        return i
    }

    var body: some View {
        let p = store.palette
        let style = button.style ?? ""
        let fill: Color = style == "primary" ? p.accent : style == "danger" ? Color.ccRed : style == "on" ? p.accent.opacity(0.25) : p.bgLight
        let fg: Color = style == "primary" || style == "danger" ? .white : style == "on" ? p.accent : p.text
        let label = button.label ?? button.action ?? ""
        Button {
            guard !busy else { return }
            busy = true
            tap()
            // Not again until it's had a moment to answer (as the desktop).
            Task { try? await Task.sleep(nanoseconds: 1_500_000_000); busy = false }
        } label: {
            Group {
                if let iconName {
                    Icon(iconName, size: compact ? 18 : 22)
                } else {
                    Text(label).font((compact ? Font.caption : Font.subheadline).weight(.semibold)).lineLimit(1)
                }
            }
            .foregroundStyle(fg)
            .frame(minWidth: compact ? 30 : 44, minHeight: compact ? 30 : 40)
            .padding(.horizontal, iconName == nil ? 10 : 0)
            .background(fill, in: Capsule())
        }
        .buttonStyle(ChromePressStyle())
        .disabled(button.disabled == true || busy)
        .opacity(button.disabled == true ? 0.45 : 1)
        .accessibilityLabel(label)
    }
}

/// Where it's got to, moving along by itself while it plays.
struct PanelProgress: View {
    let block: PanelBlock
    let at: Date
    @Environment(ChatStore.self) private var store

    var body: some View {
        let p = store.palette
        let dur = max(0, block.durationMs ?? 0)
        let live = block.live == true
        TimelineView(.periodic(from: .now, by: 0.5)) { ctx in
            let t: Double = {
                var t = max(0, block.elapsedMs ?? 0)
                if block.running == true { t += ctx.date.timeIntervalSince(at) * 1000 }
                return dur > 0 ? min(t, dur) : t
            }()
            let frac = live || dur == 0 ? 1 : t / dur
            VStack(spacing: 4) {
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(p.bgLight)
                        Capsule().fill(live ? Color.ccRed : p.accent)
                            .frame(width: max(4, g.size.width * frac))
                    }
                }
                .frame(height: 5)
                HStack {
                    Text(live ? "LIVE · \(Self.clock(t))" : Self.clock(t))
                    Spacer()
                    if !live, dur > 0 { Text(Self.clock(dur)) }
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(live ? Color.ccRed : p.textMuted)
            }
        }
    }

    static func clock(_ ms: Double) -> String {
        let s = max(0, Int(ms / 1000)), h = s / 3600, m = s % 3600 / 60, x = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, x) : String(format: "%d:%02d", m, x)
    }
}

/// A box to type into (a song to add, say) and its button.
struct PanelInput: View {
    let block: PanelBlock
    let submit: (String) -> Void
    @Environment(ChatStore.self) private var store
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        let p = store.palette
        HStack(spacing: 8) {
            TextField("", text: $text, prompt: Text(block.placeholder ?? "").foregroundColor(p.textMuted))
                .foregroundStyle(p.text)
                .focused($focused)
                .submitLabel(.send)
                .autocorrectionDisabled()
                .onSubmit(send)
                .padding(.horizontal, 12)
                .frame(height: 38)
                .background(p.bgMid, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(focused ? p.accent.opacity(0.7) : p.border, lineWidth: 1))
            Button(action: send) {
                Text(block.button ?? "Send")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .frame(height: 38)
                    .background(p.accent, in: RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(ChromePressStyle())
            .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    private func send() {
        let v = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2000))
        guard !v.isEmpty else { return }
        text = ""
        submit(v)
    }
}

/// A numbered list (the queue), each item with its own buttons.
struct PanelList: View {
    let block: PanelBlock
    let tap: (PanelButton) -> Void
    @Environment(ChatStore.self) private var store

    var body: some View {
        let p = store.palette
        let items = Array((block.items ?? []).prefix(100))
        VStack(alignment: .leading, spacing: 6) {
            if let t = block.title, !t.isEmpty {
                Text(t.uppercased()).font(.caption.weight(.bold)).tracking(0.5).foregroundStyle(p.textMuted)
            }
            if items.isEmpty {
                Text(block.empty ?? "Nothing here.").font(.subheadline).foregroundStyle(p.textMuted)
            }
            ForEach(Array(items.enumerated()), id: \.offset) { i, it in
                HStack(spacing: 10) {
                    Text("\(i + 1)")
                        .font(.caption.weight(.bold).monospacedDigit())
                        .foregroundStyle(p.textMuted)
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(it.title ?? "").font(.subheadline).foregroundStyle(p.text).lineLimit(2)
                        if let sub = it.sub, !sub.isEmpty {
                            Text(sub).font(.caption).foregroundStyle(p.textMuted).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                    ForEach(Array((it.actions ?? []).prefix(4).enumerated()), id: \.offset) { _, x in
                        PanelButtonView(button: x, compact: true) { tap(x) }
                    }
                }
                .padding(.vertical, 4)
            }
            if let more = block.more, !more.isEmpty {
                Text(more).font(.caption).foregroundStyle(p.textMuted)
            }
        }
    }
}
