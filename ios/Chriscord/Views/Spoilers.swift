import SwiftUI

// Spoilers.swift — attachments sent as spoilers, as on the desktop: shown
// blurred under a "SPOILER" pill until tapped. The first tap only uncovers
// it (it doesn't also open or play it), and it stays uncovered for good,
// as on Discord: remembered per server by the file's name on the server
// (ChatStore.revealedSpoilers, kept across switches and launches),
// including in the full-screen viewer — where one not uncovered yet shows
// only its pill, nothing of it.
//
// Sending one: the eye on an attachment waiting in the message box (or
// holding it) marks it (PendingChip in ChatView).

extension Attachment {
    var isSpoiler: Bool { spoiler == true }
}

extension ChatStore {
    /// What uncovering it is remembered by: the server, and the file's name
    /// there (an older core without it: its id, for this launch only).
    func spoilerKey(_ a: Attachment) -> String {
        let file = a.ref.flatMap { $0.isEmpty ? nil : $0 } ?? a.id.flatMap { $0.isEmpty ? nil : $0 } ?? a.name
        return (connectedDomain ?? "").lowercased() + "|" + file
    }

    func isCovered(_ a: Attachment) -> Bool { a.isSpoiler && !revealedSpoilers.contains(spoilerKey(a)) }

    func reveal(_ a: Attachment) {
        let key = spoilerKey(a)
        guard !revealedSpoilers.contains(key) else { return }
        revealedSpoilers.insert(key)
        // Kept in order, oldest first out past the limit.
        var order = UserDefaults.standard.stringArray(forKey: "revealedSpoilers") ?? []
        order.append(key)
        if order.count > 5000 {
            for old in order.prefix(order.count - 5000) { revealedSpoilers.remove(old) }
            order.removeFirst(order.count - 5000)
        }
        UserDefaults.standard.set(order, forKey: "revealedSpoilers")
    }
}

/// The "SPOILER" pill.
struct SpoilerLabel: View {
    var compact = false

    var body: some View {
        Text("SPOILER")
            .font(.system(size: compact ? 11 : 14, weight: .semibold))
            .kerning(compact ? 0.2 : 0.3)
            .foregroundStyle(.white)
            .padding(.horizontal, compact ? 10 : 13)
            .padding(.vertical, compact ? 5 : 8)
            .background(Color.black.opacity(0.55), in: Capsule())
    }
}

/// Covers a spoiler attachment until it's tapped. `compact`: a file chip
/// (a lighter blur and a smaller pill). Put it before any clipShape, so the
/// blur stays inside the shape.
struct SpoilerCover: ViewModifier {
    let attachment: Attachment
    var compact = false
    @Environment(ChatStore.self) private var store

    func body(content: Content) -> some View {
        let covered = store.isCovered(attachment)
        content
            .blur(radius: covered ? (compact ? 8 : 30) : 0, opaque: !compact)
            .allowsHitTesting(!covered) // its own tap (open, play) waits for the uncovering
            .overlay {
                if covered {
                    ZStack {
                        Color.black.opacity(compact ? 0.15 : 0.001) // takes the tap everywhere on it
                        SpoilerLabel(compact: compact)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { withAnimation(.easeOut(duration: 0.2)) { store.reveal(attachment) } }
                    .accessibilityElement()
                    .accessibilityLabel("Spoiler")
                    .accessibilityHint("Shows it")
                    .accessibilityAddTraits(.isButton)
                }
            }
    }
}

extension View {
    func spoilerCover(_ attachment: Attachment, compact: Bool = false) -> some View {
        modifier(SpoilerCover(attachment: attachment, compact: compact))
    }
}

/// In the full-screen viewer, a spoiler not uncovered yet: only its pill
/// (nothing of it is loaded or played) until it's tapped.
struct SpoilerPage: View {
    let attachment: Attachment
    @Environment(ChatStore.self) private var store

    var body: some View {
        ZStack {
            Color.black
            VStack(spacing: 10) {
                SpoilerLabel()
                Text("Tap to show").font(.caption).foregroundStyle(.white.opacity(0.6))
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { withAnimation(.easeOut(duration: 0.2)) { store.reveal(attachment) } }
        .accessibilityElement()
        .accessibilityLabel("Spoiler")
        .accessibilityHint("Shows it")
        .accessibilityAddTraits(.isButton)
    }
}
