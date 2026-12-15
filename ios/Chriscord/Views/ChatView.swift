import SwiftUI
import UIKit

struct ChatView: View {
    let board: Board
    /// Shows the servers and channels (the menu button; swiping does too).
    var openDrawer: () -> Void = {}
    /// The drawer's being swiped open, or is open: no keyboard then.
    var drawerShowing = false
    @Environment(ChatStore.self) private var store
    @State private var draft = ""
    @State private var replyingTo: Message?
    @State private var lastTypingSent = Date.distantPast
    @State private var composerFocused = false
    /// Where the caret is in the message box, and where to put it next.
    @State private var caret = 0
    @State private var caretRequest: Int?
    /// Older messages only load once you've scrolled yourself — never on
    /// their own as the list lays out (that chain-loaded the whole history
    /// and froze the app).
    @State private var userScrolled = false
    /// The oldest message on screen: older ones load while there are still
    /// plenty above it, not once you've hit the top. Not @State: it changes
    /// constantly while scrolling, and redrawing the chat for each change
    /// made scrolling stick.
    @State private var visible = VisibleTop()
    /// Scrolled more than 70 messages up from the newest (Jump to present
    /// shows), and how many new ones have come in below meanwhile.
    @State private var farFromBottom = false
    /// Scrolling turned off for a moment, to stop a flick (see olderPrepended).
    @State private var holdScroll = false
    @State private var newBelow = 0
    /// Keeps a jumped-to message centred while the rows around it settle.
    @State private var jumpTask: Task<Void, Never>?
    @State private var attaching = false
    @State private var editing: Message?
    @State private var sharing: ShareItem?
    @State private var pickingEmoji = false
    @State private var showingMembers = false
    @State private var searching = false
    /// Search opened from the channel's sheet: with in:#this-channel set.
    @State private var searchInChannel = false
    /// What's wrong with the plugin command you tried to send.
    @State private var commandError: String?
    @State private var showingPlugins = false

    var body: some View {
        // The composer sits in the list's bottom inset rather than under it
        // in a stack: as it grows a line, the list's frame stays put (only
        // its inset changes, pinned to the bottom), so the messages don't
        // get laid out again mid-keystroke and jump off the screen.
        messageList
            .safeAreaInset(edge: .bottom, spacing: 0) { composer }
            .onChange(of: covered) { _, now in
                if now { composerFocused = false }
            }
        .background(ThemeBackground(kind: .chat))
        // Chriscord's own header instead of iOS's glass bar.
        .safeAreaInset(edge: .top, spacing: 0) { header }
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $showingMembers) {
            ChannelSheet(board: board,
                         onSearch: {
                             showingMembers = false
                             DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { // once the sheet's down
                                 searchInChannel = true
                                 searching = true
                             }
                         },
                         onJump: { m in
                             showingMembers = false
                             DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { store.jump(to: m.id, board: board) }
                         })
        }
        .fullScreenCover(isPresented: $searching) { SearchView(board: board, inChannel: searchInChannel) }
        .sheet(isPresented: $showingPlugins) {
            PluginsSheet { plugin in
                // Its commands: "/<id> " in the message box, ready to go on.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { // once the sheet's down
                    draft = "/\(plugin.id) "
                    composerFocused = true
                }
            }
        }
        .overlay {
            if let target = store.actionTarget {
                MessageActionsOverlay(
                    message: target,
                    onReply: { replyingTo = $0; composerFocused = true },
                    onEdit: { editing = $0 },
                    onShare: { sharing = ShareItem(url: $0) })
                .id(target.id)
            }
        }
        .sheet(item: $editing) { EditMessageSheet(message: $0) }
        // "See Profile" from the long-press menu, or tapping someone's picture.
        .sheet(item: Binding(get: { store.profileRequest.map(ProfileTarget.init) },
                             set: { store.profileRequest = $0?.id })) { ProfileSheet(username: $0.id) }
        // Tapping a reaction: who reacted with what.
        .sheet(item: Binding(get: { store.reactionsRequest }, set: { store.reactionsRequest = $0 })) {
            ReactionsSheet(messageID: $0.messageID, start: $0.emoji)
        }
        .sheet(item: $sharing) { ActivityView(items: [$0.url]) }
        .sheet(isPresented: $pickingEmoji) {
            EmojiPicker(onPick: { e in
                if e.hasPrefix("c:"), let em = store.customEmojis[String(e.dropFirst(2)).lowercased()] {
                    draft += (draft.isEmpty || draft.hasSuffix(" ") ? "" : " ") + ":\(em.name): "
                } else {
                    draft += e
                }
            }, onSticker: store.can(Perm.send) ? { st in
                let reply = replyingTo?.id
                replyingTo = nil
                Task { await store.sendSticker(st, replyTo: reply) }
            } : nil)
        }
        .onAppear {
            store.open(board)
            // Just before older messages go in above: note where you are,
            // measured from the bottom (see keepPlace).
            let box = visible
            store.beforeOlderPrepend = { box.noteDistanceFromBottom() }
            store.beforeOlderPrependBoard = board.id
        }
        .onDisappear {
            jumpTask?.cancel()
            // (Unless the next channel's chat has already set its own.)
            if store.beforeOlderPrependBoard == board.id { store.beforeOlderPrepend = nil }
            store.close(board)
        }
    }

    // MARK: Header

    /// Servers and channels, the channel name (tap: its members, like
    /// Discord), search.
    private var header: some View {
        HStack(spacing: 10) {
            CircleButton(icon: "menu", label: "Servers and channels", action: openDrawer)
            Spacer(minLength: 0)
            Button { showingMembers = true } label: {
                HStack(spacing: 4) {
                    Text("#").foregroundStyle(store.palette.textMuted)
                    Text(board.name).foregroundStyle(store.palette.textStrong).lineLimit(1)
                    Icon("chevron_right", size: 18)
                        .foregroundStyle(store.palette.textMuted)
                }
                .font(.headline)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .contentShape(Capsule())
            }
            .buttonStyle(ChromePressStyle())
            .accessibilityLabel("#\(board.name), show members")
            Spacer(minLength: 0)
            if !store.plugins.isEmpty {
                // The server's plugins, and each one's panel (the desktop's
                // puzzle piece).
                CircleButton(icon: "extension", label: "Plugins") { showingPlugins = true }
            }
            CircleButton(icon: "search", label: "Search") {
                searchInChannel = false
                searching = true
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(store.palette.bgDark.opacity(store.appearance.image == nil ? 1 : 0.9).ignoresSafeArea(edges: .top))
        .overlay(alignment: .bottom) { Rectangle().fill(store.palette.border).frame(height: 1) }
    }

    /// Something you don't type into is over the chat, in the app's own
    /// layout rather than a sheet (iOS puts the keyboard away for those by
    /// itself): the drawer, the call screen, the microphone question. The
    /// keyboard goes down, and stays down until you tap the box again.
    private var covered: Bool {
        let call = store.call
        return drawerShowing || (call.inCall && call.presented) || call.micExplain || call.micDenied
    }

    // MARK: Messages

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if store.historyLoaded && store.reachedTop {
                        ChannelStart(name: board.name)
                    } else if store.historyLoaded {
                        // More above: placeholder messages, gently pulsing,
                        // so the top never looks like the channel's start.
                        // Usually the real ones are in before you get here.
                        OlderPlaceholder(failed: store.olderFailed) {
                            Task { await store.loadOlder() }
                        }
                    }
                    // Worked out from one copy of the list: reading the store
                    // by position from inside a row crashed when the list
                    // changed under it (switching channels or servers).
                    ForEach(store.messageRows) { row in
                        MessageRow(message: row.message,
                                   showHeader: row.header,
                                   onReply: { replyingTo = row.message; composerFocused = true })
                    }
                    if store.loadingNewer {
                        Spinner(size: 22).frame(maxWidth: .infinity).padding()
                    }
                }
                .padding(.bottom, 8)
                .scrollTargetLayout()
                // Finds the UIKit scroll view underneath (keepPlace needs it).
                .background(ScrollViewFinder { [visible] in visible.scrollView = $0 })
            }
            .defaultScrollAnchor(.bottom)
            // Spelled out: when the content changes size (older messages
            // going in above, rows measured as they come on screen), what's
            // at the bottom stays put, so nothing on screen moves.
            .defaultScrollAnchor(.bottom, for: .sizeChanges)
            // Which messages are on screen: loading older ones starts when
            // the oldest showing is within 25 of the top of what's loaded
            // (about a page ahead), so scrolling up doesn't hit a wall.
            .onScrollTargetVisibilityChange(idType: String.self, threshold: 0.01) { ids in
                // Message ids (UUIDv7) sort oldest first, like the list.
                // More than 70 messages below the newest one on screen:
                // Jump to present shows. (Only set when it flips.)
                // Rows just deleted can still be in the list of what's on
                // screen for a moment (deleting a tall picture at the bottom
                // flashed the button): only messages still loaded count, and
                // with none of them on screen yet, nothing changes.
                let tail = Set(store.messages.suffix(71).map(\.id))
                let far: Bool?
                if ids.contains(where: { tail.contains($0) }) {
                    far = false
                } else {
                    let onScreen = Set(ids)
                    far = store.messages.contains(where: { onScreen.contains($0.id) }) ? true : nil
                }
                if let far, far != farFromBottom {
                    farFromBottom = far
                    if !far { newBelow = 0 }
                }
                let top = ids.min()
                guard top != visible.id else { return }
                visible.id = top
                loadOlderIfNear()
            }
            // Older messages went in above: keep your place. The scroll
            // view keeps its distance from the top, so without this you
            // land at the top of the new messages — near the top of what's
            // loaded again, which loads the next page, and so on: the
            // teleport up through the history. (SwiftUI's own bottom
            // anchoring didn't catch the first page into a channel, and
            // scrolling back to the message you were on by its id missed,
            // since the new rows' heights are only guesses until they're
            // drawn.) So it's done in UIKit, by distance from the bottom,
            // which the new rows above don't change: exact whatever they
            // measure. Done again a moment later in case the list was laid
            // out in two passes; it's the same distance, so it never moves
            // you twice.
            //
            // A flick still coasting is stopped there too, and no more pages
            // load until you scroll again: one page per flick.
            .onChange(of: store.olderPrepended) { _, _ in
                let box = visible
                DispatchQueue.main.async { box.keepPlace() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { box.keepPlace(); box.forgetPlace() }
                guard visible.phase == .decelerating else { return }
                holdScroll = true
                visible.waitForNewScroll = true
                // Long enough to be drawn with scrolling off (which is what stops it).
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { holdScroll = false }
            }
            // A page arrived: if you're still near the top (it was a short
            // one), keep going.
            .onChange(of: store.loadingOlder) { _, loading in
                if !loading { loadOlderIfNear() }
            }
            // The network's back after loading failed: try again.
            .onChange(of: store.network.generation) { _, _ in
                if store.olderFailed { Task { await store.loadOlder() } }
            }
            .scrollDismissesKeyboard(.interactively)
            // A tap anywhere in the messages puts the keyboard away (alongside
            // whatever the tap does: a picture still opens, a name still
            // shows their profile).
            .simultaneousGesture(TapGesture().onEnded {
                if composerFocused { composerFocused = false }
            })
            .onScrollPhaseChange { _, phase in
                visible.phase = phase
                if phase == .interacting {
                    userScrolled = true
                    visible.waitForNewScroll = false
                    jumpTask?.cancel() // you've taken over
                }
            }
            .scrollDisabled(holdScroll)
            .onScrollGeometryChange(for: Bool.self) { geo in
                // within ~a screen of the bottom
                geo.contentOffset.y + geo.containerSize.height > geo.contentSize.height - 600
            } action: { _, nearBottom in
                guard nearBottom, userScrolled, !store.viewingLive else { return }
                Task { await store.loadNewer() }
            }
            // New messages arriving while you're scrolled up: counted on the button.
            .onChange(of: store.messages.last?.id) { old, new in
                guard farFromBottom, store.viewingLive, old != nil, new != old else { return }
                newBelow += 1
            }
            // After a jump: bring the message to the middle.
            .onChange(of: store.highlightID) { _, id in
                guard let id else { return }
                userScrolled = false // no loading older/newer while it settles
                jumpTask?.cancel()
                jumpTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeInOut(duration: 0.25)) { proxy.scrollTo(id, anchor: .center) }
                    // The list only measures rows as they come on screen, so
                    // the first time into an old stretch the rows above it
                    // are guesses, and the message moves as they're measured.
                    // Keep it centred for a second, until it stops moving.
                    for _ in 0..<7 {
                        try? await Task.sleep(nanoseconds: 150_000_000)
                        guard !Task.isCancelled else { return }
                        proxy.scrollTo(id, anchor: .center)
                    }
                    userScrolled = true
                }
            }
            // After sending (or Jump to present): down to the newest.
            .onChange(of: store.scrollToLatest) { _, _ in
                guard let last = store.messages.last?.id else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo(last, anchor: .bottom) }
                }
            }
            .overlay {
                if !store.historyLoaded { Spinner(size: 28) }
            }
            .overlay(alignment: .bottom) {
                if !store.viewingLive || farFromBottom {
                    Button {
                        if store.viewingLive {
                            // The newest messages are loaded: just go there.
                            // Straight there rather than animating through
                            // everything in between, then once more after
                            // the rows on the way are measured.
                            guard let last = store.messages.last?.id else { return }
                            userScrolled = false
                            proxy.scrollTo(last, anchor: .bottom)
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(last, anchor: .bottom) }
                                userScrolled = true
                            }
                            newBelow = 0
                        } else {
                            store.jumpToPresent()
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Icon("arrow_downward", size: 16)
                            Text(newBelow > 0 ? "Jump to present · \(newBelow) new" : "Jump to present")
                                .font(.subheadline.weight(.semibold))
                                .monospacedDigit()
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(store.palette.accent, in: Capsule())
                        .shadow(color: .black.opacity(0.3), radius: 8, y: 3)
                    }
                    .buttonStyle(ChromePressStyle())
                    .padding(.bottom, 10)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.spring(response: 0.35, dampingFraction: 0.85), value: !store.viewingLive || farFromBottom)
        }
    }

    /// Loads older messages if the oldest on screen is within 25 of the top
    /// of what's loaded — only after you've scrolled yourself (never on
    /// its own as the list lays out), and not while a try has just failed
    /// (the placeholder's "Try again", or the network coming back, does that).
    private func loadOlderIfNear() {
        guard userScrolled, store.historyLoaded, !store.reachedTop, !store.loadingOlder, !store.olderFailed,
              Date().timeIntervalSince(visible.lastLoad) > 0.4, !visible.waitForNewScroll,
              let id = visible.id, store.messages.prefix(25).contains(where: { $0.id == id }) else { return }
        visible.lastLoad = Date()
        Task { await store.loadOlder() }
    }


    // MARK: Composer

    /// "@" and the start of a name just before the caret: who to suggest.
    /// `start` is where the "@" is (UTF-16 offset).
    private var mentionQuery: (start: Int, query: String)? {
        guard command == nil, composerFocused else { return nil }
        let ns = draft as NSString
        let before = ns.substring(to: min(caret, ns.length))
        let b = before as NSString
        guard let m = Self.mentionTyping.firstMatch(in: before, range: NSRange(location: 0, length: b.length)) else { return nil }
        return (m.range(at: 2).location - 1, b.substring(with: m.range(at: 2)))
    }
    private static let mentionTyping = try! NSRegularExpression(pattern: "(^|[\\s(])@([^\\s@]{0,32})$")

    /// Puts "@username " in place of what's been typed of it.
    private func pickMention(_ user: String) {
        guard let m = mentionQuery else { return }
        let ns = draft as NSString
        let end = min(caret, ns.length)
        let insert = "@" + user + " "
        draft = ns.replacingCharacters(in: NSRange(location: m.start, length: end - m.start), with: insert)
        let at = m.start + (insert as NSString).length
        caret = at
        caretRequest = at
    }

    /// The message box read as a plugin command ("/music play …"), if it is one.
    private var command: ParsedPluginCommand? {
        ParsedPluginCommand.parse(draft, plugins: store.plugins)
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let reply = store.pluginReply, !reply.inPanel {
                PluginReplyView(reply: reply)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let command {
                PluginSuggestView(parsed: command, draft: $draft, error: commandError)
                    .transition(.opacity)
            } else if let m = mentionQuery {
                let matches = store.mentionMatches(m.query)
                if !matches.isEmpty {
                    MentionSuggestView(query: m.query, matches: matches) { pickMention($0) }
                        .transition(.opacity)
                }
            }
            if !store.typingUsers.isEmpty {
                Text(typingText)
                    .font(.caption)
                    .foregroundStyle(store.palette.textMuted)
                    .padding(.horizontal, 16)
            }
            if let replyingTo {
                // The desktop's "Replying to" bar above the box.
                HStack(spacing: 8) {
                    Icon("reply", size: 16).foregroundStyle(store.palette.textMuted)
                    Text("Replying to **\(replyingTo.displayName)**")
                        .font(.caption)
                        .foregroundStyle(store.palette.text)
                    Spacer()
                    Button { self.replyingTo = nil } label: {
                        Icon("cancel", size: 18).foregroundStyle(store.palette.textMuted)
                    }
                    .buttonStyle(ChromePressStyle())
                    .accessibilityLabel("Cancel reply")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(store.palette.bgMid, in: RoundedRectangle(cornerRadius: 10))
                .padding(.horizontal, 12)
            }
            if !store.pending.isEmpty { pendingStrip }
            HStack(alignment: .bottom, spacing: 10) {
                if store.can(Perm.attach) {
                    Button { attaching = true } label: {
                        Icon("add", size: 22)
                            .foregroundStyle(store.palette.text)
                            .frame(width: 36, height: 36)
                            .background(store.palette.bgMid, in: Circle())
                    }
                    .accessibilityLabel("Attach photos, videos or files")
                }
                // Takes pasted pictures too (a copied screenshot, say): they attach.
                ComposerTextView(text: $draft, focused: $composerFocused,
                                 placeholder: "Message #\(board.name)",
                                 textColor: store.palette.text, placeholderColor: store.palette.textMuted,
                                 tint: store.palette.accent, canFocus: !covered,
                                 onCaret: { caret = $0 }, caretRequest: $caretRequest) { store.attach(pasted: $0) }
                    .padding(.leading, 14)
                    .padding(.trailing, 40)
                    .padding(.vertical, 9)
                    .overlay(alignment: .bottomTrailing) {
                        Button { pickingEmoji = true } label: {
                            Icon("mood", size: 24)
                                .foregroundStyle(store.palette.textMuted)
                                .frame(width: 36, height: 36)
                        }
                        .accessibilityLabel("Emoji")
                    }
                    .background(store.palette.bgMid, in: RoundedRectangle(cornerRadius: 20))
                    .overlay {
                        // A command: outlined, like the desktop's box.
                        if command != nil {
                            RoundedRectangle(cornerRadius: 20).strokeBorder(store.palette.accent.opacity(0.7), lineWidth: 1)
                        }
                    }
                    .onChange(of: draft) { _, new in
                        commandError = nil
                        if command == nil { noteTyping(new) } // a command isn't chat (yet)
                    }
                // The desktop's send button: its paper plane, on the accent.
                Button(action: send) {
                    Icon("send", size: 20)
                        .foregroundStyle(canSend ? .white : store.palette.textMuted)
                        .frame(width: 38, height: 38)
                        .background(canSend ? store.palette.accent : store.palette.bgMid, in: Circle())
                        .animation(.easeOut(duration: 0.15), value: canSend)
                }
                .buttonStyle(ChromePressStyle())
                .disabled(!canSend)
                .accessibilityLabel("Send")
            }
            .padding(.horizontal, 12)
        }
        .padding(.vertical, 8)
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: store.pluginReply)
        .background(store.palette.bgDark.opacity(store.appearance.image == nil ? 1 : 0.85))
        .sheet(isPresented: $attaching) {
            AttachmentTray(onPickAssets: { store.attach(assets: $0) },
                           onPickItems: { store.attach(items: $0) },
                           onPickFiles: { store.attach(files: $0) })
        }
    }

    /// Text, or at least one attachment — and nothing still on its way up.
    private var canSend: Bool {
        let hasText = !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasFiles = store.pending.contains { $0.state == .done }
        return (hasText || hasFiles) && !store.uploading
    }

    /// What's attached to the next message, with upload progress.
    private var pendingStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(store.pending) { p in
                    PendingChip(item: p) { store.removePending(p) }
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 2)
        }
    }

    private var typingText: String {
        let names = store.typingUsers.sorted()
        switch names.count {
        case 1: return "\(names[0]) is typing…"
        case 2: return "\(names[0]) and \(names[1]) are typing…"
        default: return "Several people are typing…"
        }
    }

    private func noteTyping(_ text: String) {
        if text.isEmpty {
            store.setTyping(false)
            lastTypingSent = .distantPast
        } else if Date().timeIntervalSince(lastTypingSent) > 4 {
            store.setTyping(true)
            lastTypingSent = Date()
        }
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canSend else { return }
        // "/music play lofi": to the plugin (and posted in the channel too).
        if let cmd = ParsedPluginCommand.parse(text, plugins: store.plugins) {
            Task {
                if let why = await store.sendPluginCommand(cmd, typed: text) {
                    withAnimation(.easeOut(duration: 0.15)) { commandError = why }
                } else {
                    if !store.viewingLive { store.jumpToPresent() }
                    draft = ""
                    replyingTo = nil
                    commandError = nil
                }
            }
            return
        }
        let reply = replyingTo?.id
        if !store.viewingLive { store.jumpToPresent() } // sending takes you back to the latest
        draft = ""
        replyingTo = nil
        store.setTyping(false)
        lastTypingSent = .distantPast
        Task {
            if !(await store.send(text, replyTo: reply)), draft.isEmpty {
                draft = text // didn't go: give it back rather than lose it
            }
        }
    }
}

/// The oldest message on screen (a box, so changing it doesn't redraw).
final class VisibleTop {
    var id: String?
    /// The chat's UIKit scroll view, and how far from the bottom of its
    /// content you were just before older messages went in above.
    weak var scrollView: UIScrollView?
    private var fromBottom: CGFloat?

    func noteDistanceFromBottom() {
        guard let sv = scrollView else { return }
        fromBottom = sv.contentSize.height - sv.contentOffset.y
    }

    /// Back to the same distance from the bottom (whatever went in above).
    func keepPlace() {
        guard let sv = scrollView, let d = fromBottom else { return }
        sv.layoutIfNeeded()
        let y = max(-sv.adjustedContentInset.top, sv.contentSize.height - d)
        if abs(sv.contentOffset.y - y) > 0.5 {
            sv.contentOffset.y = y
        }
    }

    func forgetPlace() { fromBottom = nil }
    /// What the scrolling's doing: finger on (.interacting), coasting
    /// after a flick (.decelerating), still (.idle)…
    var phase: ScrollPhase = .idle
    /// A flick was stopped where a page went in: none more until a new scroll.
    var waitForNewScroll = false
    /// When the last older page was asked for (no more than one per 0.4 s).
    var lastLoad = Date.distantPast
}

/// Finds the UIScrollView a SwiftUI ScrollView is drawn with (from a view
/// inside its content), for what SwiftUI can't do itself.
private struct ScrollViewFinder: UIViewRepresentable {
    let found: (UIScrollView) -> Void

    func makeUIView(context: Context) -> Probe {
        let v = Probe()
        v.found = found
        v.isUserInteractionEnabled = false
        return v
    }

    func updateUIView(_ v: Probe, context: Context) { v.found = found }

    final class Probe: UIView {
        var found: ((UIScrollView) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            var v = superview
            while let current = v, !(current is UIScrollView) { v = current.superview }
            if let sv = v as? UIScrollView { found?(sv) }
        }
    }
}

/// The top of the list while there's more above: a few placeholder
/// messages under a spinner — or, if loading failed, a way to try again.
/// (Not pulsing: an animation that never stops, inside the list, kept the
/// whole list busy while scrolling.)
private struct OlderPlaceholder: View {
    let failed: Bool
    let retry: () -> Void
    @Environment(ChatStore.self) private var store

    var body: some View {
        let p = store.palette
        VStack(alignment: .leading, spacing: 18) {
            if !failed {
                Spinner(size: 18).frame(maxWidth: .infinity)
            }
            if failed {
                VStack(spacing: 8) {
                    Text(store.network.online ? "Couldn’t load older messages" : "Older messages will load when you’re back online")
                        .font(.footnote)
                        .foregroundStyle(p.textMuted)
                        .multilineTextAlignment(.center)
                    if store.network.online {
                        Button("Try again", action: retry).buttonStyle(.chriscord(.ghost))
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }
            ForEach(0..<3, id: \.self) { i in
                HStack(alignment: .top, spacing: 12) {
                    Circle().fill(p.bgLight).frame(width: 40, height: 40)
                    VStack(alignment: .leading, spacing: 8) {
                        Capsule().fill(p.bgLight).frame(width: [90, 120, 70][i], height: 11)
                        Capsule().fill(p.bgMid).frame(width: [220, 160, 250][i], height: 10)
                        if i != 1 { Capsule().fill(p.bgMid).frame(width: [140, 0, 190][i], height: 10) }
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .opacity(failed ? 0.5 : 0.7)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(failed ? "Couldn’t load older messages" : "Loading older messages")
    }
}

private struct ChannelStart: View {
    let name: String
    @Environment(ChatStore.self) private var store
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Icon("tag", size: 36)
                .foregroundStyle(store.palette.textStrong)
                .frame(width: 64, height: 64)
                .background(store.palette.bgMid, in: Circle())
            Text("Welcome to #\(name)!").font(.title2.weight(.heavy)).foregroundStyle(store.palette.textStrong)
            Text("This is the start of the channel.").foregroundStyle(store.palette.textMuted)
        }
        .padding(16)
    }
}

/// One attachment waiting to go: its thumbnail, a progress ring while it
/// converts and uploads, and ✕ to take it off.
private struct PendingChip: View {
    let item: PendingAttachment
    let remove: () -> Void
    @Environment(ChatStore.self) private var store

    var body: some View {
        ZStack(alignment: .topTrailing) {
            ZStack {
                RoundedRectangle(cornerRadius: 10).fill(store.palette.bgMid)
                Group {
                    if let thumb = item.thumbnail {
                        Image(uiImage: thumb).resizable().scaledToFill()
                    } else {
                        VStack(spacing: 4) {
                            Icon(item.isVideo ? "video_file" : "draft", size: 22)
                            Text(item.name).font(.system(size: 9)).lineLimit(2).multilineTextAlignment(.center)
                        }
                        .foregroundStyle(store.palette.textMuted)
                        .padding(4)
                    }
                }
                .blur(radius: item.spoiler ? 10 : 0, opaque: item.thumbnail != nil) // marked as a spoiler: as it'll be seen
                if item.spoiler && item.state == .done {
                    Text("SPOILER")
                        .font(.system(size: 8, weight: .bold))
                        .kerning(0.3)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 3)
                        .background(Color.black.opacity(0.55), in: Capsule())
                }
                switch item.state {
                case .preparing:
                    Color.black.opacity(0.45)
                    Spinner(size: 22, color: .white)
                case .uploading:
                    Color.black.opacity(0.45)
                    ZStack {
                        Circle().stroke(.white.opacity(0.3), lineWidth: 3)
                        Circle().trim(from: 0, to: item.progress).stroke(.white, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .animation(.linear(duration: 0.2), value: item.progress)
                    }
                    .frame(width: 26, height: 26)
                case .done:
                    if item.isVideo {
                        Icon("play_arrow", size: 20).foregroundStyle(.white).shadow(radius: 2)
                    }
                case .failed(let why):
                    Color.ccRed.opacity(0.6)
                    Icon("error", size: 22).foregroundStyle(.white)
                        .onTapGesture { store.notice = "\(item.name): \(why)" }
                }
            }
            .frame(width: 64, height: 64)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            // Spoiler on/off: the eye (or holding it).
            .overlay(alignment: .bottomLeading) {
                Button { store.togglePendingSpoiler(item) } label: {
                    Icon(item.spoiler ? "visibility_off" : "visibility", size: 12)
                        .foregroundStyle(.white)
                        .frame(width: 20, height: 20)
                        .background(item.spoiler ? store.palette.accent : Color.black.opacity(0.6), in: Circle())
                }
                .padding(3)
                .accessibilityLabel(item.spoiler ? "Spoiler on" : "Spoiler off")
                .accessibilityHint(item.spoiler ? "Sends it uncovered" : "Sends it covered until tapped")
            }
            .contextMenu {
                Button { store.togglePendingSpoiler(item) } label: {
                    Label(item.spoiler ? "Remove Spoiler" : "Mark as Spoiler", systemImage: item.spoiler ? "eye" : "eye.slash")
                }
                Button(role: .destructive, action: remove) { Label("Remove", systemImage: "trash") }
            }

            Button(action: remove) {
                Icon("close", size: 14)
                    .foregroundStyle(.white)
                    .frame(width: 22, height: 22)
                    .background(Color.black.opacity(0.75), in: Circle())
                    .overlay(Circle().strokeBorder(.white.opacity(0.3), lineWidth: 1))
            }
            .offset(x: 6, y: -6)
        }
        .padding(.top, 6)
        .padding(.trailing, 6)
    }
}
