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

/// Searching messages, the Chriscord way: a search field that understands
/// from: / has: / in: (with suggestions as you type, like Discord's app,
/// turning into highlighted chips), filter chips under it, and results as
/// they're found — the phone decrypts and matches them itself, so the
/// server never sees what you searched for.
struct SearchView: View {
    let board: Board
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var model = SearchModel()
    @State private var text = ""
    @State private var scope: Scope = .current
    @State private var from = ""
    @State private var has: Set<String> = []
    @State private var pickingFrom = false
    @State private var authors: [SearchAuthor] = []
    /// The suggestions' own height, so their box is no taller than them.
    @State private var suggestionsHeight: CGFloat?
    @FocusState private var focused: Bool

    /// inChannel: start with in:#this-channel as a chip (from the channel's
    /// sheet), rather than just searching here.
    init(board: Board, inChannel: Bool = false) {
        self.board = board
        _scope = State(initialValue: inChannel ? .channel(board) : .current)
    }

    /// Who can be picked for from:: everyone who's ever written here
    /// (imported people too, newest writers first), then members who haven't.
    private var people: [String] {
        if authors.isEmpty { return store.members.all.sorted { store.displayName($0).lowercased() < store.displayName($1).lowercased() } }
        return authors.map(\.username)
    }

    private func authorDetail(_ u: String) -> String {
        guard let a = authors.first(where: { $0.username == u }) else { return "" }
        var parts: [String] = []
        if a.imported == true { parts.append("imported") }
        if a.messages > 0 { parts.append("\(a.messages.formatted()) message\(a.messages == 1 ? "" : "s")") }
        return parts.joined(separator: " · ")
    }

    enum Scope: Equatable {
        case current, everywhere
        case channel(Board)
    }

    private var p: Palette { store.palette }
    static let kinds: [(key: String, label: String, icon: String)] = [
        ("image", "Images", "image"), ("video", "Videos", "movie"), ("file", "Files", "attach_file"),
        ("link", "Links", "link"), ("audio", "Audio", "graphic_eq"),
    ]

    private var inBoardID: String {
        switch scope {
        case .current: return board.id
        case .everywhere: return ""
        case .channel(let b): return b.id
        }
    }

    private var scopeLabel: String {
        switch scope {
        case .current: return "#\(board.name)"
        case .everywhere: return "All channels"
        case .channel(let b): return "#\(b.name)"
        }
    }

    private var textChannels: [Board] {
        store.rooms.filter { !$0.isVoice }.flatMap(\.boards)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            filters
            Rectangle().fill(p.border).frame(height: 1)
            // Above the results, pushing them down, never over them.
            if focused && !suggestions.isEmpty { suggestionList }
            // Can shrink to nothing, so the suggestions can reach right down
            // to the keyboard when there are lots of them.
            results
                .frame(minHeight: 0, maxHeight: .infinity)
                .clipped()
        }
        .animation(.easeOut(duration: 0.18), value: focused && !suggestions.isEmpty)
        .background(ThemeBackground(kind: .panel))
        .onAppear { focused = true }
        .task { authors = await store.searchAuthors() }
        .onDisappear { model.stop(core: store.core) }
        .onChange(of: text) { _, new in
            if absorbTokens(complete: false) { return } // a token became a chip; that change restarts
            restart()
        }
        .onChange(of: scope) { _, _ in restart() }
        .onChange(of: from) { _, _ in restart() }
        .onChange(of: has) { _, _ in restart() }
        .overlay(alignment: .bottom) { NoticeBanner().padding(.bottom, 20) }
    }

    /// The words, without a half-typed from:/has:/in: at the end.
    private var searchWords: String {
        let lw = lastWord.lowercased()
        if ["from:", "has:", "in:"].contains(where: { lw.hasPrefix($0) }) { return String(text.dropLast(lastWord.count)) }
        return text
    }

    private func restart() {
        model.start(core: store.core, text: searchWords, from: from, has: has.sorted().joined(separator: ","), inBoard: inBoardID)
    }

    // MARK: from: / has: / in:

    private var lastWord: String {
        text.split(separator: " ", omittingEmptySubsequences: false).last.map(String.init) ?? ""
    }

    private func dropLastWord() -> String {
        String(text.dropLast(lastWord.count))
    }

    /// Typed tokens ("has:image ") become filters. complete: also the one
    /// at the very end (on Return). True if anything changed.
    @discardableResult
    private func absorbTokens(complete: Bool) -> Bool {
        guard let re = try? NSRegularExpression(pattern: complete ? "(?i)(?:^|\\s)(from|has|in):(\\S+)\\s*" : "(?i)(?:^|\\s)(from|has|in):(\\S+)\\s") else { return false }
        var out = text
        var changed = false
        let ns = text as NSString
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
            let key = ns.substring(with: m.range(at: 1)).lowercased()
            let value = ns.substring(with: m.range(at: 2))
            if apply(key, value), let r = Range(m.range, in: out) {
                out.replaceSubrange(r, with: " ")
                changed = true
            }
        }
        if changed { text = out.trimmingCharacters(in: .whitespaces).isEmpty ? "" : out.replacingOccurrences(of: "  ", with: " ") }
        return changed
    }

    private func apply(_ key: String, _ value: String) -> Bool {
        let v = value.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "#@"))
        switch key {
        case "from":
            if let u = people.first(where: { $0.lowercased() == v || store.displayName($0).lowercased() == v }) {
                from = u; return true
            }
        case "has":
            let synonyms = ["images": "image", "img": "image", "photo": "image", "photos": "image", "videos": "video",
                            "files": "file", "attachment": "file", "links": "link", "url": "link", "sound": "audio"]
            let k = synonyms[v] ?? v
            if Self.kinds.contains(where: { $0.key == k }) { has.insert(k); return true }
        case "in":
            if let b = textChannels.first(where: { $0.name.lowercased() == v }) {
                scope = .channel(b); return true
            }
        default: break
        }
        return false
    }

    private struct Suggestion: Identifiable {
        let id: String
        let label: AttributedString
        var detail: String = ""
        var icon: String? = nil
        var avatar: String? = nil
        let pick: () -> Void
    }

    /// What to offer for the word being typed, like Discord's search.
    private var suggestions: [Suggestion] {
        let lw = lastWord.lowercased()
        func token(_ key: String, _ rest: String) -> AttributedString {
            var a = AttributedString(key)
            a.foregroundColor = p.accent
            a.font = .body.bold()
            var b = AttributedString(rest)
            b.foregroundColor = p.text
            return a + b
        }
        if lw.hasPrefix("from:") {
            let q = String(lw.dropFirst(5))
            let matches = people.filter {
                q.isEmpty || $0.lowercased().contains(q) || store.displayName($0).lowercased().contains(q)
            }
            return matches.prefix(10).map { u in
                let name = store.displayName(u)
                let detail = [name == u ? "" : u, authorDetail(u)].filter { !$0.isEmpty }.joined(separator: " · ")
                return Suggestion(id: "from:" + u, label: token("from: ", name), detail: detail, avatar: u) {
                    from = u; text = dropLastWord()
                }
            }
        }
        if lw.hasPrefix("has:") {
            let q = String(lw.dropFirst(4))
            return Self.kinds.filter { q.isEmpty || $0.key.hasPrefix(q) || $0.label.lowercased().hasPrefix(q) }.map { k in
                Suggestion(id: "has:" + k.key, label: token("has: ", k.key), detail: k.label, icon: k.icon) {
                    has.insert(k.key); text = dropLastWord()
                }
            }
        }
        if lw.hasPrefix("in:") {
            let q = String(lw.dropFirst(3)).trimmingCharacters(in: CharacterSet(charactersIn: "#"))
            return textChannels.filter { q.isEmpty || $0.name.lowercased().contains(q) }.prefix(8).map { b in
                Suggestion(id: "in:" + b.id, label: token("in: ", "#" + b.name), icon: "tag") {
                    scope = .channel(b); text = dropLastWord()
                }
            }
        }
        // The options themselves, while the word could still be one of them.
        let options: [(String, String, String)] = [
            ("from:", "user", "person"), ("has:", "link, image, video or file", "attach_file"), ("in:", "channel", "tag"),
        ]
        // With an empty word they're offered only before anything's entered;
        // after that typing f/h/i brings them back (and the chips row is there).
        let fresh = text.trimmingCharacters(in: .whitespaces).isEmpty && !hasFilters
        return options.filter { lw.isEmpty ? fresh : $0.0.hasPrefix(lw) }.map { o in
            Suggestion(id: o.0, label: token(o.0, " "), detail: o.1, icon: o.2) {
                text = dropLastWord() + o.0
            }
        }
    }

    /// Scrolls when there are more than fit above the keyboard: laid out
    /// at full height they overflowed the screen, and the whole page slid
    /// up under the status bar, search box and all.
    private var suggestionList: some View {
        ScrollView {
            suggestionRows
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { suggestionsHeight = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxHeight: suggestionsHeight ?? .infinity)
        .background(p.bgDark, in: RoundedRectangle(cornerRadius: 14))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(p.border, lineWidth: 1))
        .shadow(color: .black.opacity(0.3), radius: 12, y: 6)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .layoutPriority(1) // takes what it needs first; the results get the rest
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    private var suggestionRows: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(lastWord.contains(":") ? "SUGGESTIONS" : "SEARCH OPTIONS")
                .font(.caption.weight(.bold))
                .tracking(0.6)
                .foregroundStyle(p.textMuted)
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 6)
            ForEach(suggestions) { s in
                Button {
                    UISelectionFeedbackGenerator().selectionChanged()
                    withAnimation(.easeOut(duration: 0.15)) { s.pick() }
                } label: {
                    HStack(spacing: 12) {
                        if let u = s.avatar {
                            AvatarView(username: u, size: 26)
                        } else if let icon = s.icon {
                            Icon(icon, size: 16)
                                .foregroundStyle(p.textMuted)
                                .frame(width: 26, height: 26)
                                .background(p.bgLight, in: Circle())
                        }
                        Text(s.label)
                        if !s.detail.isEmpty {
                            Text(s.detail).font(.subheadline).foregroundStyle(p.textMuted).lineLimit(1)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .contentShape(Rectangle())
                }
                .buttonStyle(RowPressStyle(highlight: p.bgLight))
            }
        }
        .padding(.bottom, 6)
    }

    // MARK: Pieces

    private var header: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Icon("search", size: 20).foregroundStyle(p.textMuted)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        // The filters as highlighted tokens, like Discord.
                        if !from.isEmpty { TokenChip(key: "from:", value: store.displayName(from)) { from = "" } }
                        ForEach(has.sorted(), id: \.self) { k in TokenChip(key: "has:", value: k) { has.remove(k) } }
                        if case .channel(let b) = scope { TokenChip(key: "in:", value: "#" + b.name) { scope = .current } }
                        TextField("", text: $text, prompt: Text(promptText).foregroundColor(p.textMuted))
                            .foregroundStyle(p.text)
                            .focused($focused)
                            .submitLabel(.search)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .onSubmit { absorbTokens(complete: true); focused = false }
                            .frame(minWidth: 140)
                    }
                }
                if !text.isEmpty || hasFilters {
                    Button {
                        text = ""; from = ""; has = []; scope = .current
                    } label: {
                        Icon("cancel", size: 20).foregroundStyle(p.textMuted)
                    }
                    .accessibilityLabel("Clear")
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 40)
            .background(p.bgMid, in: Capsule())
            .overlay(Capsule().strokeBorder(focused ? p.accent.opacity(0.7) : p.border, lineWidth: 1))
            CircleButton(icon: "close", label: "Close", size: 40) { dismiss() }
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }

    /// A from:, has: or in: is set.
    private var hasFilters: Bool {
        if case .channel = scope { return true }
        return !from.isEmpty || !has.isEmpty
    }

    private var promptText: String {
        !hasFilters ? "Search \(scope == .everywhere ? "everywhere" : scopeLabel)" : "Add words…"
    }

    private var filters: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    Chip(label: scopeLabel, icon: scope == .everywhere ? "public" : "tag", on: true) {
                        scope = scope == .everywhere ? .current : .everywhere
                    }
                    Chip(label: from.isEmpty ? "From anyone" : "From \(store.displayName(from))", icon: "person", on: !from.isEmpty) {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { pickingFrom.toggle() }
                    }
                    ForEach(Self.kinds, id: \.key) { k in
                        Chip(label: k.label, icon: k.icon, on: has.contains(k.key)) {
                            if has.contains(k.key) { has.remove(k.key) } else { has.insert(k.key) }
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
                    Chip(label: "Anyone", icon: "close", on: false) { from = ""; pickingFrom = false }
                }
                ForEach(people, id: \.self) { user in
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
            // Only if there's room for it (not with the keyboard and the
            // suggestions up): it can't shrink, so it pushed the page up.
            ViewThatFits(in: .vertical) {
                hint("Search messages", "Words match whole and ignore case and accents. Put \"quotes\" around a phrase.\nYour search never leaves this phone — it's matched here after decrypting.")
                Color.clear
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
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
                IconLabel(error, icon: "warning", size: 16, spacing: 6).font(.footnote).foregroundStyle(Color.ccYellow)
            } else if model.running {
                Spinner(size: 22)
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
            Icon("search", size: 44).foregroundStyle(p.accent)
                .frame(width: 84, height: 84)
                .background(p.bgMid, in: Circle())
            Text(title).font(.headline).foregroundStyle(p.textStrong)
            Text(text).font(.footnote).multilineTextAlignment(.center).foregroundStyle(p.textMuted)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Jumps to the result: its channel, scrolled to it, and flashed.
    private func open(_ hit: SearchHit) {
        let target = hit.message.boardID == board.id ? board
            : store.rooms.flatMap(\.boards).first(where: { $0.id == hit.message.boardID })
        guard let target else { store.notice = "That channel isn't available"; return }
        dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { // once the search has closed
            store.jump(to: hit.message.id, board: target)
        }
    }
}

/// A filter shown inside the search box: "from:" in the accent colour,
/// then its value, with ✕.
private struct TokenChip: View {
    let key: String
    let value: String
    let remove: () -> Void
    @Environment(ChatStore.self) private var store

    var body: some View {
        HStack(spacing: 3) {
            Text(key).font(.subheadline.weight(.bold)).foregroundStyle(store.palette.accent)
            Text(value).font(.subheadline.weight(.medium)).foregroundStyle(store.palette.textStrong).lineLimit(1)
            Button(action: remove) {
                Icon("close", size: 14).foregroundStyle(store.palette.textMuted)
                    .frame(width: 18, height: 18)
            }
            .accessibilityLabel("Remove \(key) \(value)")
        }
        .padding(.leading, 8)
        .padding(.trailing, 3)
        .padding(.vertical, 3)
        .background(store.palette.accent.opacity(0.2), in: Capsule())
        .transition(.scale.combined(with: .opacity))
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
                Icon(icon, size: 16)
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
                        IconLabel(a.name, icon: a.isImage ? "image" : a.isVideo ? "movie" : "attach_file", size: 15, spacing: 5)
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
