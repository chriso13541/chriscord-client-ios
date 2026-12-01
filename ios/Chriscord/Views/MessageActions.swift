import SwiftUI
import UIKit

/// The long-press menu, in Chriscord's own look instead of iOS's glass one.
/// The chat dims, and a themed panel springs up from the bottom: a preview
/// of the message, a row of quick reactions (your recent ones, server emoji
/// included, and + for the full picker), then the desktop's right-click
/// actions. Drag it down or tap outside to close.
struct MessageActionsOverlay: View {
    let message: Message
    let onReply: (Message) -> Void
    let onEdit: (Message) -> Void
    let onShare: (URL) -> Void

    @Environment(ChatStore.self) private var store
    @State private var shown = false
    @State private var drag: CGFloat = 0
    @State private var confirmDelete = false
    @State private var picking = false

    private var p: Palette { store.palette }
    private var media: [Attachment] { message.attachments.filter(\.isMedia) }
    private var files: [Attachment] { message.attachments.filter { !$0.isMedia && $0.canOpen } }
    private var isOwn: Bool { message.username == store.username }

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black
                .opacity(shown ? 0.55 : 0)
                .ignoresSafeArea()
                .onTapGesture { close() }

            if shown {
                VStack(spacing: 10) {
                    preview
                    panel
                }
                .padding(.horizontal, 10)
                .offset(y: max(0, drag))
                .gesture(DragGesture()
                    .onChanged { drag = $0.translation.height }
                    .onEnded { v in
                        if v.translation.height > 90 || v.predictedEndTranslation.height > 220 { close() }
                        else { withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { drag = 0 } }
                    })
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .onAppear {
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) // keyboard down
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            withAnimation(.spring(response: 0.38, dampingFraction: 0.84)) { shown = true }
        }
        .sheet(isPresented: $picking) {
            EmojiPicker { e in react(e) }
        }
    }

    private func close(then action: (() -> Void)? = nil) {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) { shown = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
            store.actionTarget = nil
            action?()
        }
    }

    private func react(_ emoji: String) {
        UISelectionFeedbackGenerator().selectionChanged()
        let m = message
        close { Task { await store.toggleReaction(m, emoji) } }
    }

    // MARK: Pieces

    private var preview: some View {
        HStack(alignment: .top, spacing: 10) {
            AvatarView(username: message.username, size: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(message.displayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(store.nameColors[message.username] ?? p.textStrong)
                Text(previewText)
                    .font(.callout)
                    .foregroundStyle(p.text)
                    .lineLimit(3)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(p.bgMid, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(p.border, lineWidth: 1))
        .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
    }

    private var previewText: String {
        if message.isLocked { return "🔒 Encrypted message" }
        let t = ContentPart.plain(message.content)
        if !t.isEmpty { return t }
        if let a = message.attachments.first { return (a.isVideo ? "🎞 " : a.isImage ? "🖼 " : "📎 ") + a.name }
        return ""
    }

    private var panel: some View {
        VStack(spacing: 0) {
            Capsule().fill(p.textMuted.opacity(0.5)).frame(width: 36, height: 5).padding(.top, 8).padding(.bottom, 10)
            if store.can(Perm.react) { reactionRow.padding(.bottom, 12) }
            ScrollView {
                VStack(spacing: 10) {
                    if !media.isEmpty { group(mediaActions) }
                    group(messageActions)
                    if !files.isEmpty { group(fileActions) }
                    if isOwn || store.can(Perm.manage) { group([deleteAction]) }
                }
                .padding(.bottom, 8)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 420)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
        .background(p.bgDark, in: UnevenRoundedRectangle(topLeadingRadius: 22, bottomLeadingRadius: 30, bottomTrailingRadius: 30, topTrailingRadius: 22))
        .overlay(UnevenRoundedRectangle(topLeadingRadius: 22, bottomLeadingRadius: 30, bottomTrailingRadius: 30, topTrailingRadius: 22).strokeBorder(p.border, lineWidth: 1))
    }

    private var reactionRow: some View {
        HStack(spacing: 6) {
            ForEach(Array(store.recentReactions.prefix(6).enumerated()), id: \.element) { i, e in
                let mine = message.reactions?.first { $0.emoji == e }?.users?.contains(store.username) ?? false
                Button { react(e) } label: {
                    ReactionGlyph(emoji: e, size: 26)
                        .frame(width: 44, height: 44)
                        .background(mine ? p.accent.opacity(0.3) : p.bgMid, in: Circle())
                        .overlay(Circle().strokeBorder(mine ? p.accent : .clear, lineWidth: 1.5))
                }
                .buttonStyle(EmojiPressStyle())
                .scaleEffect(shown ? 1 : 0.3)
                .opacity(shown ? 1 : 0)
                .animation(.spring(response: 0.42, dampingFraction: 0.62).delay(0.04 * Double(i)), value: shown)
            }
            Button { picking = true } label: {
                Image(systemName: "face.smiling.inverse")
                    .font(.system(size: 20))
                    .foregroundStyle(p.text)
                    .frame(width: 44, height: 44)
                    .background(p.bgMid, in: Circle())
            }
            .buttonStyle(EmojiPressStyle())
            .accessibilityLabel("More reactions")
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: Actions (same items and order as the desktop's right-click menu)

    private struct Action: Identifiable {
        let id: String
        let icon: String
        var destructive = false
        let run: () -> Void
    }

    private var mediaActions: [Action] {
        guard let first = media.first else { return [] }
        let m = message
        var out = [Action(id: first.isVideo ? "Play Video" : "Open Image", icon: first.isVideo ? "play.rectangle" : "arrow.up.left.and.arrow.down.right") {
            close { store.openMediaRequest = m.id }
        }]
        if first.isImage {
            out.append(Action(id: "Copy Image", icon: "doc.on.doc") { close { Task { await store.copyImage(first) } } })
        }
        out.append(Action(id: first.isVideo ? "Save Video" : "Save Image", icon: "square.and.arrow.down") {
            close { Task { await store.saveToPhotos(first) } }
        })
        return out
    }

    private var messageActions: [Action] {
        let m = message
        var out: [Action] = [Action(id: "See Profile", icon: "person.crop.circle") {
            close { store.profileRequest = m.username }
        }]
        if store.can(Perm.send) {
            out.append(Action(id: "Reply", icon: "arrowshape.turn.up.left") { close { onReply(m) } })
        }
        if !m.content.isEmpty && !m.isLocked {
            out.append(Action(id: "Copy Text", icon: "doc.on.doc") {
                UIPasteboard.general.string = ContentPart.plain(m.content)
                close { store.notice = "Copied" }
            })
        }
        out.append(Action(id: "Copy Message Link", icon: "link") {
            UIPasteboard.general.string = store.messageLink(m)
            close { store.notice = "Link copied" }
        })
        if store.can(Perm.pin) || store.can(Perm.manage) {
            out.append(Action(id: m.pinned ? "Unpin Message" : "Pin Message", icon: m.pinned ? "pin.slash" : "pin") {
                close { Task { await store.togglePin(m) } }
            })
        }
        if isOwn && (m.kind ?? "").isEmpty && m.e2ee != "locked" && m.e2ee != "error" {
            out.append(Action(id: "Edit Message", icon: "pencil") { close { onEdit(m) } })
        }
        return out
    }

    private var fileActions: [Action] {
        files.map { att in
            Action(id: "Share \(att.name)", icon: "square.and.arrow.up") {
                close {
                    Task { if let url = try? await store.fileURL(for: att) { onShare(url) } }
                }
            }
        }
    }

    private var deleteAction: Action {
        let m = message
        return Action(id: confirmDelete ? "Tap again to delete" : "Delete Message", icon: "trash", destructive: true) {
            if confirmDelete {
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
                close { Task { await store.delete(m) } }
            } else {
                UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
                withAnimation(.spring(response: 0.25, dampingFraction: 0.7)) { confirmDelete = true }
            }
        }
    }

    private func group(_ actions: [Action]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(actions.enumerated()), id: \.element.id) { i, a in
                if i > 0 { Rectangle().fill(p.border).frame(height: 1).padding(.leading, 48) }
                Button(action: a.run) {
                    HStack(spacing: 14) {
                        Image(systemName: a.icon)
                            .font(.system(size: 17, weight: .medium))
                            .frame(width: 22)
                            .foregroundStyle(a.destructive ? Color.red : p.accent)
                        Text(a.id)
                            .font(.body.weight(a.destructive && confirmDelete ? .semibold : .regular))
                            .foregroundStyle(a.destructive ? Color.red : p.text)
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 13)
                    .background(a.destructive && confirmDelete ? Color.red.opacity(0.15) : Color.clear)
                    .contentShape(Rectangle())
                }
                .buttonStyle(RowPressStyle(highlight: p.bgLight))
            }
        }
        .background(p.bgMid, in: RoundedRectangle(cornerRadius: 14))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }
}

/// A row that lights up while pressed.
struct RowPressStyle: ButtonStyle {
    let highlight: Color
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? highlight : .clear)
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
