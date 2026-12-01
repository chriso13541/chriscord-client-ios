import SwiftUI

/// One server's rooms (categories) and channels.
struct ChannelListView: View {
    @Binding var path: [Route]
    @Environment(ChatStore.self) private var store

    private var serverName: String {
        store.servers.first { $0.domain == store.connectedDomain }?.name ?? "Server"
    }

    var body: some View {
        List {
            if let banner = store.serverBanner {
                Image(uiImage: banner)
                    .resizable()
                    .scaledToFill()
                    .frame(height: 150)
                    .frame(maxWidth: .infinity)
                    .clipped()
                    .overlay(alignment: .bottomLeading) {
                        Text(serverName)
                            .font(.title2.bold())
                            .foregroundStyle(.white)
                            .shadow(radius: 6)
                            .padding(14)
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }
            if store.rooms.isEmpty {
                ContentUnavailableView("No channels you can see", systemImage: "number")
            }
            ForEach(store.rooms) { room in
                Section {
                    ForEach(room.boards) { board in
                        if room.isVoice {
                            Label(board.name, systemImage: "speaker.wave.2")
                                .foregroundStyle(.secondary)
                                .badge(Text("soon"))
                        } else {
                            Button {
                                path.append(.channel(board))
                            } label: {
                                Label {
                                    Text(board.name).foregroundStyle(.primary)
                                } icon: {
                                    Image(systemName: board.isPrivate ? "lock" : "number")
                                }
                            }
                        }
                    }
                    .listRowBackground(store.palette.bgMid)
                } header: {
                    Text(room.name.uppercased())
                        .font(.caption.weight(.bold))
                        .foregroundStyle(store.palette.textMuted)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(ThemeBackground(kind: .panel))
        .toolbar {
            if store.serverAppearance != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Toggle("Use my own theme", isOn: Binding(get: { store.useOwnTheme }, set: { store.setUseOwnTheme($0) }))
                    } label: {
                        Image(systemName: "paintpalette")
                    }
                }
            }
        }
        .navigationTitle(serverName)
        .navigationBarTitleDisplayMode(store.serverBanner == nil ? .automatic : .inline)
        .refreshable { try? await store.loadRooms() }
        .overlay {
            if store.connecting { ProgressView() }
        }
    }
}
