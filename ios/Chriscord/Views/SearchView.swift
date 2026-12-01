import SwiftUI

/// One search result: a decrypted message and the channel it's in.
struct SearchHit: Decodable, Identifiable {
    let message: Message
    let boardName: String
    var id: String { message.id }

    private enum Keys: String, CodingKey { case boardName = "board_name" }
    init(from decoder: Decoder) throws {
        message = try Message(from: decoder)
        boardName = (try? decoder.container(keyedBy: Keys.self).decode(String.self, forKey: .boardName)) ?? ""
    }
}

private struct SearchPage: Decodable {
    var results: [SearchHit]
    var done: Bool
    var searched: Int
    var total: Int
}

/// Runs a search in the Go core a step at a time (it decrypts and matches
/// on the phone), so progress can show while it goes back through history.
@MainActor
@Observable
final class SearchModel {
    var results: [SearchHit] = []
    var running = false
    var done = false
    var searched = 0
    var total = -1
    var error: String?
    var started = false

    @ObservationIgnored private var searchID: String?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var target = 25

    /// Starts over (after a short pause, so typing doesn't start a search per letter).
    func start(core: Core, text: String, from: String, has: String, inBoard: String) {
        task?.cancel()
        core.c.stopSearch()
        searchID = nil
        results = []; done = false; searched = 0; total = -1; error = nil; target = 25
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        started = !(trimmed.isEmpty && from.isEmpty && has.isEmpty)
        guard started else { running = false; return }
        running = true
        task = Task {
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            do {
                let id = try await background { try goCall { core.c.startSearch(trimmed, from: from, has: has, inBoard: inBoard, error: $0) } }
                guard !Task.isCancelled else { return }
                searchID = id
                await run(core: core)
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription; running = false }
            }
        }
    }

    /// More results (scrolled to the end).
    func more(core: Core) {
        guard !done, task == nil || !running else { return }
        target = results.count + 25
        running = true
        task = Task { await run(core: core) }
    }

    func stop(core: Core) {
        task?.cancel()
        core.c.stopSearch()
        running = false
    }

    /// Keeps stepping until there are `target` results or it's searched everything.
    private func run(core: Core) async {
        guard let id = searchID else { running = false; return }
        while !Task.isCancelled && !done && results.count < target {
            do {
                let json = try await background { try goCall { core.c.searchMore(id, want: 25, error: $0) } }
                guard id == searchID, !Task.isCancelled, let page = SearchPage.decode(json) else { break }
                withAnimation(.easeOut(duration: 0.2)) { results.append(contentsOf: page.results) }
                done = page.done
                searched = page.searched
                total = page.total
            } catch {
                if id == searchID && !Task.isCancelled { self.error = error.localizedDescription }
                break
            }
        }
        if id == searchID { running = false }
    }
}

/// Searching messages, the Chriscord way: a search field, filter chips
/// (this channel or everywhere, who sent it, what it has), and results as
/// they're found — the phone decrypts and matches them itself, so the
/// server never sees what you searched for.
struct SearchView: View {
    let board: Board
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var model = SearchModel()
    @State private var text = ""
    @State private var everywhere = false
    @State private var from = ""
    @State private var has: Set<String> = []
    @State private var pickingFrom = false
    @FocusState private var focused: Bool

    private var p: Palette { store.palette }
    private let kinds: [(String, String, String)] = [
        ("image", "Images", "photo"), ("video", "Videos", "film"), ("file", "Files", "paperclip"), ("link", "Links", "link"),
    ]

    var body: some View {
        VStack(spacing: 0) {
            header
            filters
            Rectangle().fill(p.border).frame(height: 1)
            results
        }
        .background(ThemeBackground(kind: .panel))
        .onAppear { focused = true }
        .onDisappear { model.stop(core: store.core) }
        .onChange(of: text) { _, _ in restart() }
        .onChange(of: everywhere) { _, _ in restart() }
        .onChange(of: from) { _, _ in restart() }
        .onChange(of: has) { _, _ in restart() }
        .overlay(alignment: .bottom) { NoticeBanner().padding(.bottom, 20) }
    }

    private func restart() {
        model.start(core: store.core, text: text, from: from, has: has.sorted().joined(separator: ","),
                    inBoard: everywhere ? "" : board.id)
    }

    // MARK: Pieces

    private var header: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(p.textMuted)
                TextField("", text: $text, prompt: Text(everywhere ? "Search everywhere" : "Search #\(board.name)").foregroundColor(p.textMuted))
                    .foregroundStyle(p.text)
                    .focused($focused)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                if !text.isEmpty {
                    Button { text = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(p.textMuted)
                    }
                    .accessibilityLabel("Clear")
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 40)
            .background(p.bgMid, in: Capsule())
            .overlay(Capsule().strokeBorder(focused ? p.accent.opacity(0.7) : p.border, lineWidth: 1))
            CircleButton(icon: "xmark", label: "Close", size: 40) { dismiss() }
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }

    private var filters: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    Chip(label: everywhere ? "All channels" : "#\(board.name)", icon: everywhere ? "globe" : "number", on: true) {
                        everywhere.toggle()
                    }
                    Chip(label: from.isEmpty ? "From anyone" : "From \(store.displayName(from))", icon: "person", on: !from.isEmpty) {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { pickingFrom.toggle() }
                    }
                    ForEach(kinds, id: \.0) { k in
                        Chip(label: k.1, icon: k.2, on: has.contains(k.0)) {
                            if has.contains(k.0) { has.remove(k.0) } else { has.insert(k.0) }
                        }
                    }
                }
                .padding(.horizontal, 12)
            }
            if pickingFrom { fromPicker.transition(.move(edge: .top).combined(with: .opacity)) }
        }
        .padding(.bottom, 10)
    }

    /// Who sent it: everyone on the server, as avatar chips.
    private var fromPicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                if !from.isEmpty {
                    Chip(label: "Anyone", icon: "xmark", on: false) { from = ""; pickingFrom = false }
                }
                ForEach(store.members.all.sorted { store.displayName($0).lowercased() < store.displayName($1).lowercased() }, id: \.self) { user in
                    Button {
                        from = user
                        withAnimation { pickingFrom = false }
                    } label: {
                        HStack(spacing: 6) {
                            AvatarView(username: user, size: 22)
                            Text(store.displayName(user)).font(.subheadline).foregroundStyle(store.nameColors[user] ?? p.text)
                        }
                        .padding(.leading, 4).padding(.trailing, 10).padding(.vertical, 4)
                        .background(from == user ? p.accent.opacity(0.25) : p.bgMid, in: Capsule())
                        .overlay(Capsule().strokeBorder(from == user ? p.accent : p.border, lineWidth: 1))
                    }
                    .buttonStyle(ChromePressStyle())
                }
            }
            .padding(.horizontal, 12)
        }
    }

    @ViewBuilder private var results: some View {
        if !model.started {
            hint("Search messages", "Words match whole and ignore case and accents. Put \"quotes\" around a phrase.\nYour search never leaves this phone — it's matched here after decrypting.")
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(model.results) { hit in
                        Button { open(hit) } label: { SearchResultCard(hit: hit, query: text) }
                            .buttonStyle(ChromePressStyle())
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }
                    footer
                }
                .padding(12)
            }
            .scrollDismissesKeyboard(.immediately)
        }
    }

    @ViewBuilder private var footer: some View {
        VStack(spacing: 6) {
            if let error = model.error {
                Label(error, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.orange)
            } else if model.running {
                ProgressView().tint(p.accent)
                Text(progressText).font(.caption).foregroundStyle(p.textMuted)
            } else if model.done {
                Text(model.results.isEmpty ? "No messages found" : "That's everything")
                    .font(.footnote.weight(.semibold)).foregroundStyle(p.textMuted)
                Text("Searched \(model.searched.formatted()) message\(model.searched == 1 ? "" : "s")")
                    .font(.caption).foregroundStyle(p.textMuted)
            } else {
                Color.clear.frame(height: 1).onAppear { model.more(core: store.core) }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 16)
    }

    private var progressText: String {
        model.total > 0
            ? "Searched \(model.searched.formatted()) of \(model.total.formatted()) messages…"
            : "Searched \(model.searched.formatted()) messages…"
    }

    private func hint(_ title: String, _ text: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "text.magnifyingglass").font(.system(size: 40)).foregroundStyle(p.accent)
            Text(title).font(.headline).foregroundStyle(p.textStrong)
            Text(text).font(.footnote).multilineTextAlignment(.center).foregroundStyle(p.textMuted)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Opens the result's channel (jumping to the exact message comes later).
    private func open(_ hit: SearchHit) {
        if hit.message.boardID != board.id,
           let target = store.rooms.flatMap(\.boards).first(where: { $0.id == hit.message.boardID }) {
            store.navigateRequest = target
        }
        dismiss()
    }
}

/// A filter chip.
private struct Chip: View {
    let label: String
    let icon: String
    let on: Bool
    let action: () -> Void
    @Environment(ChatStore.self) private var store

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 12, weight: .semibold))
                Text(label).font(.subheadline.weight(.medium)).lineLimit(1)
            }
            .foregroundStyle(on ? store.palette.textStrong : store.palette.text)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(on ? store.palette.accent.opacity(0.28) : store.palette.bgMid, in: Capsule())
            .overlay(Capsule().strokeBorder(on ? store.palette.accent : store.palette.border, lineWidth: 1))
        }
        .buttonStyle(ChromePressStyle())
    }
}

/// A result: which channel and when, who, and the text with the words you
/// searched for picked out.
private struct SearchResultCard: View {
    let hit: SearchHit
    let query: String
    @Environment(ChatStore.self) private var store

    var body: some View {
        let p = store.palette
        let m = hit.message
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Text("#\(hit.boardName)").font(.caption.weight(.semibold)).foregroundStyle(p.textMuted)
                Text("·").foregroundStyle(p.textMuted)
                Text(m.date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(p.textMuted)
                Spacer()
            }
            HStack(alignment: .top, spacing: 10) {
                AvatarView(username: m.username, size: 32)
                VStack(alignment: .leading, spacing: 3) {
                    Text(m.displayName == m.username ? store.displayName(m.username) : m.displayName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(store.nameColors[m.username] ?? p.textStrong)
                    if !m.content.isEmpty {
                        Text(highlighted(ContentPart.plain(m.content)))
                            .font(.callout)
                            .foregroundStyle(p.text)
                            .lineLimit(6)
                            .multilineTextAlignment(.leading)
                    }
                    ForEach(m.attachments, id: \.self) { a in
                        Label(a.name, systemImage: a.isImage ? "photo" : a.isVideo ? "film" : "paperclip")
                            .font(.caption)
                            .foregroundStyle(p.textMuted)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .padding(12)
        .background(p.bgMid.opacity(0.92), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(p.border, lineWidth: 1))
    }

    /// The searched-for words in the accent colour (ignoring case and accents, like the match).
    private func highlighted(_ s: String) -> AttributedString {
        var out = AttributedString(s)
        let words = query.replacingOccurrences(of: "\"", with: " ")
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init).filter { $0.count > 1 }
        for w in words {
            var searchRange = out.startIndex..<out.endIndex
            while let r = out[searchRange].range(of: w, options: [.caseInsensitive, .diacriticInsensitive]) {
                out[r].foregroundColor = store.palette.accent
                out[r].font = .callout.bold()
                searchRange = r.upperBound..<out.endIndex
            }
        }
        return out
    }
}
