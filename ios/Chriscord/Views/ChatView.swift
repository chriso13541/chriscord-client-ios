import SwiftUI

struct ChatView: View {
    let board: Board
    @Environment(ChatStore.self) private var store
    @State private var draft = ""
    @State private var replyingTo: Message?
    @State private var lastTypingSent = Date.distantPast
    @FocusState private var composerFocused: Bool
    /// Older messages only load once you've scrolled yourself — never on
    /// their own as the list lays out (that chain-loaded the whole history
    /// and froze the app).
    @State private var userScrolled = false

    var body: some View {
        VStack(spacing: 0) {
            messageList
            composer
        }
        .background(ThemeBackground(kind: .chat))
        .toolbarBackground(store.palette.bgDark.opacity(0.92), for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .navigationTitle("#\(board.name)")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { store.open(board) }
        .onDisappear { store.close(board) }
    }

    // MARK: Messages

    private var messageList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if store.loadingOlder {
                    ProgressView().frame(maxWidth: .infinity).padding()
                } else if store.historyLoaded && store.reachedTop {
                    ChannelStart(name: board.name)
                }
                ForEach(Array(store.messages.enumerated()), id: \.element.id) { index, message in
                    MessageRow(message: message,
                               showHeader: showsHeader(at: index),
                               onReply: { replyingTo = message; composerFocused = true })
                }
            }
            .padding(.bottom, 8)
        }
        .defaultScrollAnchor(.bottom)
        .scrollDismissesKeyboard(.interactively)
        .onScrollPhaseChange { _, phase in
            if phase == .interacting { userScrolled = true }
        }
        .onScrollGeometryChange(for: Bool.self) { geo in
            geo.contentOffset.y + geo.contentInsets.top < 600 // within ~a screen of the top
        } action: { _, nearTop in
            guard nearTop, userScrolled, store.historyLoaded, !store.reachedTop else { return }
            Task { await store.loadOlder() }
        }
        .overlay {
            if !store.historyLoaded { ProgressView() }
        }
    }

    /// Discord-style grouping: a new header when the author changes or after a pause.
    private func showsHeader(at index: Int) -> Bool {
        guard index > 0 else { return true }
        let m = store.messages[index], prev = store.messages[index - 1]
        if m.kind == "join" || prev.kind == "join" { return true }
        if m.reply != nil { return true }
        return m.username != prev.username || m.date.timeIntervalSince(prev.date) > 7 * 60
    }

    // MARK: Composer

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !store.typingUsers.isEmpty {
                Text(typingText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
            }
            if let replyingTo {
                HStack {
                    Image(systemName: "arrowshape.turn.up.left.fill").font(.caption)
                    Text("Replying to **\(replyingTo.displayName)**").font(.caption)
                    Spacer()
                    Button { self.replyingTo = nil } label: { Image(systemName: "xmark.circle.fill") }
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
            }
            HStack(alignment: .bottom, spacing: 10) {
                TextField("Message #\(board.name)", text: $draft, axis: .vertical)
                    .lineLimit(1...6)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(store.palette.bgMid, in: RoundedRectangle(cornerRadius: 20))
                    .foregroundStyle(store.palette.text)
                    .focused($composerFocused)
                    .onChange(of: draft) { _, new in noteTyping(new) }
                Button(action: send) {
                    Image(systemName: "arrow.up.circle.fill").font(.system(size: 32))
                }
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 12)
        }
        .padding(.vertical, 8)
        .background(store.palette.bgDark.opacity(store.appearance.image == nil ? 1 : 0.85))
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
        guard !text.isEmpty else { return }
        let reply = replyingTo?.id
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

private struct ChannelStart: View {
    let name: String
    @Environment(ChatStore.self) private var store
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: "number")
                .font(.title)
                .frame(width: 56, height: 56)
                .background(store.palette.bgMid, in: Circle())
            Text("Welcome to #\(name)!").font(.title2.bold())
            Text("This is the start of the channel.").foregroundStyle(.secondary)
        }
        .padding(16)
    }
}
