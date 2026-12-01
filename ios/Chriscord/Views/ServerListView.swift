import SwiftUI
import PhotosUI
import Chriscord

enum Route: Hashable {
    case server(String)
    case channel(Board)
}

/// Your saved servers (the desktop's server list). Tap one to join it;
/// long-press to remove it.
struct ServerListView: View {
    @Environment(ChatStore.self) private var store
    @State private var path: [Route] = []
    @State private var adding = false
    @State private var account = false
    @State private var joiningDomain: String?
    @State private var removing: SavedServer?

    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
                ScreenHeader(title: "Servers") {
                    Button { account = true } label: {
                        AvatarView(username: store.username.isEmpty ? "?" : store.username, size: 36)
                            .overlay(Circle().strokeBorder(store.palette.border, lineWidth: 1))
                    }
                    .buttonStyle(ChromePressStyle())
                    .accessibilityLabel("Your account")
                } trailing: {
                    CircleButton(icon: "add", label: "Add a server") { adding = true }
                }
                ScrollView {
                    LazyVStack(spacing: 8) {
                        if store.servers.isEmpty {
                            EmptyState(icon: "dns", title: "No servers yet",
                                       text: "Add one with its address or an invite link.")
                        }
                        ForEach(store.servers) { server in
                            ServerRow(server: server,
                                      joining: joiningDomain == server.domain,
                                      connected: store.connectedDomain == server.domain,
                                      open: { if joiningDomain == nil { join(server) } },
                                      remove: { removing = server })
                        }
                        // The desktop's dashed "Add a server" button.
                        Button { adding = true } label: {
                            IconLabel("Add a server", icon: "add", size: 20)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(store.palette.textMuted)
                                .frame(maxWidth: .infinity)
                                .frame(height: 54)
                                .overlay(RoundedRectangle(cornerRadius: 12)
                                    .strokeBorder(store.palette.border, style: StrokeStyle(lineWidth: 2, dash: [6, 4])))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(ChromePressStyle())
                        .padding(.top, 4)
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 24)
                }
            }
            .background(ThemeBackground(kind: .panel))
            .toolbar(.hidden, for: .navigationBar)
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
            .sheet(isPresented: $account) { AccountSheet() }
            .chriscordConfirm(isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                              title: "Remove \(removing?.name ?? "this server")?",
                              message: "It comes off this iPhone’s list. You can add it again any time.",
                              confirm: "Remove server", destructive: true) {
                if let s = removing { store.removeServer(s) }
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

/// One saved server: its icon, name and address, and whether you're on it.
private struct ServerRow: View {
    let server: SavedServer
    let joining: Bool
    let connected: Bool
    let open: () -> Void
    let remove: () -> Void
    @Environment(ChatStore.self) private var store
    @State private var pressing = false

    var body: some View {
        let p = store.palette
        HStack(spacing: 14) {
            ServerIcon(name: server.name, domain: server.domain)
            VStack(alignment: .leading, spacing: 2) {
                Text(server.name).font(.headline).foregroundStyle(p.textStrong).lineLimit(1)
                Text(server.domain).font(.caption).foregroundStyle(p.textMuted).lineLimit(1)
            }
            Spacer(minLength: 8)
            if joining {
                Spinner(size: 20)
            } else if connected {
                StatusDot(status: "online", size: 10)
            }
            Icon("chevron_right", size: 20).foregroundStyle(p.textMuted)
        }
        .padding(12)
        .background(pressing ? p.bgLight : p.bgMid.opacity(store.appearance.image == nil ? 1 : 0.88),
                    in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(connected ? p.accent.opacity(0.5) : p.border, lineWidth: 1))
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .scaleEffect(pressing ? 0.98 : 1)
        .animation(.spring(response: 0.25, dampingFraction: 0.75), value: pressing)
        // Tap to open; hold to remove (one or the other, never both).
        .onTapGesture(perform: open)
        .onLongPressGesture(minimumDuration: 0.45) {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            remove()
        } onPressingChanged: { pressing = $0 }
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Long-press to remove")
        .accessibilityAction(named: "Remove") { remove() }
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

/// Your account (tap your picture on the server list): who you are, your
/// key, and changing your picture, locking, or removing the account.
struct AccountSheet: View {
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var confirmForget = false
    @State private var pickingPhoto = false
    @State private var photoItem: PhotosPickerItem?

    var body: some View {
        let p = store.palette
        VStack(spacing: 0) {
            SheetHeader(title: "Account") { dismiss() }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 14) {
                        AvatarView(username: store.username.isEmpty ? "?" : store.username, size: 64, animated: true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(store.username).font(.title3.weight(.heavy)).foregroundStyle(p.textStrong)
                            Text("Key \(store.core.c.fingerprint())")
                                .font(.caption.monospaced())
                                .foregroundStyle(p.textMuted)
                        }
                    }
                    Text(store.themeSource).font(.footnote).foregroundStyle(p.textMuted)
                    VStack(spacing: 0) {
                        row("Change profile picture", icon: "account_circle") { pickingPhoto = true }
                        divider
                        row("Lock", icon: "lock") { dismiss(); store.lock() }
                        divider
                        row("Remove account from iPhone", icon: "delete", danger: true) { confirmForget = true }
                    }
                    .background(p.bgMid, in: RoundedRectangle(cornerRadius: 12))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
        }
        .background(p.bgDark)
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
        .presentationBackground(p.bgDark)
        .presentationCornerRadius(24)
        .photosPicker(isPresented: $pickingPhoto, selection: $photoItem, matching: .images)
        .onChange(of: photoItem) { _, item in
            guard item != nil else { return }
            Task {
                if let img = await loadImage(item) { await store.setProfilePicture(img) }
                photoItem = nil
            }
        }
        .chriscordConfirm(isPresented: $confirmForget, title: "Remove this account from the iPhone?",
                          message: "Your account stays on your computer. You can sign in or import it again.",
                          confirm: "Remove account", destructive: true) {
            dismiss()
            store.forgetAccount()
        }
    }

    private var divider: some View {
        Rectangle().fill(store.palette.border).frame(height: 1).padding(.leading, 50)
    }

    private func row(_ title: String, icon: String, danger: Bool = false, action: @escaping () -> Void) -> some View {
        let red = Color.ccRed
        return Button(action: action) {
            HStack(spacing: 14) {
                Icon(icon, size: 22).foregroundStyle(danger ? red : store.palette.accent).frame(width: 22)
                Text(title).foregroundStyle(danger ? red : store.palette.text)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowPressStyle(highlight: store.palette.bgLight))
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
        let p = store.palette
        VStack(spacing: 0) {
            SheetHeader(title: "Add a server") { dismiss() }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    InputField(label: "Address or invite link", text: $address,
                               placeholder: "chat.example.com", keyboard: .URL) { Task { await lookUp() } }
                    if invite == nil {
                        InputField(label: info?.requiresKey == false ? "Join key (not needed)" : "Join key",
                                   text: $joinKey, placeholder: "From the server’s owner", secure: true,
                                   submitLabel: .go, onSubmit: join)
                    }
                    if let invite {
                        FieldNote("Invite to \(invite.base)." + (invite.signed ? " Signed invites also add you to the signed member list. That part still needs the desktop app." : ""))
                    } else if let info {
                        HStack(spacing: 10) {
                            Icon("dns", size: 20).foregroundStyle(p.accent)
                            Text("\(info.name)\(info.description.map { " · \($0)" } ?? "")")
                                .font(.subheadline)
                                .foregroundStyle(p.text)
                        }
                    } else {
                        FieldNote("For example chat.example.com or 192.168.1.20:7070. Ask the owner for the join key, or paste an invite link instead.")
                    }
                    if let error { ErrorBox(error) }
                    Button(action: join) { WorkingLabel(text: "Join", icon: "login", working: working) }
                        .buttonStyle(.chriscord(.primary, large: true, fill: true))
                        .disabled(address.trimmingCharacters(in: .whitespaces).isEmpty || working)
                        .padding(.top, 4)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
        }
        .background(p.bgDark)
        .presentationBackground(p.bgDark)
        .presentationCornerRadius(24)
        .interactiveDismissDisabled(working)
        .onChange(of: address) { _, _ in info = nil; error = nil }
    }

    private func lookUp() async {
        guard invite == nil, !address.isEmpty else { return }
        info = await store.serverInfo(address)
    }

    private func join() {
        guard !working, !address.trimmingCharacters(in: .whitespaces).isEmpty else { return }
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
                withAnimation { self.error = error.localizedDescription }
            }
            working = false
        }
    }
}
