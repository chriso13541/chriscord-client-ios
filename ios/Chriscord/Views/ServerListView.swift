import SwiftUI
import PhotosUI
import Chriscord

enum Route: Hashable {
    case server(String)
    case channel(Board)
}

/// Your saved servers (the desktop's server sidebar). Tap one to join it.
struct ServerListView: View {
    @Environment(ChatStore.self) private var store
    @State private var path: [Route] = []
    @State private var adding = false
    @State private var joiningDomain: String?

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if store.servers.isEmpty {
                    ContentUnavailableView("No servers yet",
                                           systemImage: "server.rack",
                                           description: Text("Add one with its address or an invite link."))
                }
                ForEach(store.servers) { server in
                    Button { join(server) } label: {
                        HStack(spacing: 14) {
                            ServerIcon(name: server.name, domain: server.domain)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(server.name).font(.headline).foregroundStyle(.primary)
                                Text(server.domain).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if joiningDomain == server.domain {
                                ProgressView()
                            } else if store.connectedDomain == server.domain {
                                Circle().fill(.green).frame(width: 9, height: 9)
                            }
                        }
                    }
                    .disabled(joiningDomain != nil)
                    .listRowBackground(store.palette.bgMid)
                    .swipeActions {
                        Button("Remove", role: .destructive) { store.removeServer(server) }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(ThemeBackground(kind: .panel))
            .navigationTitle("Servers")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { AccountMenu() }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { adding = true } label: { Image(systemName: "plus") }
                }
            }
            .refreshable { store.reloadServers() }
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .server: ChannelListView(path: $path)
                case .channel(let board): ChatView(board: board)
                }
            }
            .onChange(of: store.navigateRequest) { _, target in
                guard let target, let domain = store.connectedDomain else { return }
                store.navigateRequest = nil
                path = [.server(domain), .channel(target)]
            }
            .sheet(isPresented: $adding) {
                AddServerSheet { domain in path = [.server(domain)] }
            }
        }
    }

    private func join(_ server: SavedServer) {
        if store.connectedDomain == server.domain, !store.rooms.isEmpty {
            path = [.server(server.domain)]
            return
        }
        joiningDomain = server.domain
        Task {
            defer { joiningDomain = nil }
            do {
                try await store.connect(to: server.domain)
                path = [.server(server.domain)]
            } catch {
                store.notice = "\(server.name): \(error.localizedDescription)"
            }
        }
    }
}

/// A server's icon (like the desktop's server list), or its first letter.
struct ServerIcon: View {
    let name: String
    let domain: String
    @Environment(ChatStore.self) private var store
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                RoundedRectangle(cornerRadius: 14)
                    .fill(AvatarView.color(for: name).gradient)
                    .overlay(Text(String(name.prefix(1)).uppercased()).font(.title3.bold()).foregroundStyle(.white))
            }
        }
        .frame(width: 46, height: 46)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .task(id: domain) { image = await ServerIconCache.shared.icon(for: domain, core: store.core) }
    }
}

/// Server icons, kept on disk so the list shows them straight away (and
/// offline), refreshed from the server in the background.
@MainActor
final class ServerIconCache {
    static let shared = ServerIconCache()
    private var memory: [String: UIImage] = [:]
    private var refreshed: Set<String> = []

    private func file(_ domain: String) -> URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("server-icons", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(ChatStore.safeName(domain))
    }

    func icon(for domain: String, core: Core) async -> UIImage? {
        if memory[domain] == nil, let img = UIImage(contentsOfFile: file(domain).path) {
            memory[domain] = img
        }
        if !refreshed.contains(domain) {
            refreshed.insert(domain)
            let path = file(domain)
            if let data = try? await background({ try core.c.serverIcon(domain) }), let img = UIImage(data: data) {
                memory[domain] = img
                try? data.write(to: path)
            } // no icon, or unreachable right now: keep whatever we had
        }
        return memory[domain]
    }
}

struct AccountMenu: View {
    @Environment(ChatStore.self) private var store
    @State private var confirmForget = false
    @State private var pickingPhoto = false
    @State private var photoItem: PhotosPickerItem?

    var body: some View {
        Menu {
            Section("\(store.username) · \(store.core.c.fingerprint())") {
                Text(store.themeSource)
                Button("Change profile picture", systemImage: "person.crop.circle") { pickingPhoto = true }
                Button("Lock", systemImage: "lock") { store.lock() }
                Button("Remove account from iPhone", systemImage: "trash", role: .destructive) { confirmForget = true }
            }
        } label: {
            AvatarView(username: store.username.isEmpty ? "?" : store.username, size: 30)
        }
        .confirmationDialog("Remove this account from the iPhone?", isPresented: $confirmForget, titleVisibility: .visible) {
            Button("Remove account", role: .destructive) { store.forgetAccount() }
        }
        .photosPicker(isPresented: $pickingPhoto, selection: $photoItem, matching: .images)
        .onChange(of: photoItem) { _, item in
            guard item != nil else { return }
            Task {
                if let img = await loadImage(item) { await store.setProfilePicture(img) }
                photoItem = nil
            }
        }
    }
}

/// Add a server by address (+ join key if it needs one) or by invite link.
struct AddServerSheet: View {
    let onJoined: (String) -> Void
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var joinKey = ""
    @State private var info: ServerInfo?
    @State private var working = false
    @State private var error: String?

    private var invite: InviteLink? { InviteLink.decode(ChriscordParseInvite(address)) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Address or invite link", text: $address)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit { Task { await lookUp() } }
                    if invite == nil {
                        SecureField(info?.requiresKey == false ? "Join key (not needed)" : "Join key", text: $joinKey)
                            .textInputAutocapitalization(.never)
                    }
                } footer: {
                    if let invite {
                        Text("Invite to \(invite.base)." + (invite.signed ? " Signed invites also add you to the signed member list — that part still needs the desktop app." : ""))
                    } else if let info {
                        Text("\(info.name)\(info.description.map { " — \($0)" } ?? "")")
                    } else {
                        Text("e.g. chat.example.com or 192.168.1.20:7070. Ask the owner for the join key, or paste an invite link instead.")
                    }
                }
                if let error { Section { Text(error).foregroundStyle(.red) } }
            }
            .navigationTitle("Add a server")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if working { ProgressView() } else {
                        Button("Join", action: join).disabled(address.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }
            .onChange(of: address) { _, _ in info = nil; error = nil }
        }
    }

    private func lookUp() async {
        guard invite == nil, !address.isEmpty else { return }
        info = await store.serverInfo(address)
    }

    private func join() {
        working = true
        error = nil
        Task {
            do {
                if invite != nil {
                    try await store.join(invite: address.trimmingCharacters(in: .whitespacesAndNewlines))
                } else {
                    try await store.connect(to: address.trimmingCharacters(in: .whitespacesAndNewlines), serverKey: joinKey)
                }
                if let d = store.connectedDomain { onJoined(d) }
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
            working = false
        }
    }
}
