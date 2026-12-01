import SwiftUI

/// The channel's members, like the desktop's member panel: online people
/// grouped under their "shown separately" role (most senior first) or
/// "Online", then everyone offline. Role colours, BOT tags, the owner's
/// crown, status dots and what people are playing. Slides up from the
/// bottom; swipe it down or tap ✕.
struct MembersSheet: View {
    let board: Board
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var allowed: [String]?   // a private channel's members
    @State private var loaded = false
    @State private var profile: ProfileTarget?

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
            SheetHeader(title: board.isPrivate ? "Members of #\(board.name)" : "Members",
                        subtitle: "\(everyone.filter { store.isOnline($0) }.count) online · \(everyone.count) total") { dismiss() }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(sections.enumerated()), id: \.offset) { i, section in
                        Text("\(section.0.uppercased()) — \(section.1.count)")
                            .font(.footnote.weight(.bold))
                            .tracking(0.6)
                            .foregroundStyle(p.textMuted)
                            .padding(.horizontal, 18)
                            .padding(.top, i == 0 ? 6 : 22)
                            .padding(.bottom, 6)
                        if section.1.isEmpty {
                            Text(section.0 == "Offline" ? "—" : "Nobody online")
                                .font(.footnote)
                                .foregroundStyle(p.textMuted)
                                .padding(.horizontal, 18)
                        }
                        ForEach(section.1, id: \.self) { user in
                            Button { profile = ProfileTarget(id: user) } label: { MemberRow(user: user) }
                                .buttonStyle(RowPressStyle(highlight: p.bgLight))
                                .transition(.opacity)
                        }
                    }
                }
                .padding(.bottom, 20)
                .animation(.easeInOut(duration: 0.2), value: store.members.online)
            }
            .overlay { if !loaded { ProgressView() } }
        }
        .background(p.bgDark)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(p.bgDark)
        .presentationCornerRadius(24)
        .sheet(item: $profile) { ProfileSheet(username: $0.id) }
        .task(id: board.id) {
            allowed = await store.channelMembers(board)
            loaded = true
        }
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
                        Image(systemName: "crown.fill")
                            .font(.system(size: 13))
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

/// The desktop's status colours.
struct StatusDot: View {
    let status: String
    var size: CGFloat = 13
    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .accessibilityLabel(label)
    }
    private var color: Color {
        switch status {
        case "online": return Color(hex: "#43b581")
        case "idle": return Color(hex: "#faa61a")
        case "dnd": return Color(hex: "#f04747")
        default: return Color(hex: "#80848e")
        }
    }
    private var label: String {
        switch status {
        case "dnd": return "Do not disturb"
        default: return status.capitalized
        }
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
