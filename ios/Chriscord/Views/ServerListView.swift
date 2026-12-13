import SwiftUI
import PhotosUI
import Chriscord

/// Your servers down the left of the drawer (Discord's rail): your
/// picture (your account) at the top, then each server's icon, then + to
/// add one. Tap a server to join it; hold one for its options (auto-join,
/// remove).
struct ServerRail: View {
    let onAccount: () -> Void
    let onAdd: () -> Void
    let onPick: (SavedServer) -> Void
    let onOptions: (SavedServer) -> Void
    @Environment(ChatStore.self) private var store

    var body: some View {
        let p = store.palette
        ScrollView(showsIndicators: false) {
            VStack(spacing: 10) {
                Button(action: onAccount) {
                    AvatarView(username: store.username.isEmpty ? "?" : store.username, size: 48)
                        .overlay(Circle().strokeBorder(p.border, lineWidth: 1))
                }
                .buttonStyle(ChromePressStyle())
                .accessibilityLabel("Your account")
                Capsule().fill(p.border).frame(width: 32, height: 2).padding(.vertical, 2)
                ForEach(store.servers) { server in
                    RailItem(server: server,
                             selected: store.connectedDomain?.lowercased() == server.domain.lowercased(),
                             open: { onPick(server) },
                             hold: { onOptions(server) })
                }
                Button(action: onAdd) {
                    Icon("add", size: 26)
                        .foregroundStyle(Color.ccGreen)
                        .frame(width: 48, height: 48)
                        .background(p.bgMid, in: Circle())
                }
                .buttonStyle(ChromePressStyle())
                .accessibilityLabel("Add a server")
            }
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
        }
        .frame(width: 72)
        .background(p.bgDarkest)
    }
}

/// One server on the rail: its icon (a circle, squarer when you're in it),
/// a pill at the edge for the one you're in, and a bolt if it auto-joins.
private struct RailItem: View {
    let server: SavedServer
    let selected: Bool
    let open: () -> Void
    let hold: () -> Void
    @Environment(ChatStore.self) private var store
    @State private var pressing = false

    var body: some View {
        ZStack(alignment: .leading) {
            Capsule()
                .fill(store.palette.textStrong)
                .frame(width: 5, height: selected ? 40 : 0)
                .offset(x: -14)
            ServerIcon(name: server.name, domain: server.domain, size: 48, radius: selected ? 16 : 24)
                .overlay {
                    if store.joiningDomain?.lowercased() == server.domain.lowercased() {
                        Color.black.opacity(0.5).clipShape(Circle())
                        Spinner(size: 20, color: .white)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    // Your call's on this server (shown when you're
                    // looking at another one).
                    if store.call.away != nil, store.call.callDomain?.lowercased() == server.domain.lowercased() {
                        Icon("volume_up", size: 12)
                            .foregroundStyle(.white)
                            .frame(width: 18, height: 18)
                            .background(Color.ccGreen, in: Circle())
                            .overlay(Circle().strokeBorder(store.palette.bgDarkest, lineWidth: 2))
                            .offset(x: 3, y: -3)
                            .accessibilityLabel("Your call")
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if store.isAutoJoin(server) {
                        Icon("bolt", size: 12)
                            .foregroundStyle(.white)
                            .frame(width: 18, height: 18)
                            .background(store.palette.accent, in: Circle())
                            .overlay(Circle().strokeBorder(store.palette.bgDarkest, lineWidth: 2))
                            .offset(x: 3, y: 3)
                    }
                }
        }
        .frame(width: 48, height: 48)
        .scaleEffect(pressing ? 0.92 : 1)
        .animation(.spring(response: 0.3, dampingFraction: 0.75), value: selected)
        .animation(.spring(response: 0.25, dampingFraction: 0.7), value: pressing)
        .contentShape(Rectangle())
        .onTapGesture(perform: open)
        .onLongPressGesture(minimumDuration: 0.45) {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            hold()
        } onPressingChanged: { pressing = $0 }
        .accessibilityElement()
        .accessibilityLabel(server.name)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(named: "Options") { hold() }
    }
}

/// A server's icon (like the desktop's server list), or its first letter.
struct ServerIcon: View {
    let name: String
    let domain: String
    var size: CGFloat = 46
    var radius: CGFloat = 14
    @Environment(ChatStore.self) private var store
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Rectangle()
                    .fill(store.palette.bgMid)
                    .overlay(Text(initials).font(.system(size: size * 0.34, weight: .bold)).foregroundStyle(store.palette.textStrong))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        // (Again when the server says its look changed: a new icon.)
        .task(id: "\(domain)#\(store.serverIconVersion)") { image = await ServerIconCache.shared.icon(for: domain, core: store.core) }
    }

    /// Like Discord's: the first letters of the first few words.
    private var initials: String {
        let words = name.split(whereSeparator: { $0 == " " || $0 == "-" || $0 == "_" })
        let letters = words.prefix(4).compactMap(\.first).map(String.init).joined()
        return letters.isEmpty ? "?" : letters
    }
}

/// Server icons, kept on disk so the list shows them straight away (and
/// offline), refreshed from the server in the background.
@MainActor
final class ServerIconCache {
    static let shared = ServerIconCache()
    private var memory: [String: UIImage] = [:]
    /// When each server was last asked whether its icon changed.
    private var checkedAt: [String: Date] = [:]
    /// The icon_updated_at of the icon on disk, per server (kept across launches).
    private var versions: [String: Int64] = (UserDefaults.standard.dictionary(forKey: "serverIconVersions") as? [String: Int64]) ?? [:]
    /// How long an icon goes unchecked while the app's open (ChatStore
    /// also re-checks every server this often, and on coming back to the app).
    static let recheckAfter: TimeInterval = 10 * 60

    private func file(_ domain: String) -> URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("server-icons", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(ChatStore.safeName(domain))
    }

    /// The server changed its look: ask it again next time.
    func expire(_ domain: String) { checkedAt[domain] = nil }
    /// Every server: ask each again next time (the ones you aren't on can't
    /// say when their look changes).
    func expireAll() { checkedAt.removeAll() }

    func icon(for domain: String, core: Core) async -> UIImage? {
        if memory[domain] == nil, let img = UIImage(contentsOfFile: file(domain).path) {
            memory[domain] = img
        }
        if checkedAt[domain].map({ Date().timeIntervalSince($0) > Self.recheckAfter }) ?? true {
            checkedAt[domain] = Date()
            await refresh(domain, core: core)
        }
        return memory[domain]
    }

    /// Asks the server which icon it has (its /api/info, which is small),
    /// and downloads it only if that's not the one on disk.
    private func refresh(_ domain: String, core: Core) async {
        let path = file(domain)
        let json = try? await background { try goCall { core.c.serverInfo(domain, error: $0) } }
        guard let json, let info = ServerInfo.decode(json) else { return } // unreachable: keep what we had
        if let at = info.iconUpdatedAt {
            if at == 0 { // it has none (any more)
                memory[domain] = nil
                try? FileManager.default.removeItem(at: path)
                setVersion(domain, nil)
                return
            }
            if at == versions[domain], memory[domain] != nil { return } // the one we have
            if let data = try? await background({ try core.c.serverIcon(domain) }), let img = UIImage(data: data) {
                memory[domain] = img
                try? data.write(to: path)
                setVersion(domain, at)
            }
        } else if let data = try? await background({ try core.c.serverIcon(domain) }), let img = UIImage(data: data) {
            // An older server that doesn't say: fetched each time, as before.
            memory[domain] = img
            try? data.write(to: path)
        }
    }

    private func setVersion(_ domain: String, _ at: Int64?) {
        versions[domain] = at
        UserDefaults.standard.set(versions, forKey: "serverIconVersions")
    }
}

/// Your account (tap your picture on the server list): who you are, your
/// key, changing your picture, locking, or removing the account — and the
/// app's Settings, a page listing its sections (Voice & Video, Storage &
/// Data), each a page of its own.
struct AccountSheet: View {
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var confirmForget = false
    @State private var pickingPhoto = false
    @State private var photoItem: PhotosPickerItem?
    @State private var page: Page = .account
    @State private var detent: PresentationDetent = .medium

    enum Page { case account, settings, voice, storage }

    var body: some View {
        let p = store.palette
        VStack(spacing: 0) {
            switch page {
            case .account:
                SheetHeader(title: "Account") { dismiss() }
                accountPage.transition(.move(edge: .leading).combined(with: .opacity))
            case .settings:
                settingsHeader("Settings", back: .account, label: "Back to Account")
                settingsPage.transition(.move(edge: .trailing).combined(with: .opacity))
            case .voice:
                settingsHeader("Voice & Video", back: .settings, label: "Back to Settings")
                ScrollView {
                    VoiceSettingsPage()
                        .padding(.horizontal, 16)
                        .padding(.bottom, 24)
                }
                .transition(.move(edge: .trailing).combined(with: .opacity))
            case .storage:
                settingsHeader("Storage & Data", back: .settings, label: "Back to Settings")
                ScrollView {
                    StorageSettingsPage()
                        .padding(.horizontal, 16)
                        .padding(.bottom, 24)
                }
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .background(p.bgDark)
        .presentationDetents([.medium, .large], selection: $detent)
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

    private func open(_ to: Page) {
        withAnimation(.easeOut(duration: 0.22)) { page = to }
        if to != .account { detent = .large }
    }

    /// A settings page's header: back a page, its title, close.
    private func settingsHeader(_ title: String, back: Page, label: String) -> some View {
        let p = store.palette
        return HStack(spacing: 8) {
            Button { open(back) } label: {
                Icon("arrow_back", size: 22).foregroundStyle(p.textMuted).frame(width: 32, height: 32)
            }
            .buttonStyle(ChromePressStyle())
            .accessibilityLabel(label)
            Text(title).font(.headline).foregroundStyle(p.textStrong)
            Spacer()
            CircleButton(icon: "close", label: "Close", size: 32) { dismiss() }
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
        .padding(.bottom, 10)
    }

    private var accountPage: some View {
        let p = store.palette
        return ScrollView {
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
                    Text("SETTINGS")
                        .font(.caption.weight(.heavy))
                        .foregroundStyle(p.textMuted)
                        .padding(.top, 4)
                    VStack(spacing: 0) {
                        row("Settings", icon: "settings", chevron: true) { open(.settings) }
                    }
                    .background(p.bgMid, in: RoundedRectangle(cornerRadius: 12))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    Text("ACCOUNT")
                        .font(.caption.weight(.heavy))
                        .foregroundStyle(p.textMuted)
                        .padding(.top, 4)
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

    /// Settings: its sections, each a page.
    private var settingsPage: some View {
        let p = store.palette
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(spacing: 0) {
                    row("Voice & Video", icon: "graphic_eq", chevron: true,
                        detail: "Microphone, noise suppression, output volume") { open(.voice) }
                    divider
                    row("Storage & Data", icon: "database", chevron: true,
                        detail: storageDetail) { open(.storage) }
                }
                .background(p.bgMid, in: RoundedRectangle(cornerRadius: 12))
                .clipShape(RoundedRectangle(cornerRadius: 12))
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
        }
        .task { await store.refreshCacheUsage() }
    }

    /// Storage & Data's row: what's kept now.
    private var storageDetail: String {
        let used = ByteCountFormatter.string(fromByteCount: store.data.historyBytes, countStyle: .file)
        return "Kept message history · \(used) used · what loads on mobile data"
    }

    private var divider: some View {
        Rectangle().fill(store.palette.border).frame(height: 1).padding(.leading, 50)
    }

    private func row(_ title: String, icon: String, danger: Bool = false, chevron: Bool = false,
                     detail: String? = nil, action: @escaping () -> Void) -> some View {
        let red = Color.ccRed
        return Button(action: action) {
            HStack(spacing: 14) {
                Icon(icon, size: 22).foregroundStyle(danger ? red : store.palette.accent).frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(danger ? red : store.palette.text)
                    if let detail {
                        Text(detail).font(.caption).foregroundStyle(store.palette.textMuted)
                            .multilineTextAlignment(.leading)
                    }
                }
                Spacer()
                if chevron { Icon("chevron_right", size: 18).foregroundStyle(store.palette.textMuted) }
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
