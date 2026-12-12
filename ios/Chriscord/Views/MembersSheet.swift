import SwiftUI

/// A channel's sheet (tap its name, like Discord's): the channel, round
/// Search and Mute buttons, then tabs for its Members and its Pins.
/// Members is like the desktop's member panel: online people grouped under
/// their "shown separately" role (most senior first) or "Online", then
/// everyone offline, with role colours, BOT tags, the owner's crown, status
/// dots and what people are playing. Slides up from the bottom; swipe it
/// down or tap ✕.
struct ChannelSheet: View {
    let board: Board
    /// Search, with in:#this-channel already filled in.
    let onSearch: () -> Void
    /// A pinned message tapped: go to it in the chat.
    let onJump: (Message) -> Void
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var tab = 0
    @State private var allowed: [String]?   // a private channel's members
    @State private var loaded = false
    @State private var profile: ProfileTarget?
    @State private var pins: [Message]?
    @State private var pinsError: String?

    private var p: Palette { store.palette }

    private var everyone: [String] {
        let all = store.members.all.isEmpty ? store.members.online : store.members.all
        guard let allowed else { return all }
        let set = Set(allowed)
        return all.filter { set.contains($0) }
    }

    private func sorted(_ users: [String]) -> [String] {
        users.sorted { store.displayName($0).localizedCaseInsensitiveCompare(store.displayName($1)) == .orderedAscending }
    }

    /// (label, people) sections, the way the desktop builds them.
    private var sections: [(String, [String])] {
        let online = sorted(everyone.filter { store.isOnline($0) })
        let offline = sorted(everyone.filter { !store.isOnline($0) })
        var groups: [HoistRole: [String]] = [:]
        var rest: [String] = []
        for u in online {
            if let r = store.hoistRoles[u] { groups[r, default: []].append(u) } else { rest.append(u) }
        }
        var out: [(String, [String])] = groups.keys.sorted { $0.position > $1.position }.map { ($0.name, groups[$0]!) }
        if !rest.isEmpty || out.isEmpty { out.append(("Online", rest)) }
        out.append(("Offline", offline))
        return out
    }

    var body: some View {
        VStack(spacing: 0) {
            top
            UnderlineTabs(selection: $tab, labels: ["Members", "Pins"])
            ScrollView {
                if tab == 0 { membersList } else { pinsList }
            }
        }
        .background(p.bgDark)
        // Opens about 70% of the way up (more of the list at once); drag up
        // for the full screen.
        .presentationDetents([.fraction(0.7), .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(p.bgDark)
        .presentationCornerRadius(24)
        .sheet(item: $profile) { ProfileSheet(username: $0.id) }
        .task(id: board.id) {
            allowed = await store.channelMembers(board)
            loaded = true
        }
        .task(id: "\(board.id)|\(store.pinsVersion)|\(tab)") {
            if tab == 1 { await loadPins() }
        }
    }

    // MARK: Top

    /// The channel's name, then Search and Mute.
    private var top: some View {
        let muted = store.mentionsMuted
        return VStack(spacing: 16) {
            HStack(spacing: 4) {
                Icon(board.isPrivate ? "lock" : "tag", size: 26).foregroundStyle(p.textMuted)
                Text(board.name)
                    .font(.title2.weight(.heavy))
                    .foregroundStyle(p.textStrong)
                    .lineLimit(1)
            }
            .padding(.horizontal, 56) // clear of the ✕
            HStack(spacing: 28) {
                RoundAction(icon: "search", label: "Search", action: onSearch)
                RoundAction(icon: muted ? "notifications_off" : "notifications",
                            label: muted ? "Unmute" : "Mute",
                            tint: muted ? Color.ccRed : nil) { store.toggleMentionMute() }
                    .accessibilityHint("Mention alerts on this server")
            }
        }
        .padding(.top, 24)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity)
        .overlay(alignment: .topTrailing) {
            CircleButton(icon: "close", label: "Close", size: 32) { dismiss() }
                .padding(.top, 14)
                .padding(.trailing, 14)
        }
    }

    // MARK: Members

    private var membersList: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            if !loaded {
                Spinner(size: 26).frame(maxWidth: .infinity).padding(.top, 30)
            }
            ForEach(Array(sections.enumerated()), id: \.offset) { i, section in
                Text("\(section.0) — \(section.1.count)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(p.textMuted)
                    .padding(.horizontal, 18)
                    .padding(.top, i == 0 ? 14 : 22)
                    .padding(.bottom, 6)
                if section.1.isEmpty {
                    Text(section.0 == "Offline" ? "—" : "Nobody online")
                        .font(.footnote)
                        .foregroundStyle(p.textMuted)
                        .padding(.horizontal, 18)
                } else {
                    // Discord's: each group in one rounded card.
                    VStack(spacing: 0) {
                        ForEach(section.1, id: \.self) { user in
                            Button { profile = ProfileTarget(id: user) } label: { MemberRow(user: user) }
                                .buttonStyle(RowPressStyle(highlight: p.bgLight))
                                .transition(.opacity)
                        }
                    }
                    .padding(.vertical, 4)
                    .background(p.bgMid, in: RoundedRectangle(cornerRadius: 14))
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .padding(.horizontal, 12)
                }
            }
        }
        .padding(.bottom, 20)
        .animation(.easeInOut(duration: 0.2), value: store.members.online)
    }

    // MARK: Pins

    private func loadPins() async {
        do {
            let list = try await store.pinnedMessages(board)
            withAnimation(.easeOut(duration: 0.2)) { pins = list }
            pinsError = nil
        } catch {
            pinsError = error.localizedDescription
        }
    }

    @ViewBuilder private var pinsList: some View {
        if let pinsError, pins == nil {
            ErrorBox(pinsError).padding(16)
        } else if let pins {
            if pins.isEmpty {
                EmptyState(icon: "keep", title: "No pinned messages yet",
                           text: "Long-press a message and pick Pin Message to keep it here.")
            } else {
                LazyVStack(spacing: 10) {
                    ForEach(pins) { m in
                        Button { onJump(m) } label: { PinCard(message: m) }
                            .buttonStyle(ChromePressStyle())
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 14)
            }
        } else {
            Spinner(size: 26).frame(maxWidth: .infinity).padding(.top, 30)
        }
    }
}

/// A round button with its name under it (Discord's channel sheet).
private struct RoundAction: View {
    let icon: String
    let label: String
    var tint: Color? = nil
    let action: () -> Void
    @Environment(ChatStore.self) private var store

    var body: some View {
        let p = store.palette
        Button(action: action) {
            VStack(spacing: 8) {
                Icon(icon, size: 26)
                    .foregroundStyle(tint ?? p.text)
                    .frame(width: 58, height: 58)
                    .background(p.bgMid, in: Circle())
                    .overlay(Circle().strokeBorder(p.border, lineWidth: 1))
                Text(label)
                    .font(.footnote)
                    .foregroundStyle(p.textMuted)
            }
        }
        .buttonStyle(ChromePressStyle())
    }
}

/// Tabs as words with an accent bar under the chosen one (Discord's).
private struct UnderlineTabs: View {
    @Binding var selection: Int
    let labels: [String]
    @Environment(ChatStore.self) private var store
    @Namespace private var ns

    var body: some View {
        let p = store.palette
        VStack(spacing: 0) {
            HStack(spacing: 22) {
                ForEach(labels.indices, id: \.self) { i in
                    let on = i == selection
                    Button {
                        UISelectionFeedbackGenerator().selectionChanged()
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { selection = i }
                    } label: {
                        VStack(spacing: 8) {
                            Text(labels[i])
                                .font(.body.weight(.semibold))
                                .foregroundStyle(on ? p.accent : p.textMuted)
                            ZStack {
                                Capsule().fill(.clear).frame(height: 3)
                                if on {
                                    Capsule().fill(p.accent).frame(height: 3)
                                        .matchedGeometryEffect(id: "bar", in: ns)
                                }
                            }
                        }
                        .fixedSize()
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
                Spacer()
            }
            .padding(.horizontal, 18)
            Rectangle().fill(p.border).frame(height: 1)
        }
    }
}

/// A pinned message: who, when, and what it said (tap to go to it).
private struct PinCard: View {
    let message: Message
    @Environment(ChatStore.self) private var store

    var body: some View {
        let p = store.palette
        let m = message
        HStack(alignment: .top, spacing: 10) {
            AvatarView(username: m.username, size: 34)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(store.displayName(m.username))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(store.nameColors[m.username] ?? p.textStrong)
                        .lineLimit(1)
                    Text(m.date.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption)
                        .foregroundStyle(p.textMuted)
                }
                let text = ContentPart.plain(m.content)
                if !text.isEmpty {
                    Text(text)
                        .font(.subheadline)
                        .foregroundStyle(p.text)
                        .lineLimit(6)
                        .multilineTextAlignment(.leading)
                }
                ForEach(m.attachments, id: \.self) { a in
                    IconLabel(a.name, icon: a.isImage ? "image" : a.isVideo ? "movie" : "attach_file", size: 15, spacing: 5)
                        .font(.caption)
                        .foregroundStyle(p.textMuted)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(p.bgMid, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(p.border, lineWidth: 1))
    }
}

private struct MemberRow: View {
    let user: String
    @Environment(ChatStore.self) private var store

    var body: some View {
        let p = store.palette
        let online = store.isOnline(user)
        HStack(spacing: 14) {
            AvatarView(username: user, size: 40)
                .opacity(online ? 1 : 0.5)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 8) {
                    Text(store.displayName(user))
                        .font(.body.weight(.medium))
                        .foregroundStyle(store.nameColors[user] ?? (online ? p.textStrong : p.textMuted))
                        .opacity(online ? 1 : 0.6)
                        .lineLimit(1)
                    if store.members.bots?.contains(user) == true { BotBadge() }
                    if user == store.members.owner {
                        Icon("crown", size: 17)
                            .foregroundStyle(Color(hex: "#f0b232"))
                            .accessibilityLabel("Server owner")
                    }
                }
                // Their custom status, else what they're playing (the desktop's order).
                if online, let cs = store.members.custom?[user], !cs.isEmpty {
                    CustomStatusLine(status: cs).font(.caption).foregroundStyle(p.textMuted)
                } else if online, let game = store.members.activities?[user]?.name, !game.isEmpty {
                    (Text("Playing ") + Text(game).bold())
                        .font(.caption).foregroundStyle(p.textMuted).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            StatusDot(status: store.status(user))
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 7)
        .contentShape(Rectangle())
    }
}

/// A custom status: its emoji (a server's own too), then its text.
struct CustomStatusLine: View {
    let status: MembersInfo.CustomStatus
    var emojiSize: CGFloat = 14
    var body: some View {
        HStack(spacing: 4) {
            if let e = status.emoji, !e.isEmpty { ReactionGlyph(emoji: e, size: emojiSize) }
            if let t = status.text, !t.isEmpty { Text(t).lineLimit(1) }
        }
    }
}

/// The desktop's status badges: a green dot online, a green phone online
/// on mobile only, a yellow moon away, a red dot do-not-disturb, grey
/// offline.
struct StatusDot: View {
    let status: String
    var size: CGFloat = 13
    var body: some View {
        shape
            .frame(width: size, height: size)
            .accessibilityElement()
            .accessibilityLabel(label)
    }
    @ViewBuilder private var shape: some View {
        switch status {
        // A little bigger than the dot, so the phone reads as one; the
        // frame stays the dot's size so rows don't move.
        case "mobile": PhoneGlyph().fill(color, style: FillStyle(eoFill: true))
            .frame(width: size * 1.45, height: size * 1.45)
        case "idle": Circle().subtracting(MoonBite()).fill(color)
        default: Circle().fill(color)
        }
    }
    private var color: Color {
        switch status {
        case "online", "mobile": return Color(hex: "#43b581")
        case "idle": return Color(hex: "#faa61a")
        case "dnd": return Color(hex: "#f04747")
        default: return Color(hex: "#80848e")
        }
    }
    private var label: String {
        switch status {
        case "dnd": return "Do not disturb"
        case "mobile": return "Online on mobile"
        case "idle": return "Away"
        default: return status.capitalized
        }
    }
}

/// The moon's missing part: the desktop's st-idle (a circle with a
/// smaller one, up and to the left, taken out of it).
private struct MoonBite: Shape {
    func path(in r: CGRect) -> Path {
        let d = r.width * 0.75
        return Path(ellipseIn: CGRect(x: r.minX - d * 0.12, y: r.minY - d * 0.12, width: d, height: d))
    }
}

/// A phone: Material Symbols' "smartphone" (filled; the desktop's
/// st-mobile), its screen cut out. Drawn from the icon's own path, in its
/// 960-unit box.
private struct PhoneGlyph: Shape {
    func path(in r: CGRect) -> Path {
        let k = min(r.width, r.height) / 960
        let x0 = r.midX - 480 * k, y0 = r.midY - 480 * k
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x0 + x * k, y: y0 + (y + 960) * k) }
        var p = Path()
        // M280-40q-33 0-56.5-23.5T200-120v-720q0-33 23.5-56.5T280-920h400
        // q33 0 56.5 23.5T760-840v720q0 33-23.5 56.5T680-40H280Z
        p.move(to: pt(280, -40))
        p.addQuadCurve(to: pt(223.5, -63.5), control: pt(247, -40))
        p.addQuadCurve(to: pt(200, -120), control: pt(200, -87))
        p.addLine(to: pt(200, -840))
        p.addQuadCurve(to: pt(223.5, -896.5), control: pt(200, -873))
        p.addQuadCurve(to: pt(280, -920), control: pt(247, -920))
        p.addLine(to: pt(680, -920))
        p.addQuadCurve(to: pt(736.5, -896.5), control: pt(713, -920))
        p.addQuadCurve(to: pt(760, -840), control: pt(760, -873))
        p.addLine(to: pt(760, -120))
        p.addQuadCurve(to: pt(736.5, -63.5), control: pt(760, -87))
        p.addQuadCurve(to: pt(680, -40), control: pt(713, -40))
        p.closeSubpath()
        // m0-200h400v-480H280v480Z — the screen
        p.addRect(CGRect(origin: pt(280, -720), size: CGSize(width: 400 * k, height: 480 * k)))
        return p
    }
}

struct BotBadge: View {
    @Environment(ChatStore.self) private var store
    var body: some View {
        Text("BOT")
            .font(.system(size: 11, weight: .heavy))
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(store.palette.accent.opacity(0.85), in: RoundedRectangle(cornerRadius: 5))
    }
}
