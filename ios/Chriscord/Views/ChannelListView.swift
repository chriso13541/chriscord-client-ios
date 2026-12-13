import SwiftUI

/// The drawer's right side (Discord's channel list): the server you're in,
/// with Leave (hold it) at the top left and its name (tap for its options),
/// then its banner and each category's channels. The one in the chat is
/// lit up.
struct ChannelPanel: View {
    let onPick: (Board) -> Void
    let onAdd: () -> Void
    let onOptions: (SavedServer) -> Void
    @Environment(ChatStore.self) private var store

    private var server: SavedServer? {
        guard let d = store.connectedDomain?.lowercased() else { return nil }
        return store.servers.first { $0.domain.lowercased() == d }
    }

    var body: some View {
        let p = store.palette
        VStack(alignment: .leading, spacing: 0) {
            if let server {
                header(server)
                Rectangle().fill(p.border).frame(height: 1)
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if let banner = store.serverBanner {
                            // Filled into a fixed box: a scaled-to-fill image
                            // laid out by itself asks for its full width, which
                            // pushed the drawer wider than the screen.
                            Color.clear
                                .frame(maxWidth: .infinity)
                                .frame(height: 120)
                                .overlay { Image(uiImage: banner).resizable().scaledToFill() }
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                                .padding(.horizontal, 10)
                                .padding(.top, 10)
                        }
                        if store.rooms.isEmpty, !store.connecting {
                            EmptyState(icon: "tag", title: "No channels you can see")
                        }
                        ForEach(store.rooms) { room in
                            RoomSection(room: room, onPick: onPick)
                        }
                    }
                    .padding(.bottom, 24)
                }
            } else if store.joiningDomain != nil || store.connecting {
                Spinner(size: 28).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if store.servers.isEmpty {
                Spacer()
                EmptyState(icon: "dns", title: "No servers yet",
                           text: "Add one with its address or an invite link.") {
                    Button(action: onAdd) { IconLabel("Add a server", icon: "add") }
                        .buttonStyle(.chriscord(.primary, large: true))
                        .padding(.top, 4)
                }
                Spacer()
            } else {
                Spacer()
                EmptyState(icon: "dns", title: "Pick a server",
                           text: "Tap one on the left to join it. Hold one to set it to join by itself when the app opens.")
                Spacer()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(p.bgDark)
        .clipShape(UnevenRoundedRectangle(topLeadingRadius: 22, style: .continuous))
        // Down to the bottom of the screen, behind the home bar, rather
        // than stopping short of it in a square edge. (The list still
        // scrolls its last channel clear of the home bar.)
        .ignoresSafeArea(.container, edges: .bottom)
    }

    /// Leave (hold), then the server's name: tap it for its options.
    private func header(_ server: SavedServer) -> some View {
        let p = store.palette
        return HStack(spacing: 10) {
            HoldToLeaveButton(serverName: server.name) {
                store.leaveServer()
                store.notice = "Left \(server.name)"
            }
            Button { onOptions(server) } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 2) {
                        Text(server.name)
                            .font(.title3.weight(.heavy))
                            .foregroundStyle(p.textStrong)
                            .lineLimit(1)
                        Icon("chevron_right", size: 20).foregroundStyle(p.textMuted)
                    }
                    HStack(spacing: 6) {
                        Text(server.domain).lineLimit(1)
                        if store.isAutoJoin(server) {
                            IconLabel("AUTO-JOIN", icon: "bolt", size: 11, spacing: 2)
                                .font(.system(size: 10, weight: .heavy))
                                .foregroundStyle(p.accent)
                                .padding(.leading, 3).padding(.trailing, 6).padding(.vertical, 1)
                                .background(p.accent.opacity(0.18), in: Capsule())
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(p.textMuted)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(ChromePressStyle())
            .accessibilityHint("Server options")
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.top, 14)
        .padding(.bottom, 12)
    }
}

/// A category: its name (tap to fold it, like the desktop), then its channels.
private struct RoomSection: View {
    let room: Room
    let onPick: (Board) -> Void
    @Environment(ChatStore.self) private var store
    @State private var folded = false

    var body: some View {
        let p = store.palette
        VStack(alignment: .leading, spacing: 2) {
            SwipeFriendlyButton {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { folded.toggle() }
            } label: { _ in
                HStack(spacing: 4) {
                    Icon("expand_more", size: 16)
                        .rotationEffect(.degrees(folded ? -90 : 0))
                    Text(room.name)
                        .font(.subheadline.weight(.bold))
                        .lineLimit(1)
                    Spacer()
                }
                .foregroundStyle(p.textMuted)
                .padding(.horizontal, 10)
                .padding(.top, 18)
                .padding(.bottom, 6)
                .contentShape(Rectangle())
            }
            if !folded {
                ForEach(room.boards) { board in
                    if room.isVoice {
                        VoiceChannelRow(board: board)
                    } else {
                        let active = store.activeBoard?.id == board.id
                        let mentions = store.mentionCounts[board.id] ?? 0
                        SwipeFriendlyButton { onPick(board) } label: { pressed in
                            ChannelRow(icon: board.isPrivate ? "lock" : "tag", name: board.name,
                                       active: active, muted: false) {
                                if mentions > 0 {
                                    // The desktop's red @ count.
                                    Text("@\(mentions)")
                                        .font(.caption.weight(.heavy).monospacedDigit())
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 7).padding(.vertical, 2)
                                        .background(Color.ccRed, in: Capsule())
                                        .transition(.scale.combined(with: .opacity))
                                }
                            }
                            .background(pressed ? store.palette.bgLight.opacity(0.7) : .clear,
                                        in: RoundedRectangle(cornerRadius: 10))
                            .animation(.easeOut(duration: 0.1), value: pressed)
                        }
                        .padding(.horizontal, 8)
                        .accessibilityAddTraits(active ? .isSelected : [])
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }
}

/// A channel in the list: its icon (#, a lock, a speaker) and name; lit up
/// when it's the one in the chat.
private struct ChannelRow<Trailing: View>: View {
    let icon: String
    let name: String
    let active: Bool
    let muted: Bool
    @ViewBuilder var trailing: () -> Trailing
    @Environment(ChatStore.self) private var store

    var body: some View {
        let p = store.palette
        HStack(spacing: 8) {
            Icon(icon, size: 22).foregroundStyle(active ? p.textStrong : p.textMuted)
            Text(name)
                .font(.body.weight(active ? .semibold : .medium))
                .foregroundStyle(active ? p.textStrong : (muted ? p.textMuted : p.text))
                .lineLimit(1)
            Spacer(minLength: 6)
            trailing()
        }
        .padding(.horizontal, 10)
        .frame(height: 44)
        .background(active ? p.bgLight : .clear, in: RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
    }
}

/// A tap target for the drawer's rows. Not a Button: a Button keeps hold
/// of a touch while the finger stays on it, and a full-width row never lets
/// go of a sideways swipe, so swiping left on the channel list to go back
/// to the chat never started. A tap lets go after a few points of movement.
/// The label gets whether it's being pressed, to light up.
struct SwipeFriendlyButton<Label: View>: View {
    let action: () -> Void
    @ViewBuilder var label: (_ pressed: Bool) -> Label
    @State private var pressed = false

    var body: some View {
        label(pressed)
            .contentShape(Rectangle())
            .onTapGesture(perform: action)
            .onLongPressGesture(minimumDuration: 60, maximumDistance: 8, perform: {},
                                onPressingChanged: { pressed = $0 })
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default, action)
    }
}

/// A server's options (hold it on the rail, or tap its name): auto-join,
/// your own theme there, or taking it off the list.
struct ServerSheet: View {
    let server: SavedServer
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var confirmRemove = false
    @State private var settings = false

    private var connected: Bool { store.connectedDomain?.lowercased() == server.domain.lowercased() }

    var body: some View {
        let p = store.palette
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: "Server") { dismiss() }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 14) {
                        ServerIcon(name: server.name, domain: server.domain, size: 56, radius: 18)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(server.name).font(.title3.weight(.heavy)).foregroundStyle(p.textStrong)
                            Text(server.domain).font(.caption).foregroundStyle(p.textMuted)
                        }
                    }
                    VStack(alignment: .leading, spacing: 14) {
                        ToggleRow(label: "Auto-join",
                                  isOn: Binding(get: { store.isAutoJoin(server) }, set: { store.setAutoJoin(server, $0) }),
                                  detail: "Join this server by itself when the app opens, at the channel you were last in. One server at a time, like the desktop.")
                        if connected, store.serverAppearance != nil {
                            Rectangle().fill(p.border).frame(height: 1)
                            ToggleRow(label: "Use my own theme",
                                      isOn: Binding(get: { store.useOwnTheme }, set: { store.setUseOwnTheme($0) }),
                                      detail: "This server has its own colours and background. Turn this on to keep yours here.")
                        }
                    }
                    .padding(14)
                    .background(p.bgMid, in: RoundedRectangle(cornerRadius: 12))
                    if connected {
                        if store.canManageServer {
                            Button { settings = true } label: { IconLabel("Server Settings", icon: "settings") }
                                .buttonStyle(.chriscord(.ghost, large: true, fill: true))
                        }
                        // Which version it runs, and whether it's official and current.
                        ServerVersionCard(domain: server.domain)
                    }
                    Button { confirmRemove = true } label: {
                        IconLabel("Remove from my list", icon: "delete")
                    }
                    .buttonStyle(.chriscord(.danger, large: true, fill: true))
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
        }
        .background(p.bgDark)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(p.bgDark)
        .presentationCornerRadius(24)
        .sheet(isPresented: $settings) { ServerSettingsSheet() }
        .chriscordConfirm(isPresented: $confirmRemove, title: "Remove \(server.name)?",
                          message: connected ? "You'll leave it and it comes off this iPhone's list. You can add it again any time."
                                             : "It comes off this iPhone's list. You can add it again any time.",
                          confirm: "Remove server", destructive: true) {
            dismiss()
            store.removeServer(server)
        }
    }
}
