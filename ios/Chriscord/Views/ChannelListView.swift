import SwiftUI

/// One server's rooms (categories) and channels, like the desktop's
/// sidebar: the banner, then each category's channels.
struct ChannelListView: View {
    @Binding var path: [Route]
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var theming = false

    private var serverName: String {
        store.servers.first { $0.domain == store.connectedDomain }?.name ?? "Server"
    }

    var body: some View {
        let p = store.palette
        VStack(spacing: 0) {
            ScreenHeader(title: serverName, subtitle: store.connectedDomain) {
                CircleButton(icon: "arrow_back", label: "Back") { dismiss() }
            } trailing: {
                if store.serverAppearance != nil {
                    CircleButton(icon: "palette", label: "Theme") { theming = true }
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if let banner = store.serverBanner {
                        Image(uiImage: banner)
                            .resizable()
                            .scaledToFill()
                            .frame(height: 140)
                            .frame(maxWidth: .infinity)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .padding(.horizontal, 12)
                            .padding(.bottom, 6)
                    }
                    if store.rooms.isEmpty, !store.connecting {
                        EmptyState(icon: "tag", title: "No channels you can see")
                    }
                    ForEach(store.rooms) { room in
                        RoomSection(room: room) { path.append(.channel($0)) }
                    }
                }
                .padding(.bottom, 24)
            }
            .overlay {
                if store.connecting { Spinner(size: 28) }
            }
        }
        .background(ThemeBackground(kind: .panel))
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $theming) { ThemeSheet() }
        .tint(p.accent)
    }
}

/// A category: its name (tap to fold it, like the desktop), then its channels.
private struct RoomSection: View {
    let room: Room
    let open: (Board) -> Void
    @Environment(ChatStore.self) private var store
    @State private var folded = false

    var body: some View {
        let p = store.palette
        VStack(alignment: .leading, spacing: 1) {
            Button {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { folded.toggle() }
            } label: {
                HStack(spacing: 4) {
                    Icon("expand_more", size: 16)
                        .rotationEffect(.degrees(folded ? -90 : 0))
                    Text(room.name.uppercased())
                        .font(.caption.weight(.heavy))
                        .tracking(0.5)
                        .lineLimit(1)
                    Spacer()
                }
                .foregroundStyle(p.textMuted)
                .padding(.horizontal, 12)
                .padding(.top, 18)
                .padding(.bottom, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if !folded {
                ForEach(room.boards) { board in
                    if room.isVoice {
                        ChannelRow(icon: "volume_up", name: board.name, muted: true) {
                            Text("SOON")
                                .font(.system(size: 10, weight: .heavy))
                                .foregroundStyle(p.textMuted)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(p.bgLight, in: Capsule())
                        }
                        .padding(.horizontal, 8)
                    } else {
                        Button { open(board) } label: {
                            ChannelRow(icon: board.isPrivate ? "lock" : "tag", name: board.name, muted: false) { EmptyView() }
                        }
                        .buttonStyle(ChannelPressStyle())
                        .padding(.horizontal, 8)
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }
}

/// A channel in the list: its icon (#, a lock, a speaker) and name.
private struct ChannelRow<Trailing: View>: View {
    let icon: String
    let name: String
    let muted: Bool
    @ViewBuilder var trailing: () -> Trailing
    @Environment(ChatStore.self) private var store

    var body: some View {
        let p = store.palette
        HStack(spacing: 8) {
            Icon(icon, size: 22).foregroundStyle(p.textMuted)
            Text(name)
                .font(.body.weight(.medium))
                .foregroundStyle(muted ? p.textMuted : p.text)
                .lineLimit(1)
            Spacer(minLength: 6)
            trailing()
        }
        .padding(.horizontal, 10)
        .frame(height: 44)
        .contentShape(Rectangle())
    }
}

/// A channel row lights up while pressed (the desktop's hover).
private struct ChannelPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        PressBody(configuration: configuration)
    }
    private struct PressBody: View {
        let configuration: Configuration
        @Environment(ChatStore.self) private var store
        var body: some View {
            configuration.label
                .background(configuration.isPressed ? store.palette.bgLight : .clear,
                            in: RoundedRectangle(cornerRadius: 8))
                .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
        }
    }
}

/// Whether to see the server's theme or your own here.
private struct ThemeSheet: View {
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let p = store.palette
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: "Theme") { dismiss() }
            VStack(alignment: .leading, spacing: 12) {
                ToggleRow(label: "Use my own theme",
                          isOn: Binding(get: { store.useOwnTheme }, set: { store.setUseOwnTheme($0) }),
                          detail: "This server has its own colours and background. Turn this on to keep yours here.")
                    .padding(14)
                    .background(p.bgMid, in: RoundedRectangle(cornerRadius: 12))
                FieldNote(store.themeSource)
            }
            .padding(.horizontal, 16)
            Spacer(minLength: 0)
        }
        .background(p.bgDark)
        .presentationDetents([.height(260)])
        .presentationDragIndicator(.visible)
        .presentationBackground(p.bgDark)
        .presentationCornerRadius(24)
    }
}
