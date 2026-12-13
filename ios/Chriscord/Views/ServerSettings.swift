import PhotosUI
import SwiftUI

// ServerSettings.swift — the desktop's server version check and Server
// Settings, on the phone. Both live in the server sheet (tap the server's
// name at the top of the channel list).
//
// Server Settings is for members whose roles have Manage Server (name,
// description, icon, banner, join messages) or Manage Channels (create,
// edit and delete categories and channels, and who can see private ones).
// The server checks every change itself (chriscord-server manage.rs).

// MARK: - Server version

/// What the server says it runs, checked against the official history
/// built into the app: up to date, behind, out of date, or not an official
/// build. No network: the list comes with the app (scripts/server-commits.sh).
struct ServerVersionCard: View {
    let domain: String
    @Environment(ChatStore.self) private var store
    @Environment(\.openURL) private var openURL
    @State private var loaded = false
    @State private var build: ServerBuild?
    @State private var check: ServerBuildCheck?
    @State private var checkError: String?
    @State private var checking = false

    static let officialRepo = "https://github.com/chriso13541/chriscord-server"

    var body: some View {
        let p = store.palette
        VStack(alignment: .leading, spacing: 8) {
            FieldLabel("Server version")
            if !loaded {
                Spinner(size: 20)
            } else if let build, build.name == "chriscord-server" {
                if build.commit.isEmpty {
                    row("info", p.textMuted, "chriscord-server \(build.version)", "Built without its git commit, so it can't be checked.")
                } else {
                    status(build)
                    HStack(spacing: 4) {
                        Text("chriscord-server \(build.version) ·")
                        Button("commit \(String(build.commit.prefix(7)))") {
                            if let url = URL(string: commitRepo(build) + "/commit/" + build.commit) { openURL(url) }
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(p.accent)
                        if let day = Self.day(build.commitDate) { Text("· \(day)") }
                    }
                    .font(.caption)
                    .foregroundStyle(p.textMuted)
                    .padding(.leading, 30)
                    Text("What the server reports about itself, checked against the official history this app came with.")
                        .font(.caption2)
                        .foregroundStyle(p.textMuted)
                        .padding(.leading, 30)
                }
            } else {
                row("info", p.textMuted, "Version unknown",
                    "This server doesn't say which version it runs — it's either older than version checks or not chriscord-server.")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(p.bgMid, in: RoundedRectangle(cornerRadius: 12))
        .task(id: domain) { await load() }
    }

    @ViewBuilder private func status(_ b: ServerBuild) -> some View {
        let p = store.palette
        let mod = b.modified ? " Built with changes on top of that commit, so it isn't exactly the official code." : ""
        if checking || (check == nil && checkError == nil) {
            row("progress_activity", p.textMuted, "Checking…", nil)
        } else if let checkError {
            row("error", p.textMuted, "Couldn't check the version", checkError)
        } else if let c = check {
            switch c.status {
            case "newer":
                row("info", p.textMuted, "Newer than this app knows",
                    "Its commit is newer than the latest official one this app knows about. Update the app to check it.")
            case "unofficial":
                row("gpp_maybe", Color.ccYellow, "Not an official build",
                    "Its commit isn't part of the official chriscord-server history — it may be a fork or someone's own changes.")
            case "current":
                row(b.modified ? "gpp_maybe" : "verified_user", b.modified ? Color.ccYellow : Color.ccGreen,
                    b.modified ? "Official, modified" : "Official · up to date",
                    b.modified ? mod.trimmingCharacters(in: .whitespaces) : "Running the latest version.")
            case "behind":
                row("update", b.modified ? Color.ccYellow : Color.ccGreen, "Official · \(Self.plural(c.behind, "update")) behind",
                    "The latest is \(Self.ago(c.daysBehind)) newer.\(mod)")
            default:
                row("warning", Color.ccYellow, "Out of date",
                    "Official, but \(Self.plural(c.behind, "update")) and \(Self.ago(c.daysBehind)) behind the latest. Ask the owner to update it.\(mod)")
            }
        }
    }

    private func row(_ icon: String, _ tint: Color, _ title: String, _ sub: String?) -> some View {
        let p = store.palette
        return HStack(alignment: .top, spacing: 8) {
            Icon(icon, size: 20).foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.bold)).foregroundStyle(p.textStrong)
                if let sub {
                    Text(sub).font(.caption).foregroundStyle(p.textMuted).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    /// Link the commit where it can actually be found.
    private func commitRepo(_ b: ServerBuild) -> String {
        if let c = check, c.status != "unofficial" { return Self.officialRepo }
        if b.repository.hasPrefix("https://github.com/"), b.repository.split(separator: "/").count == 4 { return b.repository }
        return Self.officialRepo
    }

    private func load() async {
        let info = await store.serverInfo(domain)
        build = info?.build
        loaded = true
        if let b = build, b.name == "chriscord-server", !b.commit.isEmpty { await runCheck(b) }
    }

    private func runCheck(_ b: ServerBuild) async {
        checking = true
        checkError = nil
        do { check = try await store.checkServerBuild(b.commit, date: b.commitDate) }
        catch { checkError = error.localizedDescription }
        checking = false
    }

    static func day(_ iso: String) -> String? {
        let f = ISO8601DateFormatter()
        guard let d = f.date(from: iso) else { return nil }
        return d.formatted(date: .abbreviated, time: .omitted)
    }
    static func plural(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }
    static func ago(_ days: Int) -> String {
        days < 1 ? "less than a day" : days < 14 ? plural(days, "day") : days < 60 ? plural(Int((Double(days) / 7).rounded()), "week") : plural(Int((Double(days) / 30).rounded()), "month")
    }
}

// MARK: - Server Settings

/// What GET /api/manage/channels answers.
struct ManageChannels: Codable {
    struct Channel: Codable, Identifiable, Hashable {
        var id: String
        var name: String
        var isPrivate: Bool
        var roleIDs: [String]
        enum CodingKeys: String, CodingKey { case id, name; case isPrivate = "private", roleIDs = "role_ids" }
    }
    struct Category: Codable, Identifiable, Hashable {
        var id: String
        var name: String
        var roomType: String
        var isPrivate: Bool
        var roleIDs: [String]
        var hiddenChannels: Int
        var channels: [Channel]
        var isVoice: Bool { roomType == "voice" }
        enum CodingKeys: String, CodingKey {
            case id, name, channels
            case isPrivate = "private", roomType = "room_type", roleIDs = "role_ids", hiddenChannels = "hidden_channels"
        }
    }
    struct Role: Codable, Identifiable, Hashable {
        var id: String
        var name: String
        var color: String
    }
    var categories: [Category]
    var roles: [Role]
    var seesAll: Bool
    var myRoleIDs: [String]
    enum CodingKeys: String, CodingKey {
        case categories, roles
        case seesAll = "sees_all", myRoleIDs = "my_role_ids"
    }
}

struct ServerSettingsSheet: View {
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var tab = 0

    private var tabs: [(String, Int)] {
        var t: [(String, Int)] = []
        if store.can(Perm.manageServer) { t.append(("Overview", 0)) }
        if store.can(Perm.manageChannels) { t.append(("Channels", 1)) }
        return t
    }

    var body: some View {
        let p = store.palette
        VStack(spacing: 0) {
            SheetHeader(title: "Server Settings", subtitle: store.serverName(store.connectedDomain)) { dismiss() }
            if tabs.count > 1 {
                HStack(spacing: 6) {
                    ForEach(tabs, id: \.1) { t in
                        Button { tab = t.1 } label: {
                            Text(t.0)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(tab == t.1 ? p.textStrong : p.textMuted)
                                .padding(.vertical, 8)
                                .frame(maxWidth: .infinity)
                                .background(tab == t.1 ? p.bgLight : .clear, in: RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(4)
                .background(p.bgMid, in: RoundedRectangle(cornerRadius: 10))
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }
            if tab == 0 && store.can(Perm.manageServer) {
                OverviewSettings()
            } else {
                ChannelSettings()
            }
        }
        .background(p.bgDark)
        .presentationDetents([.large])
        .presentationBackground(p.bgDark)
        .presentationCornerRadius(24)
        .onAppear { if !store.can(Perm.manageServer) { tab = 1 } }
    }
}

// MARK: Overview

private struct OverviewSettings: View {
    @Environment(ChatStore.self) private var store
    @State private var loaded = false
    @State private var loadError: String?
    @State private var name = ""
    @State private var description = ""
    @State private var joinChannel = ""
    @State private var original = ("", "", "")
    @State private var hasIcon = false
    @State private var hasBanner = false
    @State private var maxName = 64
    @State private var maxDescription = 300
    @State private var saving = false
    @State private var saved = false
    @State private var error: String?
    @State private var iconItem: PhotosPickerItem?
    @State private var bannerItem: PhotosPickerItem?
    @State private var uploading: String?

    private var dirty: Bool { (name, description, joinChannel) != original }
    private var textChannels: [(id: String, label: String)] {
        store.rooms.filter { !$0.isVoice }.flatMap { r in r.boards.map { (id: $0.id, label: "#\($0.name) — \(r.name)") } }
    }

    var body: some View {
        let p = store.palette
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let loadError {
                    ErrorBox(loadError)
                } else if !loaded {
                    Spinner(size: 28).frame(maxWidth: .infinity).padding(.top, 40)
                } else {
                    images
                    InputField(label: "Server name", text: $name, submitLabel: .done)
                        .onChange(of: name) { _, v in if v.count > maxName { name = String(v.prefix(maxName)) } }
                    VStack(alignment: .leading, spacing: 6) {
                        FieldLabel("Description")
                        TextEditor(text: $description)
                            .scrollContentBackground(.hidden)
                            .foregroundStyle(p.textStrong)
                            .frame(minHeight: 100)
                            .padding(8)
                            .background(p.bgDarkest, in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(p.border, lineWidth: 1))
                            .onChange(of: description) { _, v in if v.count > maxDescription { description = String(v.prefix(maxDescription)) } }
                        Text("\(description.count) / \(maxDescription)")
                            .font(.caption2).foregroundStyle(p.textMuted)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        FieldLabel("\u{201C}Joined the server\u{201D} messages")
                        Menu {
                            Picker("", selection: $joinChannel) {
                                Text("First text channel (default)").tag("")
                                Text("Off").tag("off")
                                ForEach(textChannels, id: \.id) { c in Text(c.label).tag(c.id) }
                            }
                        } label: {
                            HStack {
                                Text(joinLabel).foregroundStyle(p.textStrong).lineLimit(1)
                                Spacer()
                                Icon("expand_more", size: 18).foregroundStyle(p.textMuted)
                            }
                            .padding(.horizontal, 12)
                            .frame(height: 46)
                            .background(p.bgDarkest, in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(p.border, lineWidth: 1))
                        }
                        FieldNote("Where \u{201C}name joined the server.\u{201D} appears when someone joins for the first time.")
                    }
                    if let error { ErrorBox(error) }
                    HStack(spacing: 8) {
                        if saved && !dirty {
                            IconLabel("Saved", icon: "check", size: 16).font(.subheadline).foregroundStyle(Color.ccGreen)
                        }
                        Spacer()
                        Button("Reset") { (name, description, joinChannel) = original; error = nil }
                            .buttonStyle(.chriscord(.ghost))
                            .disabled(!dirty || saving)
                        Button { Task { await save() } } label: { WorkingLabel(text: "Save changes", working: saving) }
                            .buttonStyle(.chriscord(.primary))
                            .disabled(!dirty || saving || name.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
        .task { await load() }
        .onChange(of: iconItem) { _, item in if let item { Task { await upload("icon", item) } } }
        .onChange(of: bannerItem) { _, item in if let item { Task { await upload("banner", item) } } }
    }

    private var joinLabel: String {
        switch joinChannel {
        case "": return "First text channel (default)"
        case "off": return "Off"
        default: return textChannels.first { $0.id == joinChannel }?.label ?? "A channel you can't see"
        }
    }

    private var images: some View {
        let p = store.palette
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 8) {
                    FieldLabel("Icon")
                    ServerIcon(name: name.isEmpty ? "?" : name, domain: store.connectedDomain ?? "", size: 72, radius: 36)
                    imageButtons(kind: "icon", item: $iconItem, has: hasIcon)
                }
                VStack(alignment: .leading, spacing: 8) {
                    FieldLabel("Banner")
                    Color.clear
                        .frame(maxWidth: .infinity)
                        .frame(height: 72)
                        .overlay {
                            if let banner = store.serverBanner {
                                Image(uiImage: banner).resizable().scaledToFill()
                            } else {
                                Text("No banner").font(.caption).foregroundStyle(p.textMuted)
                            }
                        }
                        .background(p.bgMid)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    imageButtons(kind: "banner", item: $bannerItem, has: hasBanner)
                }
            }
            FieldNote("Pictures are cropped to fit from the middle; animated GIFs are kept as they are. To frame one exactly, use the admin panel.")
        }
    }

    private func imageButtons(kind: String, item: Binding<PhotosPickerItem?>, has: Bool) -> some View {
        HStack(spacing: 6) {
            PhotosPicker(selection: item, matching: .images) {
                if uploading == kind { Spinner(size: 16) } else { Text("Change") }
            }
            .buttonStyle(.chriscord(.ghost))
            .disabled(uploading != nil)
            if has {
                Button("Remove") { Task { await remove(kind) } }
                    .buttonStyle(.chriscord(.link))
                    .disabled(uploading != nil)
            }
        }
    }

    private func load() async {
        do {
            let d = try await store.manage("GET", "/api/manage/server")
            name = d["name"] as? String ?? ""
            description = d["description"] as? String ?? ""
            joinChannel = d["join_channel"] as? String ?? ""
            original = (name, description, joinChannel)
            hasIcon = ((d["icon_updated_at"] as? Double) ?? 0) > 0
            hasBanner = ((d["banner_updated_at"] as? Double) ?? 0) > 0
            maxName = (d["max_name_chars"] as? Double).map(Int.init) ?? 64
            maxDescription = (d["max_description_chars"] as? Double).map(Int.init) ?? 300
            loaded = true
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func save() async {
        saving = true
        error = nil
        var body: [String: Any] = [:]
        let v = (name.trimmingCharacters(in: .whitespacesAndNewlines), description.trimmingCharacters(in: .whitespacesAndNewlines), joinChannel)
        if v.0 != original.0 { body["name"] = v.0 }
        if v.1 != original.1 { body["description"] = v.1 }
        if v.2 != original.2 { body["join_channel"] = v.2 }
        do {
            _ = try await store.manage("PUT", "/api/manage/server", body)
            (name, description, joinChannel) = v
            original = v
            saved = true
        } catch {
            self.error = error.localizedDescription
        }
        saving = false
    }

    private func upload(_ kind: String, _ item: PhotosPickerItem) async {
        uploading = kind
        defer {
            uploading = nil
            if kind == "icon" { iconItem = nil } else { bannerItem = nil }
        }
        guard let raw = try? await item.loadTransferable(type: Data.self) else {
            error = "Couldn't read that picture"
            return
        }
        let data: Data?
        if raw.starts(with: Array("GIF8".utf8)) {
            data = raw // animated: kept as it is (cropping keeps one frame)
        } else if let img = UIImage(data: raw) {
            let size = kind == "icon" ? CGSize(width: 256, height: 256) : CGSize(width: 990, height: 420)
            let out = coverCropped(img, to: size)
            data = kind == "icon" ? out.pngData() : out.jpegData(compressionQuality: 0.9)
        } else {
            data = nil
        }
        guard let data else {
            error = "Couldn't read that picture"
            return
        }
        do {
            try await store.manageUploadImage(kind, data)
            if kind == "icon" { hasIcon = true } else { hasBanner = true }
            store.notice = kind == "icon" ? "Server icon updated" : "Server banner updated"
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func remove(_ kind: String) async {
        uploading = kind
        defer { uploading = nil }
        do {
            try await store.manageRemoveImage(kind)
            if kind == "icon" { hasIcon = false } else { hasBanner = false }
            store.notice = kind == "icon" ? "Server icon removed" : "Server banner removed"
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// A still picture cropped from the middle to fill `size` (in pixels).
func coverCropped(_ img: UIImage, to size: CGSize) -> UIImage {
    let format = UIGraphicsImageRendererFormat.default()
    format.scale = 1
    return UIGraphicsImageRenderer(size: size, format: format).image { _ in
        let s = max(size.width / img.size.width, size.height / img.size.height)
        let w = img.size.width * s, h = img.size.height * s
        img.draw(in: CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h))
    }
}

// MARK: Channels

private struct ChannelSettings: View {
    @Environment(ChatStore.self) private var store
    @State private var data: ManageChannels?
    @State private var loadError: String?
    @State private var editing: EditTarget?
    @State private var deleting: DeleteTarget?
    @State private var confirmDelete = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let loadError {
                    ErrorBox(loadError)
                } else if let data {
                    HStack {
                        FieldNote("Changes show up for everyone straight away.")
                        Spacer()
                        Button { editing = EditTarget(kind: .newCategory) } label: { IconLabel("Category", icon: "add", size: 16) }
                            .buttonStyle(.chriscord(.primary))
                    }
                    if data.categories.isEmpty {
                        EmptyState(icon: "tag", title: "No categories yet", text: "Create one to add channels.")
                    }
                    ForEach(data.categories) { cat in category(cat) }
                } else {
                    Spinner(size: 28).frame(maxWidth: .infinity).padding(.top, 40)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 24)
        }
        .task { await load() }
        .onChange(of: store.rooms) { _, _ in Task { await load() } } // someone else changed something
        .sheet(item: $editing) { t in
            ChannelEditor(target: t, data: data) { Task { await load() } }
        }
        .chriscordConfirm(isPresented: $confirmDelete, title: deleting?.title ?? "", message: deleting?.message,
                          confirm: "Delete", destructive: true) {
            if let d = deleting { Task { await delete(d) } }
        }
    }

    private func category(_ cat: ManageChannels.Category) -> some View {
        let p = store.palette
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Icon(cat.isVoice ? "volume_up" : "tag", size: 16).foregroundStyle(p.textMuted)
                Text(cat.name).font(.subheadline.weight(.bold)).foregroundStyle(p.textStrong).lineLimit(1)
                if cat.isPrivate { Icon("lock", size: 14).foregroundStyle(Color.ccYellow) }
                Spacer(minLength: 4)
                Menu {
                    Button { editing = EditTarget(kind: .newChannel, category: cat) } label: { Label("Create Channel", systemImage: "plus") }
                    Button { editing = EditTarget(kind: .editCategory, category: cat) } label: { Label("Edit Category", systemImage: "pencil") }
                    Button(role: .destructive) { askDelete(.init(category: cat, channel: nil)) } label: { Label("Delete Category", systemImage: "trash") }
                } label: {
                    Icon("more_horiz", size: 20).foregroundStyle(p.textMuted).frame(width: 36, height: 30).contentShape(Rectangle())
                }
            }
            .padding(.leading, 12)
            .padding(.vertical, 6)
            .background(p.bgMid)
            ForEach(cat.channels) { ch in
                Rectangle().fill(p.border).frame(height: 1)
                HStack(spacing: 6) {
                    if cat.isVoice { Icon("volume_up", size: 15).foregroundStyle(p.textMuted) } else { Text("#").foregroundStyle(p.textMuted) }
                    Text(ch.name).foregroundStyle(p.text).lineLimit(1)
                    if ch.isPrivate { Icon("lock", size: 14).foregroundStyle(Color.ccYellow) }
                    Spacer(minLength: 4)
                    Button { editing = EditTarget(kind: .editChannel, category: cat, channel: ch) } label: {
                        Icon("edit", size: 18).foregroundStyle(p.textMuted).frame(width: 34, height: 30).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Button { askDelete(.init(category: cat, channel: ch)) } label: {
                        Icon("delete", size: 18).foregroundStyle(p.textMuted).frame(width: 34, height: 30).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .font(.subheadline)
                .padding(.leading, 24)
                .padding(.vertical, 4)
            }
            if cat.channels.isEmpty || cat.hiddenChannels > 0 {
                Rectangle().fill(p.border).frame(height: 1)
                Text(cat.channels.isEmpty && cat.hiddenChannels == 0 ? "No channels yet"
                     : "+ \(ServerVersionCard.plural(cat.hiddenChannels, "channel")) you can't see")
                    .font(.caption).foregroundStyle(p.textMuted)
                    .padding(.leading, 24).padding(.vertical, 8)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(p.border, lineWidth: 1))
    }

    private func askDelete(_ d: DeleteTarget) {
        if d.channel == nil && d.category.hiddenChannels > 0 {
            store.notice = "This category has channels you can't see, so you can't delete it"
            return
        }
        deleting = d
        confirmDelete = true
    }

    private func load() async {
        do {
            let d = try await store.manage("GET", "/api/manage/channels")
            let json = try JSONSerialization.data(withJSONObject: d)
            data = try JSONDecoder().decode(ManageChannels.self, from: json)
            loadError = nil
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func delete(_ d: DeleteTarget) async {
        let path = d.channel.map { "/api/manage/boards/" + $0.id } ?? "/api/manage/rooms/" + d.category.id
        do {
            _ = try await store.manage("DELETE", path)
            await load()
        } catch {
            store.notice = error.localizedDescription
        }
    }
}

private struct DeleteTarget {
    var category: ManageChannels.Category
    var channel: ManageChannels.Channel?
    var title: String {
        if let channel { return "Delete \(category.isVoice ? "" : "#")\(channel.name)?" }
        return "Delete \(category.name)?"
    }
    var message: String {
        if channel != nil { return "This deletes the channel and every message in it. It can't be undone." }
        let n = category.channels.count
        return (n > 0 ? "This deletes the category, its \(ServerVersionCard.plural(n, "channel")) and every message in them."
                      : "This deletes the category.") + " It can't be undone."
    }
}

private struct EditTarget: Identifiable {
    enum Kind { case newCategory, editCategory, newChannel, editChannel }
    var kind: Kind
    var category: ManageChannels.Category? = nil
    var channel: ManageChannels.Channel? = nil
    var id: String { "\(kind)-\(category?.id ?? "")-\(channel?.id ?? "")" }
}

/// Create or edit a category or channel: its name, (for a new category)
/// text or voice, and who can see it.
private struct ChannelEditor: View {
    let target: EditTarget
    let data: ManageChannels?
    let done: () -> Void
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var voice = false
    @State private var isPrivate = false
    @State private var roles: Set<String> = []
    @State private var working = false
    @State private var error: String?

    private var isCategory: Bool { target.kind == .newCategory || target.kind == .editCategory }
    private var title: String {
        switch target.kind {
        case .newCategory: return "Create Category"
        case .editCategory: return "Edit Category"
        case .newChannel: return target.category?.isVoice == true ? "Create Voice Channel" : "Create Text Channel"
        case .editChannel: return "Edit Channel"
        }
    }

    var body: some View {
        let p = store.palette
        FormSheet(title: title, working: working) {
            InputField(label: "Name", text: $name, placeholder: isCategory ? "" : (target.category?.isVoice == true ? "General" : "general"),
                       submitLabel: .done)
                .onChange(of: name) { _, v in if v.count > 64 { name = String(v.prefix(64)) } }
            if target.kind == .newCategory {
                VStack(alignment: .leading, spacing: 6) {
                    FieldLabel("Type")
                    HStack(spacing: 8) {
                        typeButton("Text", icon: "tag", on: !voice) { voice = false }
                        typeButton("Voice", icon: "volume_up", on: voice) { voice = true }
                    }
                    FieldNote("Every channel in a category is the same type as it.")
                }
            } else if let cat = target.category, !isCategory {
                FieldNote("In \(cat.name)\(cat.isPrivate ? " (private: its channels also need access to the category)" : "")")
            }
            ToggleRow(label: "Private", isOn: $isPrivate, detail: "Only some roles can see it.")
                .onChange(of: isPrivate) { _, on in
                    // Starting private: your own roles, so you keep seeing it.
                    if on, roles.isEmpty, let data, !data.seesAll { roles = Set(data.myRoleIDs) }
                }
            if isPrivate, let data {
                VStack(alignment: .leading, spacing: 0) {
                    if data.roles.isEmpty {
                        FieldNote("This server has no roles yet. The owner makes them in the admin panel.").padding(12)
                    }
                    ForEach(data.roles) { r in
                        Button {
                            if roles.contains(r.id) { roles.remove(r.id) } else { roles.insert(r.id) }
                        } label: {
                            HStack(spacing: 10) {
                                Group {
                                    if roles.contains(r.id) { Icon("check_circle", size: 20).foregroundStyle(p.accent) }
                                    else { Circle().strokeBorder(p.textMuted, lineWidth: 1.5).frame(width: 18, height: 18).frame(width: 20, height: 20) }
                                }
                                Circle().fill(r.color.isEmpty ? p.textMuted : Color(hex: r.color)).frame(width: 10, height: 10)
                                Text(r.name).foregroundStyle(p.text)
                                if data.myRoleIDs.contains(r.id) {
                                    Text("yours").font(.caption2).foregroundStyle(p.textMuted)
                                        .padding(.horizontal, 6).padding(.vertical, 1)
                                        .background(p.bgMid, in: Capsule())
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .background(p.bgDarkest, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(p.border, lineWidth: 1))
                FieldNote(data.seesAll ? "Administrators and the owner always see everything."
                                       : "Include one of your own roles, or you won't be able to see it yourself.")
            }
            if let error { ErrorBox(error) }
            Button { Task { await save() } } label: {
                WorkingLabel(text: target.kind == .newCategory || target.kind == .newChannel ? "Create" : "Save", working: working)
            }
            .buttonStyle(.chriscord(.primary, large: true, fill: true))
            .disabled(working || name.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .presentationDetents([.medium, .large])
        .onAppear {
            switch target.kind {
            case .editCategory:
                name = target.category?.name ?? ""
                isPrivate = target.category?.isPrivate ?? false
                roles = Set(target.category?.roleIDs ?? [])
            case .editChannel:
                name = target.channel?.name ?? ""
                isPrivate = target.channel?.isPrivate ?? false
                roles = Set(target.channel?.roleIDs ?? [])
            default: break
            }
        }
    }

    private func typeButton(_ label: String, icon: String, on: Bool, _ action: @escaping () -> Void) -> some View {
        let p = store.palette
        return Button(action: action) {
            IconLabel(label, icon: icon, size: 18)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(on ? p.textStrong : p.textMuted)
                .padding(.horizontal, 14).padding(.vertical, 9)
                .frame(maxWidth: .infinity)
                .background(on ? p.bgLight : p.bgDarkest, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(on ? p.accent : p.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private func save() async {
        working = true
        error = nil
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let roleIDs = isPrivate ? Array(roles) : []
        do {
            switch target.kind {
            case .newCategory:
                _ = try await store.manage("POST", "/api/manage/rooms",
                                           ["name": n, "room_type": voice ? "voice" : "text", "private": isPrivate, "role_ids": roleIDs])
            case .newChannel:
                guard let cat = target.category else { break }
                _ = try await store.manage("POST", "/api/manage/boards",
                                           ["room_id": cat.id, "name": n, "private": isPrivate, "role_ids": roleIDs])
            case .editCategory, .editChannel:
                var old: (id: String, name: String, priv: Bool, roles: [String])?
                if target.kind == .editCategory, let c = target.category { old = (c.id, c.name, c.isPrivate, c.roleIDs) }
                if target.kind == .editChannel, let c = target.channel { old = (c.id, c.name, c.isPrivate, c.roleIDs) }
                guard let old else { break }
                var body: [String: Any] = [:]
                if n != old.name { body["name"] = n }
                if isPrivate != old.priv || Set(roleIDs) != Set(old.roles) {
                    body["private"] = isPrivate
                    body["role_ids"] = roleIDs
                }
                if !body.isEmpty {
                    let kind = target.kind == .editCategory ? "rooms" : "boards"
                    _ = try await store.manage("PATCH", "/api/manage/\(kind)/\(old.id)", body)
                }
            }
            done()
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
        working = false
    }
}
