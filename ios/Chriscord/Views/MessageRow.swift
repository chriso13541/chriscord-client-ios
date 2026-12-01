import SwiftUI
import UIKit
import QuickLook

struct MessageRow: View {
    let message: Message
    let showHeader: Bool
    let onReply: () -> Void

    @Environment(ChatStore.self) private var store
    @Namespace private var mediaNS
    @State private var viewer: ViewerStart?
    @State private var editing = false
    @State private var confirmDelete = false
    @State private var share: ShareItem?
    @State private var preview: URL?

    private var media: [Attachment] { message.attachments.filter(\.isMedia) }
    private var files: [Attachment] { message.attachments.filter { !$0.isMedia } }
    private var isOwn: Bool { message.username == store.username }
    private var p: Palette { store.palette }

    var body: some View {
        Group {
            if message.kind == "join" {
                joinRow
            } else {
                row
            }
        }
        .fullScreenCover(item: $viewer) { start in
            MediaViewer(items: media, message: message, namespace: mediaNS, index: start.index)
        }
        .sheet(isPresented: $editing) { EditMessageSheet(message: message) }
        .sheet(item: $share) { ActivityView(items: [$0.url]) }
        .quickLookPreview($preview)
        .confirmationDialog("Delete this message?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { Task { await store.delete(message) } }
        } message: {
            Text("This can't be undone.")
        }
    }

    private var row: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let reply = message.reply { ReplyLine(reply: reply) }
            HStack(alignment: .top, spacing: 12) {
                if showHeader {
                    AvatarView(username: message.username)
                } else {
                    Color.clear.frame(width: 38, height: 1)
                }
                VStack(alignment: .leading, spacing: 4) {
                    if showHeader { header }
                    content
                    ForEach(Array(media.enumerated()), id: \.offset) { i, att in
                        MediaThumb(attachment: att, namespace: mediaNS) { viewer = ViewerStart(index: i) }
                    }
                    ForEach(files, id: \.self) { att in
                        FileChip(attachment: att) { await open(att) }
                    }
                    if let reactions = message.reactions, !reactions.isEmpty {
                        ReactionsRow(reactions: reactions, me: store.username) { emoji in
                            Task { await store.toggleReaction(message, emoji) }
                        }
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, showHeader ? 12 : 2)
        .contentShape(Rectangle())
        .contextMenu { menu }
    }

    // MARK: The long-press menu — the desktop's right-click menu.

    @ViewBuilder private var menu: some View {
        if let first = media.first {
            Button(first.isVideo ? "Play Video" : "Open Image", systemImage: first.isVideo ? "play.rectangle" : "arrow.up.left.and.arrow.down.right") {
                viewer = ViewerStart(index: 0)
            }
            if first.isImage {
                Button("Copy Image", systemImage: "doc.on.doc") { Task { await copyImage(first) } }
            }
            Button(first.isVideo ? "Save Video" : "Save Image", systemImage: "square.and.arrow.down") {
                Task { await saveToPhotos(first) }
            }
            Divider()
        }
        if store.can(Perm.send) {
            Button("Reply", systemImage: "arrowshape.turn.up.left", action: onReply)
        }
        if store.can(Perm.react) {
            Menu {
                ForEach(reactionChoices, id: \.self) { emoji in
                    let mine = message.reactions?.first { $0.emoji == emoji }?.users?.contains(store.username) ?? false
                    Button {
                        Task { await store.toggleReaction(message, emoji) }
                    } label: {
                        if mine { Label(emoji, systemImage: "checkmark") } else { Text(emoji) }
                    }
                }
            } label: {
                Label("Add Reaction", systemImage: "face.smiling")
            }
        }
        if !message.content.isEmpty && message.e2ee != "locked" {
            Button("Copy Text", systemImage: "doc.on.doc") { UIPasteboard.general.string = message.content }
        }
        Button("Copy Message Link", systemImage: "link") { UIPasteboard.general.string = store.messageLink(message) }
        if store.can(Perm.pin) || store.can(Perm.manage) {
            Button(message.pinned ? "Unpin Message" : "Pin Message", systemImage: message.pinned ? "pin.slash" : "pin") {
                Task { await store.togglePin(message) }
            }
        }
        if isOwn && (message.kind ?? "").isEmpty && message.e2ee != "locked" && message.e2ee != "error" {
            Button("Edit Message", systemImage: "pencil") { editing = true }
        }
        ForEach(files.filter(\.canOpen), id: \.self) { att in
            Button("Share \(att.name)", systemImage: "square.and.arrow.up") {
                Task { if let url = try? await store.fileURL(for: att) { share = ShareItem(url: url) } }
            }
        }
        if isOwn || store.can(Perm.manage) {
            Divider()
            Button("Delete Message", systemImage: "trash", role: .destructive) { confirmDelete = true }
        }
    }

    /// Quick picks, plus whatever's already on the message.
    private var reactionChoices: [String] {
        var out = ["👍", "❤️", "😂", "😮", "😢", "🔥", "🎉", "👀"]
        for r in message.reactions ?? [] where !out.contains(r.emoji) { out.append(r.emoji) }
        return out
    }

    private func open(_ att: Attachment) async {
        do { preview = try await store.fileURL(for: att) } catch { store.notice = "\(att.name): \(error.localizedDescription)" }
    }

    private func copyImage(_ att: Attachment) async {
        guard let url = try? await store.fileURL(for: att), let img = UIImage(contentsOfFile: url.path) else {
            store.notice = "Couldn't copy that picture"
            return
        }
        UIPasteboard.general.image = img
    }

    private func saveToPhotos(_ att: Attachment) async {
        do {
            let url = try await store.fileURL(for: att)
            try await MediaSaver.saveToPhotos(url, isVideo: att.isVideo)
            store.notice = att.isVideo ? "Video saved to Photos" : "Picture saved to Photos"
        } catch {
            store.notice = "Couldn't save: \(error.localizedDescription)"
        }
    }

    // MARK: Pieces

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(message.displayName)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(store.nameColors[message.username] ?? p.textStrong)
            Text(message.date, format: Self.timeFormat(for: message.date))
                .font(.caption2)
                .foregroundStyle(p.textMuted)
            if message.pinned { Image(systemName: "pin.fill").font(.caption2).foregroundStyle(p.textMuted) }
        }
    }

    @ViewBuilder private var content: some View {
        if message.isLocked {
            Label("Waiting for someone in this channel to share its key with you", systemImage: "lock")
                .font(.callout.italic())
                .foregroundStyle(p.textMuted)
        } else if message.isProblem {
            Label(message.content, systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.orange)
        } else if !message.content.isEmpty {
            (Text(Self.markdown(message.content)) + Text(message.edited ? "  (edited)" : "").font(.caption2).foregroundColor(p.textMuted))
                .font(.body)
                .foregroundStyle(p.text)
                .textSelection(.enabled)
        }
    }

    private var joinRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.right").foregroundStyle(.green)
            Text("**\(message.displayName)** joined the server.")
                .font(.callout)
                .foregroundStyle(p.textMuted)
            Text(message.date, format: Self.timeFormat(for: message.date))
                .font(.caption2).foregroundStyle(p.textMuted.opacity(0.7))
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 8)
    }

    static func markdown(_ s: String) -> AttributedString {
        let opts = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: s, options: opts)) ?? AttributedString(s)
    }

    static func timeFormat(for date: Date) -> Date.FormatStyle {
        Calendar.current.isDateInToday(date)
            ? .dateTime.hour().minute()
            : .dateTime.month(.abbreviated).day().hour().minute()
    }
}

struct ViewerStart: Identifiable {
    let index: Int
    var id: Int { index }
}

/// A picture or video in a message: what the viewer zooms out of and back into.
private struct MediaThumb: View {
    let attachment: Attachment
    let namespace: Namespace.ID
    let onTap: () -> Void
    @Environment(ChatStore.self) private var store
    @State private var thumbnail: UIImage?
    @State private var failed = false

    var body: some View {
        Group {
            if attachment.isVideo {
                videoCard
            } else if let thumbnail {
                Image(uiImage: thumbnail)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 280, maxHeight: 320, alignment: .leading)
            } else {
                RoundedRectangle(cornerRadius: 10)
                    .fill(store.palette.bgMid)
                    .frame(width: 220, height: 160)
                    .overlay {
                        if failed { Image(systemName: "photo").foregroundStyle(store.palette.textMuted) } else { ProgressView() }
                    }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .matchedTransitionSource(id: attachment.id ?? "", in: namespace) { src in
            src.clipShape(RoundedRectangle(cornerRadius: 10))
        }
        .onTapGesture(perform: onTap)
        .task(id: attachment.id) {
            guard attachment.isImage, thumbnail == nil else { return }
            do {
                let url = try await store.fileURL(for: attachment)
                thumbnail = await Task.detached { Thumbnailer.downsample(url, maxPixel: 1200) }.value
                failed = thumbnail == nil
            } catch {
                failed = true
            }
        }
    }

    private var videoCard: some View {
        ZStack(alignment: .bottomLeading) {
            LinearGradient(colors: [store.palette.bgLight, .black], startPoint: .top, endPoint: .bottom)
            Image(systemName: "play.circle.fill")
                .font(.system(size: 52))
                .foregroundStyle(.white.opacity(0.92), .black.opacity(0.35))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            VStack(alignment: .leading, spacing: 1) {
                Text(attachment.name).font(.caption.weight(.semibold)).lineLimit(1)
                if let size = attachment.size, size > 0 {
                    Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)).font(.caption2).opacity(0.7)
                }
            }
            .foregroundStyle(.white)
            .padding(10)
        }
        .frame(width: 280, height: 158)
    }
}

/// Any other file: tap to open in Quick Look.
private struct FileChip: View {
    let attachment: Attachment
    let open: () async -> Void
    @Environment(ChatStore.self) private var store
    @State private var loading = false

    var body: some View {
        Button {
            Task { loading = true; await open(); loading = false }
        } label: {
            HStack(spacing: 8) {
                if loading { ProgressView() } else { Image(systemName: icon).foregroundStyle(store.palette.accent) }
                VStack(alignment: .leading, spacing: 1) {
                    Text(attachment.name).font(.callout).lineLimit(1).foregroundStyle(store.palette.text)
                    Text(detail).font(.caption2).foregroundStyle(store.palette.textMuted)
                }
            }
            .padding(10)
            .background(store.palette.bgMid, in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .disabled(!attachment.canOpen || loading)
    }

    private var icon: String {
        if attachment.mime.hasPrefix("image/") { return "photo" }
        if attachment.mime.hasPrefix("video/") { return "film" }
        if attachment.mime.hasPrefix("audio/") { return "waveform" }
        return "doc"
    }

    private var detail: String {
        if attachment.missing == true { return "Not included in the import" }
        if !attachment.canOpen { return "Can't be opened" }
        var parts: [String] = []
        if let size = attachment.size, size > 0 { parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }
        parts.append("tap to open")
        return parts.joined(separator: " · ")
    }
}

private struct ReplyLine: View {
    let reply: ReplyPreview
    @Environment(ChatStore.self) private var store
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.turn.up.right")
                .font(.caption2)
                .foregroundStyle(store.palette.textMuted)
                .padding(.leading, 30)
            if reply.deleted {
                Text("Original message was deleted").font(.caption).italic().foregroundStyle(store.palette.textMuted)
            } else {
                Text(reply.username).font(.caption.weight(.semibold))
                    .foregroundStyle(store.nameColors[reply.username] ?? store.palette.textStrong)
                Text(reply.content).font(.caption).foregroundStyle(store.palette.textMuted).lineLimit(1)
            }
        }
    }
}

/// Reactions under a message; tap one to add or take back yours.
private struct ReactionsRow: View {
    let reactions: [Reaction]
    let me: String
    let toggle: (String) -> Void
    @Environment(ChatStore.self) private var store

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(reactions, id: \.emoji) { r in
                    let mine = r.users?.contains(me) ?? false
                    Button { toggle(r.emoji) } label: {
                        Text("\(r.emoji) \(r.count)")
                            .font(.caption.weight(mine ? .semibold : .regular))
                            .foregroundStyle(store.palette.text)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(mine ? store.palette.accent.opacity(0.25) : store.palette.bgMid, in: Capsule())
                            .overlay(Capsule().strokeBorder(mine ? store.palette.accent : .clear, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .disabled(!store.can(Perm.react))
                }
            }
        }
    }
}

/// Editing one of your messages (long-press → Edit Message).
private struct EditMessageSheet: View {
    let message: Message
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var saving = false
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            TextField("Message", text: $text, axis: .vertical)
                .lineLimit(3...12)
                .focused($focused)
                .padding(14)
                .background(store.palette.bgMid, in: RoundedRectangle(cornerRadius: 12))
                .padding()
                .frame(maxHeight: .infinity, alignment: .top)
                .navigationTitle("Edit Message")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        if saving { ProgressView() } else {
                            Button("Save") {
                                saving = true
                                Task {
                                    if await store.edit(message, to: text) { dismiss() }
                                    saving = false
                                }
                            }
                            .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || text == message.content)
                        }
                    }
                }
        }
        .presentationDetents([.medium, .large])
        .onAppear { text = message.content; focused = true }
    }
}
