import SwiftUI

/// Over the message box while it holds a plugin command, like the desktop's:
/// the plugins ("/"), then a plugin's commands, then the command's
/// signature with the argument you're on (and its choices, to tap). Along
/// the bottom: whether it goes to the plugin end-to-end encrypted.
struct PluginSuggestView: View {
    let parsed: ParsedPluginCommand
    @Binding var draft: String
    /// What's wrong with the last try to send it.
    var error: String?
    @Environment(ChatStore.self) private var store

    private enum Kind { case plugins, commands, args }

    private var kind: Kind {
        guard parsed.plugin != nil, parsed.nsDone else { return .plugins }
        if let cmd = parsed.cmd, parsed.cmdDone || cmd.arguments.isEmpty { return .args }
        return .commands
    }

    var body: some View {
        let p = store.palette
        VStack(alignment: .leading, spacing: 0) {
            switch kind {
            case .plugins: pluginRows
            case .commands: commandRows
            case .args: argsView
            }
            if let error {
                IconLabel(error, icon: "error", size: 15, spacing: 6)
                    .font(.footnote)
                    .foregroundStyle(Color.ccRed)
                    .padding(.horizontal, 12).padding(.vertical, 6)
            }
            footer
        }
        .padding(.top, 6)
        .background(p.bgDark, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(p.border, lineWidth: 1))
        .shadow(color: .black.opacity(0.25), radius: 10, y: 4)
        .padding(.horizontal, 12)
    }

    // MARK: Plugins

    private var pluginRows: some View {
        let list = ParsedPluginCommand.commandPlugins(store.plugins).filter { $0.id.hasPrefix(parsed.ns) }
        return VStack(alignment: .leading, spacing: 0) {
            title("Plugins")
            ForEach(list) { plugin in
                row {
                    draft = "/\(plugin.id) "
                } content: {
                    HStack(spacing: 10) {
                        Icon("smart_toy", size: 18)
                            .foregroundStyle(store.palette.accent)
                            .frame(width: 28, height: 28)
                            .background(store.palette.bgLight, in: Circle())
                        VStack(alignment: .leading, spacing: 1) {
                            (slash + Text(plugin.id).foregroundStyle(nsColor)).font(.body.weight(.semibold))
                            Text([plugin.title, plugin.description ?? ""].filter { !$0.isEmpty }.joined(separator: " — "))
                                .font(.caption).foregroundStyle(store.palette.textMuted).lineLimit(1)
                        }
                    }
                }
            }
        }
    }

    // MARK: Commands

    private var commandRows: some View {
        let plugin = parsed.plugin!
        let part = parsed.cmdText.lowercased()
        let list = plugin.commandList.filter { $0.name.hasPrefix(part) }
        return VStack(alignment: .leading, spacing: 0) {
            title("\(plugin.title) commands")
            if list.isEmpty {
                Text("\(plugin.title) has no command starting “\(parsed.cmdText)”")
                    .font(.footnote).foregroundStyle(Color.ccRed)
                    .padding(.horizontal, 12).padding(.vertical, 6)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(list, id: \.name) { cmd in
                        row {
                            draft = "/\(parsed.ns) \(cmd.name)" + (cmd.arguments.isEmpty ? "" : " ")
                        } content: {
                            VStack(alignment: .leading, spacing: 2) {
                                signature(cmd, on: -1).font(.subheadline)
                                if let d = cmd.description, !d.isEmpty {
                                    Text(d).font(.caption).foregroundStyle(store.palette.textMuted).lineLimit(2)
                                }
                            }
                        }
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 240)
        }
    }

    // MARK: Arguments

    @ViewBuilder private var argsView: some View {
        let cmd = parsed.cmd!
        let arg = parsed.currentArg
        VStack(alignment: .leading, spacing: 6) {
            signature(cmd, on: parsed.argIndex)
                .font(.subheadline)
            if let arg {
                (Text(arg.name).bold()
                 + Text(arg.kind != "text" ? "  \(arg.kind)" : "").foregroundStyle(store.palette.textMuted)
                 + Text(arg.isRequired ? "" : "  optional").foregroundStyle(store.palette.textMuted)
                 + Text((arg.description ?? "").isEmpty ? "" : " — \(arg.description ?? "")"))
                    .font(.footnote)
                    .foregroundStyle(store.palette.text)
            } else if let d = cmd.description, !d.isEmpty {
                Text(d).font(.footnote).foregroundStyle(store.palette.textMuted)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        if let arg, arg.kind == "choice", let choices = arg.choices {
            let cur = (parsed.args[arg.name] ?? "").lowercased()
            let list = choices.filter { $0.lowercased().hasPrefix(cur) && $0 != parsed.args[arg.name] }
            if !list.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(list, id: \.self) { c in
                            Button { pick(choice: c) } label: {
                                Text(c)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(store.palette.textStrong)
                                    .padding(.horizontal, 12).padding(.vertical, 6)
                                    .background(store.palette.bgLight, in: Capsule())
                            }
                            .buttonStyle(ChromePressStyle())
                        }
                    }
                    .padding(.horizontal, 12)
                }
                .padding(.bottom, 6)
            }
        }
    }

    /// A choice replaces the argument being typed.
    private func pick(choice c: String) {
        let chars = Array(draft)
        let start = min(parsed.argStart, chars.count)
        let end = min(start + parsed.argLength, chars.count)
        draft = String(chars[0..<start]) + c + " " + String(chars[end...]).trimmingCharacters(in: .whitespaces)
    }

    // MARK: Pieces

    /// As on the desktop: the plugin in the accent colour, the command green,
    /// the arguments in the ordinary text colour.
    private var nsColor: Color { store.palette.accent }
    private var slash: Text { Text("/").foregroundStyle(store.palette.textMuted) }

    private func signature(_ cmd: PluginCommandSpec, on: Int) -> some View {
        var t = slash + Text(parsed.ns).foregroundStyle(nsColor) + Text(" ") + Text(cmd.name).foregroundStyle(ParsedPluginCommand.commandGreen)
        for (i, a) in cmd.arguments.enumerated() {
            let label = a.isRequired ? "<\(a.name)>" : "[\(a.name)]"
            t = t + Text(" ") + Text(label)
                .foregroundStyle(i == on ? store.palette.textStrong : store.palette.text)
                .fontWeight(i == on ? .bold : .regular)
        }
        return t.lineLimit(2)
    }

    private func title(_ s: String) -> some View {
        Text(s.uppercased())
            .font(.caption.weight(.bold))
            .tracking(0.5)
            .foregroundStyle(store.palette.textMuted)
            .padding(.horizontal, 12)
            .padding(.top, 4)
            .padding(.bottom, 4)
    }

    private func row<Content: View>(_ action: @escaping () -> Void, @ViewBuilder content: () -> Content) -> some View {
        Button {
            UISelectionFeedbackGenerator().selectionChanged()
            action()
        } label: {
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
        }
        .buttonStyle(RowPressStyle(highlight: store.palette.bgLight))
    }

    private var footer: some View {
        let p = store.palette
        let plugin = parsed.plugin
        let encrypted = plugin?.encrypted ?? ParsedPluginCommand.commandPlugins(store.plugins).allSatisfy(\.encrypted)
        var parts: [String] = []
        if kind == .args { parts.append("Send goes to \(plugin?.title ?? "the plugin")") }
        if let plugin {
            parts.append(encrypted ? "End-to-end encrypted to \(plugin.title)" : "Goes to the plugin on this server, not end-to-end encrypted")
        }
        if kind == .args { parts.append("posted in the channel too") }
        return HStack(alignment: .top, spacing: 6) {
            if plugin != nil {
                Icon(encrypted ? "lock" : "lock_open", size: 13)
            }
            Text(parts.isEmpty ? "Tap one to pick it" : parts.joined(separator: " · "))
        }
        .font(.caption2)
        .foregroundStyle(p.textMuted)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .top) { Rectangle().fill(p.border).frame(height: 1) }
        .padding(.top, 4)
    }
}

/// The box above the message box with what a plugin answered you.
struct PluginReplyView: View {
    let reply: PluginReply
    @Environment(ChatStore.self) private var store

    var body: some View {
        let p = store.palette
        HStack(alignment: .top, spacing: 10) {
            Icon(reply.error ? "error" : "smart_toy", size: 18)
                .foregroundStyle(reply.error ? Color.ccRed : p.accent)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(reply.name).font(.subheadline.weight(.bold)).foregroundStyle(p.textStrong)
                    Text("only you can see this").font(.caption2).foregroundStyle(p.textMuted)
                }
                if let asked = reply.asked {
                    Text(asked).font(.caption.monospaced()).foregroundStyle(p.textMuted).lineLimit(1)
                }
                if reply.pending {
                    HStack(spacing: 6) {
                        Spinner(size: 13)
                        Text("Waiting for \(reply.name)…").font(.footnote).foregroundStyle(p.textMuted)
                    }
                } else if let text = reply.text {
                    Text(text)
                        .font(.footnote)
                        .foregroundStyle(reply.error ? Color.ccRed : p.text)
                        .fixedSize(horizontal: false, vertical: true)
                        .lineLimit(8)
                        .textSelection(.enabled)
                }
            }
            Spacer(minLength: 0)
            Button { withAnimation(.easeOut(duration: 0.15)) { store.closePluginReply() } } label: {
                Icon("close", size: 16).foregroundStyle(p.textMuted).frame(width: 28, height: 28)
            }
            .buttonStyle(ChromePressStyle())
            .accessibilityLabel("Close")
        }
        .padding(10)
        .background(p.bgMid, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(reply.error ? Color.ccRed.opacity(0.5) : p.border, lineWidth: 1))
        .padding(.horizontal, 12)
    }
}
