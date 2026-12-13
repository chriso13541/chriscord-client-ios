import AudioToolbox
import SwiftUI

// Mentions.swift — @mentions, as on the desktop.
//
//   - Typing "@" and the start of a name in the message box suggests
//     members (by username or the name shown for them, online first);
//     tapping one puts "@username " in.
//   - "@username" in a message, for someone on this server, shows as a
//     chip with the name shown for them; tapping it opens their profile.
//   - A message that mentions you (or replies to you) is tinted.
//   - A new one plays the mention sound and buzzes (unless mentions are
//     muted on this server), and one in another channel badges it with a
//     red @ count and says where (ChatStore.noteMention).
//
// Messages say "@username" as typed: the server never sees them (they're
// end-to-end encrypted), so mentions are matched here against the member
// list, longest name first, like the desktop (usernames can have spaces).

extension ChatStore {
    /// Everyone an @mention can name here: the members, and whoever wrote
    /// what's loaded (imported people too).
    var mentionableUsers: [String] {
        var seen = Set<String>()
        var out: [String] = []
        for u in members.all + members.online + [username] + messages.map(\.username) where !u.isEmpty {
            if seen.insert(u).inserted { out.append(u) }
        }
        return out
    }

    /// Who "@q" could mean, for the suggestions over the message box: by
    /// username or shown name; names starting with it first, then who's
    /// online, then alphabetical. Not you.
    func mentionMatches(_ q: String) -> [String] {
        let q = q.lowercased()
        let hay = { (u: String) in [u.lowercased(), self.displayName(u).lowercased()] }
        let starts = { (u: String) in q.isEmpty || hay(u).contains { $0.hasPrefix(q) } }
        let found = mentionableUsers.filter { $0 != username && (q.isEmpty || hay($0).contains { $0.contains(q) }) }
        let sorted = found.sorted { a, b in
            let sa = starts(a), sb = starts(b)
            if sa != sb { return sa }
            let oa = isOnline(a), ob = isOnline(b)
            if oa != ob { return oa }
            return displayName(a).localizedCaseInsensitiveCompare(displayName(b)) == .orderedAscending
        }
        return Array(sorted.prefix(8))
    }

    /// A message's text with each @mention of someone here made a chip:
    /// the name shown for them, highlighted (yellow if it's you), and a
    /// link that opens their profile (MentionLink). Not inside a link.
    func styleMentions(_ text: AttributedString) -> AttributedString {
        let plain = String(text.characters)
        guard plain.contains("@") else { return text } // most messages: nothing to do
        let users = mentionableUsers
        guard let re = MentionIndex.regex(for: users) else { return text }
        let ns = plain as NSString
        let matches = re.matches(in: plain, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var byLower: [String: String] = [:]
        for u in users where byLower[u.lowercased()] == nil { byLower[u.lowercased()] = u }

        // Built anew from slices of the original (its indices stay good).
        var out = AttributedString()
        var cursor = text.startIndex
        for m in matches {
            let name = m.range(at: 2)
            let whole = NSRange(location: name.location - 1, length: name.length + 1) // "@name"
            guard let sr = Range(whole, in: plain), let ar = Range(sr, in: text),
                  ar.lowerBound >= cursor,
                  !text[ar].runs.contains(where: { $0.link != nil }) else { continue }
            let typed = ns.substring(with: name)
            let user = byLower[typed.lowercased()] ?? typed
            var chip = AttributedString("@" + displayName(user))
            chip.mergeAttributes(text[ar].runs.first?.attributes ?? AttributeContainer()) // bold, italic… around it
            chip.foregroundColor = palette.accent
            chip.backgroundColor = (user == username ? Color.ccYellow : palette.accent).opacity(0.22)
            chip.inlinePresentationIntent = .stronglyEmphasized
            chip.link = MentionLink.url(for: user)
            out.append(text[cursor..<ar.lowerBound])
            out.append(chip)
            cursor = ar.upperBound
        }
        out.append(text[cursor..<text.endIndex])
        return out
    }
}

/// The pattern that finds @mentions, made again only when who's here changes.
@MainActor
enum MentionIndex {
    private static var key = ""
    private static var re: NSRegularExpression?

    static func regex(for names: [String]) -> NSRegularExpression? {
        let sorted = names.sorted { $0.count > $1.count } // "@Sam Smith" before "@Sam"
        let k = sorted.joined(separator: "\n")
        if k != key {
            key = k
            re = sorted.isEmpty ? nil : try? NSRegularExpression(
                pattern: "(^|[^\\w@])@(" + sorted.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|") + ")(?![\\w])",
                options: [.caseInsensitive])
        }
        return re
    }
}

/// A mention chip's link: chriscord-mention:<username>, opened by the
/// message's text (MessageContentView) as that person's profile.
enum MentionLink {
    static let scheme = "chriscord-mention"

    static func url(for user: String) -> URL? {
        guard let enc = user.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return nil }
        return URL(string: scheme + ":" + enc)
    }

    static func user(from url: URL) -> String? {
        guard url.scheme == scheme else { return nil }
        return String(url.absoluteString.dropFirst(scheme.count + 1)).removingPercentEncoding
    }
}

/// The desktop's mention.wav, outside a call (in one, it's mixed into the
/// call's sound instead: VoiceEngine). A system sound: it follows the
/// ringer volume and the silent switch, and doesn't stop your music.
@MainActor
enum MentionSound {
    private static var id: SystemSoundID = 0

    static func play() {
        if id == 0, let url = Bundle.main.url(forResource: "mention", withExtension: "wav") {
            AudioServicesCreateSystemSoundID(url as CFURL, &id)
        }
        if id != 0 { AudioServicesPlaySystemSound(id) }
    }
}

/// Over the message box while you're typing "@name": who you might mean.
struct MentionSuggestView: View {
    let query: String
    let matches: [String]
    let pick: (String) -> Void
    @Environment(ChatStore.self) private var store

    private static let rowHeight: CGFloat = 46

    var body: some View {
        let p = store.palette
        VStack(alignment: .leading, spacing: 0) {
            Text(query.isEmpty ? "MEMBERS" : "MEMBERS MATCHING @\(query.uppercased())")
                .font(.caption2.weight(.heavy))
                .foregroundStyle(p.textMuted)
                .lineLimit(1)
                .padding(.horizontal, 12)
                .padding(.bottom, 4)
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(matches, id: \.self) { u in
                        Button { pick(u) } label: { row(u) }
                            .buttonStyle(.plain)
                    }
                }
            }
            .frame(height: min(CGFloat(matches.count), 4.5) * Self.rowHeight)
        }
        .padding(.top, 8)
        .padding(.bottom, 4)
        .background(p.bgDark, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(p.border, lineWidth: 1))
        .shadow(color: .black.opacity(0.25), radius: 10, y: 4)
        .padding(.horizontal, 12)
    }

    private func row(_ u: String) -> some View {
        let p = store.palette
        let shown = store.displayName(u)
        return HStack(spacing: 10) {
            AvatarView(username: u, size: 28)
            VStack(alignment: .leading, spacing: 0) {
                Text(shown).foregroundStyle(p.textStrong).lineLimit(1)
                if shown != u {
                    Text(u).font(.caption).foregroundStyle(p.textMuted).lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            if store.isOnline(u) {
                Text("online").font(.caption).foregroundStyle(p.textMuted)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: Self.rowHeight)
        .contentShape(Rectangle())
    }
}
