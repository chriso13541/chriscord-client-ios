import SwiftUI
import UIKit
import ImageIO

// MARK: - Images

/// A custom emoji's or sticker's picture: a still (for inline text) and,
/// for animated ones, the moving version.
struct EmojiArt {
    let still: UIImage
    let animated: UIImage?
}

/// Emoji and sticker pictures, decoded once. (The Go core keeps the files
/// on disk, so after the first time they don't touch the network.)
@MainActor
final class EmojiImages {
    static let shared = EmojiImages()
    private var art: [String: EmojiArt] = [:]
    private var failed: Set<String> = []
    private var inFlight: [String: Task<EmojiArt?, Never>] = [:]
    private var inline: [String: UIImage] = [:]

    func cached(_ id: String, sticker: Bool = false) -> EmojiArt? { art[key(id, sticker)] }

    private func key(_ id: String, _ sticker: Bool) -> String { (sticker ? "s:" : "e:") + id.lowercased() }

    func load(_ id: String, sticker: Bool = false, core: Core) async -> EmojiArt? {
        let k = key(id, sticker)
        if let a = art[k] { return a }
        if failed.contains(k) { return nil }
        if let t = inFlight[k] { return await t.value }
        let t = Task<EmojiArt?, Never> {
            let data = try? await background { try (sticker ? core.c.stickerImage(id) : core.c.emojiImage(id)) }
            guard let data else { return nil }
            return await Task.detached { EmojiImages.decode(data) }.value
        }
        inFlight[k] = t
        let a = await t.value
        inFlight[k] = nil
        if let a { art[k] = a } else { failed.insert(k) }
        return a
    }

    /// A still sized to sit in a line of text.
    func inlineImage(_ id: String, height: CGFloat) -> UIImage? {
        let k = "\(id.lowercased())@\(Int(height))"
        if let img = inline[k] { return img }
        guard let still = art[key(id, false)]?.still else { return nil }
        let w = max(1, still.size.width / max(1, still.size.height) * height)
        let img = UIGraphicsImageRenderer(size: CGSize(width: w, height: height)).image { _ in
            still.draw(in: CGRect(x: 0, y: 0, width: w, height: height))
        }
        inline[k] = img
        return img
    }

    func clear() {
        art = [:]; failed = []; inline = [:]
    }

    /// GIF, APNG and animated WebP all come through ImageIO's frames.
    nonisolated static func decode(_ data: Data) -> EmojiArt? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let count = CGImageSourceGetCount(src)
        let opts = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let first = CGImageSourceCreateImageAtIndex(src, 0, opts) else { return nil }
        let still = UIImage(cgImage: first)
        guard count > 1 else { return EmojiArt(still: still, animated: nil) }
        var frames: [UIImage] = []
        var total = 0.0
        for i in 0..<min(count, 300) {
            guard let cg = CGImageSourceCreateImageAtIndex(src, i, opts) else { continue }
            frames.append(UIImage(cgImage: cg))
            total += frameDelay(src, i)
        }
        return EmojiArt(still: still, animated: UIImage.animatedImage(with: frames, duration: max(total, 0.1)))
    }

    nonisolated private static func frameDelay(_ src: CGImageSource, _ i: Int) -> Double {
        guard let props = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any] else { return 0.1 }
        for dictKey in [kCGImagePropertyGIFDictionary, kCGImagePropertyPNGDictionary, kCGImagePropertyWebPDictionary] {
            if let d = props[dictKey] as? [CFString: Any] {
                let unclamped = (d[kCGImagePropertyGIFUnclampedDelayTime] ?? d[kCGImagePropertyAPNGUnclampedDelayTime]
                                 ?? d[kCGImagePropertyWebPUnclampedDelayTime]) as? Double
                let delay = (d[kCGImagePropertyGIFDelayTime] ?? d[kCGImagePropertyAPNGDelayTime]
                             ?? d[kCGImagePropertyWebPDelayTime]) as? Double
                let v = unclamped ?? delay ?? 0.1
                return v < 0.02 ? 0.1 : v // browsers treat ~0 as 100ms too
            }
        }
        return 0.1
    }
}

/// Plays an animated picture (UIImageView does this best).
struct AnimatedImage: UIViewRepresentable {
    let image: UIImage
    /// .scaleAspectFill to cover the frame (a round profile picture).
    var contentMode: UIView.ContentMode = .scaleAspectFit
    func makeUIView(context: Context) -> UIImageView {
        let v = UIImageView()
        v.contentMode = contentMode
        v.clipsToBounds = true
        v.setContentHuggingPriority(.defaultLow, for: .horizontal)
        v.setContentHuggingPriority(.defaultLow, for: .vertical)
        v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        v.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        return v
    }
    func updateUIView(_ v: UIImageView, context: Context) {
        if v.image !== image { v.image = image }
        if image.images != nil, !v.isAnimating { v.startAnimating() }
    }
}

/// One custom emoji (moving if it's animated), or ":name:" if it's gone.
struct EmojiView: View {
    let id: String
    var name: String = ""
    var size: CGFloat = 22
    var animate = true
    @Environment(ChatStore.self) private var store
    @State private var art: EmojiArt?

    var body: some View {
        Group {
            if let art {
                if animate, let moving = art.animated {
                    AnimatedImage(image: moving)
                } else {
                    Image(uiImage: art.still).resizable().scaledToFit()
                }
            } else if !name.isEmpty && store.customEmojis[id.lowercased()] == nil {
                Text(":\(name):").font(.system(size: size * 0.5)).foregroundStyle(store.palette.textMuted)
            } else {
                Color.clear
            }
        }
        .frame(width: size, height: size)
        .task(id: id) {
            if let cached = EmojiImages.shared.cached(id) {
                art = cached
            } else {
                art = await EmojiImages.shared.load(id, core: store.core)
            }
        }
    }
}

/// A reaction's emoji: a character, or a server one ("c:<id>").
struct ReactionGlyph: View {
    let emoji: String
    var size: CGFloat = 18
    var body: some View {
        if emoji.hasPrefix("c:") {
            EmojiView(id: String(emoji.dropFirst(2)), size: size)
        } else {
            Text(emoji).font(.system(size: size * 0.92))
        }
    }
}

// MARK: - Message text with emoji in it

/// A message's text: custom emoji drawn inline, stickers big underneath,
/// and an emoji-only message (up to 27, like the desktop) drawn large and
/// animated.
struct MessageContentView: View {
    let content: String
    let edited: Bool
    @Environment(ChatStore.self) private var store
    @Environment(\.openURL) private var openURL
    @State private var loadedTick = 0

    private var parts: [ContentPart] { ContentPart.parse(content) }

    var body: some View {
        let parts = self.parts
        let stickers = parts.compactMap { p -> (String, String)? in
            if case .sticker(let n, let id) = p { return (n, id) }
            return nil
        }
        let inline = parts.filter { p -> Bool in
            if case .sticker = p { return false }
            return true
        }
        VStack(alignment: .leading, spacing: 6) {
            if isJumbo(inline) {
                FlowLayout(spacing: 4) {
                    ForEach(Array(inline.enumerated()), id: \.offset) { _, part in
                        switch part {
                        case .emoji(let n, let id): EmojiView(id: id, name: n, size: 44)
                        case .text(let t): Text(t.trimmingCharacters(in: .whitespacesAndNewlines)).font(.system(size: 40))
                        default: EmptyView()
                        }
                    }
                }
            } else if !inline.isEmpty && !(inline.count == 1 && isBlank(inline[0])) {
                textView(inline)
                    .font(.body)
                    .foregroundStyle(store.palette.text)
                    // Not selectable: holding a message opens its menu
                    // (which has Copy Text), not a text selection.
                    .id(loadedTick) // redraw once emoji pictures arrive
                    // An @mention chip opens that person's profile; other
                    // links go where they always did.
                    .environment(\.openURL, OpenURLAction { url in
                        let user = MentionLink.user(from: url)
                        Task { @MainActor in
                            if let user { store.profileRequest = user } else { openURL(url) }
                        }
                        return .handled
                    })
            }
            ForEach(Array(stickers.enumerated()), id: \.offset) { _, s in
                StickerView(id: s.1, name: s.0)
            }
        }
        .task(id: content) { await loadEmoji(parts) }
    }

    private func isBlank(_ p: ContentPart) -> Bool {
        if case .text(let t) = p { return t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return false
    }

    private func isJumbo(_ parts: [ContentPart]) -> Bool {
        var emojis = 0
        for p in parts {
            switch p {
            case .emoji: emojis += 1
            case .text(let t):
                let trimmed = t.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { continue }
                // Plain emoji characters count too (no letters, digits or punctuation).
                if !trimmed.unicodeScalars.allSatisfy({ $0.properties.isEmojiPresentation || $0.properties.isEmoji && $0.value > 0x238C || $0.value == 0x200D || $0.value == 0xFE0F || $0.properties.isWhitespace }) { return false }
                emojis += trimmed.count
            default: break
            }
        }
        return emojis > 0 && emojis <= 27
    }

    private func textView(_ parts: [ContentPart]) -> Text {
        var t = Text("")
        for (n, p) in parts.enumerated() {
            switch p {
            case .text(let s):
                // A plugin command ("/music play …"): coloured as it was typed.
                if n == 0, let c = ParsedPluginCommand.sentCommand(s, plugins: store.plugins) {
                    t = t + commandText(ns: c.ns, cmd: c.cmd)
                    if !c.rest.isEmpty { t = t + Text(store.styleMentions(MessageRow.markdown(c.rest))) }
                    continue
                }
                t = t + Text(store.styleMentions(MessageRow.markdown(s)))
            case .emoji(let n, let id):
                if let img = EmojiImages.shared.inlineImage(id, height: 22) {
                    t = t + Text(Image(uiImage: img)).baselineOffset(-5)
                } else {
                    t = t + Text(":\(n):").foregroundColor(store.palette.textMuted)
                }
            case .sticker: break
            }
        }
        if edited { t = t + Text("  (edited)").font(.caption2).foregroundColor(store.palette.textMuted) }
        return t
    }

    /// "/plugin command", as the desktop shows it in a message: the slash
    /// muted, the plugin in the accent colour on a faint wash of it, the
    /// command green; monospaced, a touch smaller.
    private func commandText(ns: String, cmd: String) -> Text {
        let p = store.palette
        let font = Font.system(.callout, design: .monospaced)
        var name = AttributedString(ns)
        name.foregroundColor = p.accent
        name.backgroundColor = p.accent.opacity(0.18)
        name.font = font
        return Text("/").font(font).foregroundColor(p.textMuted)
            + Text(name)
            + Text(" ").font(font)
            + Text(cmd).font(font).foregroundColor(ParsedPluginCommand.commandGreen)
    }

    private func loadEmoji(_ parts: [ContentPart]) async {
        var loadedAny = false
        for p in parts {
            if case .emoji(_, let id) = p, EmojiImages.shared.cached(id) == nil {
                if await EmojiImages.shared.load(id, core: store.core) != nil { loadedAny = true }
            }
        }
        if loadedAny { loadedTick += 1 }
    }
}

struct StickerView: View {
    let id: String
    let name: String
    @Environment(ChatStore.self) private var store
    @State private var art: EmojiArt?
    @State private var failed = false

    var body: some View {
        Group {
            if let art {
                if let moving = art.animated { AnimatedImage(image: moving) } else { Image(uiImage: art.still).resizable().scaledToFit() }
            } else if failed {
                IconLabel(name, icon: "sentiment_dissatisfied", size: 16, spacing: 4).font(.callout).foregroundStyle(store.palette.textMuted)
            } else {
                Spinner(size: 24)
            }
        }
        .frame(width: 160, height: 160, alignment: .leading)
        .task(id: id) {
            art = await EmojiImages.shared.load(id, sticker: true, core: store.core)
            failed = art == nil
        }
    }
}

/// Lays its children out in lines, wrapping like text.
struct FlowLayout: Layout {
    var spacing: CGFloat = 4
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, widest: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > 0 && x + s.width > maxW { y += line + spacing; x = 0; line = 0 }
            x += s.width + spacing; line = max(line, s.height); widest = max(widest, x - spacing)
        }
        return CGSize(width: widest, height: y + line)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, line: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > bounds.minX && x + s.width > bounds.maxX { y += line + spacing; x = bounds.minX; line = 0 }
            v.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
            x += s.width + spacing; line = max(line, s.height)
        }
    }
}

// MARK: - The picker

/// Server emoji and standard ones (and stickers, from the message box),
/// laid out like the desktop's picker: a search box, tabs, and for the
/// standard emoji a row to jump between categories. Picking gives "c:<id>"
/// for a server emoji or the character itself.
struct EmojiPicker: View {
    let onPick: (String) -> Void
    /// Given: a Stickers tab too (the message box's picker; picking one sends it).
    var onSticker: ((CustomSticker) -> Void)? = nil
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var tab = 0

    private let columns = [GridItem(.adaptive(minimum: 44), spacing: 6)]

    private var tabs: [ChriscordTabs.Tab] {
        var t = [ChriscordTabs.Tab(id: 0, label: "Server", icon: "add_reaction"),
                 ChriscordTabs.Tab(id: 1, label: "Emoji", icon: "mood")]
        if onSticker != nil { t.append(ChriscordTabs.Tab(id: 2, label: "Stickers", icon: "sticker")) }
        return t
    }

    var body: some View {
        let p = store.palette
        VStack(spacing: 10) {
            HStack {
                Text(onSticker == nil ? "Add a reaction" : "Emoji & stickers")
                    .font(.headline)
                    .foregroundStyle(p.textStrong)
                Spacer()
                CircleButton(icon: "close", label: "Close", size: 32) { dismiss() }
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            SearchField(text: $search,
                        prompt: tab == 0 ? "Find a server emoji" : tab == 1 ? "Find the perfect emoji" : "Find a sticker")
                .padding(.horizontal, 14)
            ChriscordTabs(selection: $tab, tabs: tabs)
                .padding(.horizontal, 14)
            Rectangle().fill(p.border).frame(height: 1)
                .padding(.top, 2)
            ScrollViewReader { proxy in
                VStack(spacing: 0) {
                    if tab == 1, search.isEmpty { categoryRow(proxy) }
                    ScrollView {
                        if tab == 0 { serverGrid } else if tab == 1 { standardGrid } else { stickerGrid }
                    }
                    .scrollDismissesKeyboard(.immediately)
                }
            }
        }
        .background(p.bgMid)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(p.bgMid)
        .presentationCornerRadius(24)
        .onAppear { if store.pickableEmojis.isEmpty { tab = 1 } }
        .onChange(of: tab) { _, _ in search = "" }
    }

    /// Jump to a category (the desktop's rail, across the top): each shown
    /// by its first emoji.
    private func categoryRow(_ proxy: ScrollViewProxy) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(StandardEmoji.groups, id: \.name) { g in
                    Button {
                        UISelectionFeedbackGenerator().selectionChanged()
                        withAnimation(.easeInOut(duration: 0.25)) { proxy.scrollTo(g.name, anchor: .top) }
                    } label: {
                        Text(g.items.first?.0 ?? "•")
                            .font(.system(size: 22))
                            .frame(width: 40, height: 36)
                            .background(store.palette.bgDark.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(EmojiPressStyle())
                    .accessibilityLabel(g.name)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
    }

    private func pick(_ e: String) {
        UISelectionFeedbackGenerator().selectionChanged()
        onPick(e)
        dismiss()
    }

    @ViewBuilder private var serverGrid: some View {
        let q = search.lowercased()
        let list = store.pickableEmojis.filter { q.isEmpty || $0.name.lowercased().contains(q) }
        if list.isEmpty {
            Text(store.pickableEmojis.isEmpty ? "This server has no custom emoji yet." : "No emoji called “\(search)”")
                .foregroundStyle(store.palette.textMuted)
                .padding(.top, 40)
        } else {
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(list) { e in
                    Button { pick("c:" + e.id) } label: {
                        EmojiView(id: e.id, name: e.name, size: 36).frame(width: 44, height: 44)
                    }
                    .buttonStyle(EmojiPressStyle())
                    .accessibilityLabel(":\(e.name):")
                }
            }
            .padding(12)
        }
    }

    @ViewBuilder private var stickerGrid: some View {
        let q = search.lowercased()
        let all = store.stickers.values.filter { $0.hidden != true }.sorted { $0.name.lowercased() < $1.name.lowercased() }
        let list = all.filter { q.isEmpty || $0.name.lowercased().contains(q) }
        if list.isEmpty {
            Text(all.isEmpty ? "This server has no stickers yet." : "No sticker called “\(search)”")
                .foregroundStyle(store.palette.textMuted)
                .padding(.top, 40)
        } else {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 10)], spacing: 12) {
                ForEach(list) { st in
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        onSticker?(st)
                        dismiss()
                    } label: {
                        VStack(spacing: 4) {
                            StickerThumb(id: st.id).frame(width: 84, height: 84)
                            Text(st.name).font(.caption2).foregroundStyle(store.palette.textMuted).lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(6)
                        .background(store.palette.bgDark, in: RoundedRectangle(cornerRadius: 12))
                    }
                    .buttonStyle(EmojiPressStyle())
                    .accessibilityLabel("Sticker \(st.name)")
                }
            }
            .padding(12)
        }
    }

    private var standardGrid: some View {
        let q = search.lowercased()
        return LazyVStack(alignment: .leading, spacing: 10) {
            ForEach(StandardEmoji.groups, id: \.name) { group in
                let items = group.items.filter { q.isEmpty || group.name.lowercased().contains(q) || $0.1.contains(q) }
                if !items.isEmpty {
                    Text(group.name.uppercased())
                        .font(.caption.weight(.heavy))
                        .tracking(0.5)
                        .foregroundStyle(store.palette.textMuted)
                        .padding(.horizontal, 14)
                        .id(group.name)
                    LazyVGrid(columns: columns, spacing: 8) {
                        ForEach(items, id: \.0) { e in
                            Button { pick(e.0) } label: {
                                Text(e.0).font(.system(size: 30)).frame(width: 44, height: 44)
                            }
                            .buttonStyle(EmojiPressStyle())
                        }
                    }
                    .padding(.horizontal, 12)
                }
            }
        }
        .padding(.vertical, 10)
    }
}

/// A sticker in the picker (a still, to keep a grid of them light).
struct StickerThumb: View {
    let id: String
    @Environment(ChatStore.self) private var store
    @State private var art: EmojiArt?
    var body: some View {
        Group {
            if let art { Image(uiImage: art.still).resizable().scaledToFit() } else { Spinner(size: 18) }
        }
        .task(id: id) { art = await EmojiImages.shared.load(id, sticker: true, core: store.core) }
    }
}

/// A springy press for emoji buttons.
struct EmojiPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.82 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.55), value: configuration.isPressed)
    }
}

/// A compact set of standard emoji with search words. (The keyboard has
/// every emoji for typing; this is for reacting.)
enum StandardEmoji {
    struct Group { let name: String; let items: [(String, String)] }

    private static func g(_ name: String, _ list: String) -> Group {
        Group(name: name, items: list.split(separator: " ").map { pair in
            let parts = pair.split(separator: "|", maxSplits: 1)
            return (String(parts[0]), parts.count > 1 ? String(parts[1]) : "")
        })
    }

    static let groups: [Group] = [
        g("Smileys", "😀|grin 😃|smile 😄|happy 😁|beam 😆|laugh 😅|sweat 🤣|rofl 😂|joy 🙂|slight 🙃|upside 😉|wink 😊|blush 😇|angel 🥰|love 😍|heart-eyes 🤩|star 😘|kiss 😋|yum 😛|tongue 😜|crazy 🤪|zany 😝|squint 🤑|money 🤗|hug 🤭|oops 🤫|shush 🤔|think 🤐|zip 🤨|raised 😐|neutral 😑|blank 😶|silent 😏|smirk 😒|unamused 🙄|eyeroll 😬|grimace 😮‍💨|exhale 🤥|lie 😌|relieved 😔|pensive 😪|sleepy 🤤|drool 😴|sleep 😷|mask 🤒|sick 🤕|hurt 🤢|nausea 🤮|vomit 🥵|hot 🥶|cold 🥴|woozy 😵|dizzy 🤯|mindblown 🤠|cowboy 🥳|party 🥸|disguise 😎|cool 🤓|nerd 🧐|monocle 😕|confused 😟|worried 🙁|frown 😮|wow 😯|hushed 😲|astonished 😳|flushed 🥺|pleading 🥹|tears 😦|frowning 😧|anguished 😨|fear 😰|anxious 😥|sad 😢|cry 😭|sob 😱|scream 😖|confounded 😣|persevere 😞|disappointed 😓|downcast 😩|weary 😫|tired 🥱|yawn 😤|triumph 😡|angry 😠|mad 🤬|curse 😈|devil 💀|skull ☠️|crossbones 💩|poop 🤡|clown 👻|ghost 👽|alien 🤖|robot 😺|cat"),
        g("People", "👍|thumbsup 👎|thumbsdown 👌|ok 🤌|pinched ✌️|peace 🤞|crossed 🤟|loveyou 🤘|rock 🤙|callme 👈|left 👉|right 👆|up 👇|down ☝️|point ✋|hand 👋|wave 🤚|raised 🖐️|splayed 🖖|vulcan 👏|clap 🙌|raise 👐|open 🤲|palms 🤝|handshake 🙏|pray ✍️|write 💪|muscle 🦾|arm 🧠|brain 👀|eyes 👁️|eye 👅|tongue 👄|mouth 🫡|salute 🫠|melt 🫶|heart-hands 🤷|shrug 🤦|facepalm 🙋|raise 🙇|bow 💁|tipping 🙅|no 🙆|yes 🧍|stand 🏃|run 💃|dance 🕺|dancing"),
        g("Hearts", "❤️|red 🧡|orange 💛|yellow 💚|green 💙|blue 💜|purple 🖤|black 🤍|white 🤎|brown 💔|broken ❤️‍🔥|fire 💕|two 💞|revolving 💓|beating 💗|growing 💖|sparkle 💘|arrow 💝|gift 💯|hundred 💢|anger 💥|boom 💫|dizzy 💦|sweat 💨|dash 💬|speech 💭|thought 💤|zzz"),
        g("Animals & Nature", "🐶|dog 🐱|cat 🐭|mouse 🐹|hamster 🐰|rabbit 🦊|fox 🐻|bear 🐼|panda 🐨|koala 🐯|tiger 🦁|lion 🐮|cow 🐷|pig 🐸|frog 🐵|monkey 🙈|see-no-evil 🐔|chicken 🐧|penguin 🐦|bird 🦆|duck 🦅|eagle 🦉|owl 🐺|wolf 🐴|horse 🦄|unicorn 🐝|bee 🦋|butterfly 🐌|snail 🐢|turtle 🐍|snake 🦖|trex 🐙|octopus 🦀|crab 🐬|dolphin 🐳|whale 🦈|shark 🐟|fish 🐡|puffer 🌵|cactus 🌲|tree 🍀|clover 🍁|maple 🌸|blossom 🌹|rose 🌻|sunflower 🌙|moon ⭐|star 🌟|glowing ✨|sparkles ⚡|zap 🔥|fire 🌈|rainbow ☀️|sun ❄️|snow 🌊|wave"),
        g("Food & Drink", "🍎|apple 🍌|banana 🍉|watermelon 🍇|grapes 🍓|strawberry 🍑|peach 🍒|cherries 🥑|avocado 🌶️|pepper 🌽|corn 🥕|carrot 🍞|bread 🧀|cheese 🥚|egg 🥓|bacon 🍔|burger 🍟|fries 🍕|pizza 🌭|hotdog 🌮|taco 🌯|burrito 🍜|ramen 🍣|sushi 🍱|bento 🍙|rice 🍩|donut 🍪|cookie 🎂|cake 🍰|shortcake 🍫|chocolate 🍿|popcorn 🍦|icecream ☕|coffee 🍵|tea 🧋|boba 🥤|soda 🍺|beer 🍻|cheers 🍷|wine 🥃|whiskey 🧃|juice"),
        g("Activities & Objects", "⚽|soccer 🏀|basketball 🏈|football ⚾|baseball 🎾|tennis 🏐|volleyball 🎳|bowling ⛳|golf 🏆|trophy 🥇|gold 🎮|game 🕹️|joystick 🎲|dice 🎯|bullseye 🎸|guitar 🎧|headphones 🎤|mic 🎬|film 🎨|art 🎉|tada 🎊|confetti 🎁|gift 🎈|balloon 🚗|car 🏎️|racecar 🚀|rocket ✈️|plane 💻|laptop 🖥️|desktop ⌨️|keyboard 🖱️|mouse 📱|phone 📷|camera 💡|idea 🔧|wrench 🔨|hammer ⚙️|gear 🔒|lock 🔑|key 💰|money 💎|gem 📌|pin 📎|clip 📝|memo 📚|books ⏰|alarm ⌛|hourglass"),
        g("Symbols", "✅|check ❌|x ❓|question ❗|exclamation ‼️|bang ⚠️|warning 🚫|prohibited ⛔|noentry 🆗|ok 🆕|new 🆒|cool 🔝|top ➕|plus ➖|minus ➗|divide ✖️|multiply ♾️|infinity 💲|dollar ©️|copyright ®️|registered ™️|tm 🔴|red 🟠|orange 🟡|yellow 🟢|green 🔵|blue 🟣|purple ⚫|black ⚪|white 🔺|triangle ⬆️|up ⬇️|down ⬅️|left ➡️|right 🔄|repeat 🔁|loop 🎵|music 🔇|mute 🔊|loud 👁️‍🗨️|witness 🏳️‍🌈|pride 🏁|checkered"),
    ]
}
