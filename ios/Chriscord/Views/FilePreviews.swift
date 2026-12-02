import SwiftUI
import UIKit
import AVFoundation
import PDFKit

// Files shown in the chat the way the desktop shows them:
// - text and code: the start of the file with line numbers and the
//   desktop's highlighting, and a full viewer;
// - PDFs: the first page, and a viewer for the whole thing;
// - videos: a frame from the video instead of a blank card.

// MARK: - Text and code

/// Which files are shown as text (the desktop's list), and its highlighter.
enum TextFiles {
    /// Most of a file fetched for showing (the desktop's TEXT_PREVIEW_MAX).
    static let previewMax = 256 * 1024

    static let extensions: Set<String> = Set(("txt text md markdown log csv tsv json jsonc json5 ndjson js mjs cjs jsx ts tsx go rs c h cc cpp cxx hpp hh cs java kt kts py pyw rb php " +
        "sh bash zsh fish ps1 psm1 bat cmd lua sql toml yaml yml xml html htm css scss sass less ini cfg conf config env properties diff patch swift dart r pl pm " +
        "vue svelte gradle dockerfile makefile mk cmake gitignore gitattributes editorconfig srt vtt tex nix zig hs ml ex exs erl clj scala groovy asm s v sv vhd " +
        "proto graphql gql rst adoc org").split(separator: " ").map(String.init))

    /// "rs" for main.rs; the whole name for Dockerfile, Makefile…
    static func ext(_ name: String) -> String {
        let n = (name.lowercased().split(separator: "/").last).map(String.init) ?? ""
        guard n.contains(".") else { return n }
        return String(n.split(separator: ".").last ?? "")
    }

    static func isText(_ a: Attachment) -> Bool {
        guard a.canOpen else { return false }
        if extensions.contains(ext(a.name)) { return true }
        let m = a.mime.lowercased()
        if m.hasPrefix("text/") { return true }
        return ["application/json", "application/xml", "application/javascript", "application/x-sh",
                "application/x-yaml", "application/yaml", "application/toml", "application/x-toml",
                "application/sql"].contains { m.hasPrefix($0) }
    }

    /// The desktop's file icons for text: code, or a document.
    static func icon(_ a: Attachment) -> String {
        let code: Set = ["js", "ts", "go", "rs", "c", "h", "cpp", "hpp", "py", "java", "sh", "json", "html",
                         "css", "toml", "yaml", "yml", "xml", "sql", "lua", "swift"]
        return code.contains(ext(a.name)) ? "code" : "description"
    }

    // The desktop's small highlighter (highlightTokens): comments, strings,
    // numbers and keywords for the usual languages; tags for markup.
    private static let plain: Set = ["txt", "text", "log", "md", "markdown", "csv", "tsv", "srt", "vtt", "rst", "adoc", "org", "tex", "diff", "patch"]
    private static let hash: Set = ["py", "pyw", "rb", "sh", "bash", "zsh", "fish", "ps1", "psm1", "yaml", "yml", "toml", "ini", "cfg", "conf", "config",
                                    "env", "properties", "r", "pl", "pm", "dockerfile", "makefile", "mk", "cmake", "gitignore", "gitattributes",
                                    "editorconfig", "nix", "ex", "exs", "graphql", "gql"]
    private static let dash: Set = ["sql", "lua", "hs", "elm"]
    private static let markup: Set = ["html", "htm", "xml", "vue", "svelte"]
    private static let keywords: Set<String> = Set(("if else elif for while do switch case default break continue return function func fn def class struct enum interface impl trait type " +
        "const let var mut static pub public private protected package import from export as use mod module namespace new delete try catch except finally throw " +
        "throws raise async await yield go defer chan select map range in of is not and or lambda with match where self this super true false null nil None True " +
        "False undefined void int float double bool boolean string char byte long short unsigned extern include define struct union goto sizeof typeof " +
        "instanceof echo local then end fi done esac elseif unless until begin rescue ensure and or not SELECT FROM WHERE INSERT INTO VALUES UPDATE SET DELETE " +
        "CREATE TABLE DROP ALTER JOIN LEFT RIGHT INNER OUTER ON GROUP BY ORDER LIMIT AS AND OR NOT NULL PRIMARY KEY INDEX").split(separator: " ").map(String.init))

    /// The desktop's colours (its .tf-code k/s/c/n/t), dark or light.
    struct Colours: Sendable {
        var text, keyword, string, comment, number, tag: Color
        init(light: Bool, text: Color) {
            self.text = text
            keyword = Color(hex: light ? "#7b30d0" : "#c792ea")
            string = Color(hex: light ? "#2e7d32" : "#c3e88d")
            comment = Color(hex: light ? "#6a737d" : "#7f8c98")
            number = Color(hex: light ? "#c2410c" : "#f78c6c")
            tag = Color(hex: light ? "#1d4ed8" : "#82aaff")
        }
    }

    /// The text as highlighted lines (at most maxLines). A comment or string
    /// running over several lines is coloured on each.
    nonisolated static func lines(_ text: String, ext: String, colours: Colours, maxLines: Int = .max) -> [AttributedString] {
        var out: [AttributedString] = [AttributedString()]
        func add(_ piece: Substring, _ colour: Color?, italic: Bool = false) {
            let parts = piece.split(separator: "\n", omittingEmptySubsequences: false)
            for (i, part) in parts.enumerated() {
                if i > 0 {
                    if out.count >= maxLines { return }
                    out.append(AttributedString())
                }
                guard !part.isEmpty else { continue }
                var a = AttributedString(String(part))
                a.foregroundColor = colour ?? colours.text
                if italic { a.font = .system(size: 12.5, design: .monospaced).italic() }
                out[out.count - 1].append(a)
            }
        }
        if plain.contains(ext) {
            add(Substring(text), nil)
        } else {
            var parts: [String] = []
            if markup.contains(ext) { parts.append("(<!--[\\s\\S]*?(?:-->|$))") }
            else if hash.contains(ext) { parts.append("(#[^\\n]*)") }
            else if dash.contains(ext) { parts.append("(--[^\\n]*)") }
            else { parts.append("(//[^\\n]*|/\\*[\\s\\S]*?(?:\\*/|$))") }
            parts.append("(\"(?:[^\"\\\\\\n]|\\\\.)*\"?|'(?:[^'\\\\\\n]|\\\\.)*'?|`[^`]*`?)")
            parts.append("(\\b\\d[\\d_]*(?:\\.\\d+)?(?:[eE][+-]?\\d+)?\\b|\\b0x[0-9a-fA-F]+\\b)")
            parts.append(markup.contains(ext) ? "(</?[A-Za-z][\\w:-]*|/?>)" : "(\\b[A-Za-z_][A-Za-z0-9_]*\\b)")
            guard let re = try? NSRegularExpression(pattern: parts.joined(separator: "|")) else {
                add(Substring(text), nil)
                return out
            }
            let ns = text as NSString
            var last = 0
            for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                if out.count >= maxLines { break }
                guard m.range.length > 0 else { continue }
                if m.range.location > last {
                    add(Substring(ns.substring(with: NSRange(location: last, length: m.range.location - last))), nil)
                }
                let token = Substring(ns.substring(with: m.range))
                if m.range(at: 1).location != NSNotFound { add(token, colours.comment, italic: true) }
                else if m.range(at: 2).location != NSNotFound { add(token, colours.string) }
                else if m.range(at: 3).location != NSNotFound { add(token, colours.number) }
                else if markup.contains(ext) { add(token, colours.tag) }
                else { add(token, keywords.contains(String(token)) ? colours.keyword : nil) }
                last = m.range.location + m.range.length
            }
            if last < ns.length, out.count < maxLines {
                add(Substring(ns.substring(from: last)), nil)
            }
        }
        // The file's last newline isn't a line of its own.
        if out.count > 1, out.last?.characters.isEmpty == true { out.removeLast() }
        return Array(out.prefix(maxLines))
    }
}

/// The start of a text file, as fetched for showing.
struct TextPreview: Sendable {
    var text: String
    /// There's more than was fetched.
    var truncated: Bool
    /// The whole file's size, if known.
    var total: Int64?

    var lineCount: Int {
        guard !text.isEmpty else { return 0 }
        let n = text.reduce(into: 1) { if $1 == "\n" { $0 += 1 } }
        return text.hasSuffix("\n") ? n - 1 : n
    }

    var meta: String {
        var parts: [String] = []
        if let total { parts.append(ByteCountFormatter.string(fromByteCount: total, countStyle: .file)) }
        parts.append("\(lineCount.formatted())\(truncated ? "+" : "") line\(lineCount == 1 ? "" : "s")")
        return parts.joined(separator: " · ")
    }
}

/// Text previews fetched this session, so scrolling back doesn't refetch.
@MainActor
final class TextPreviews {
    static let shared = TextPreviews()
    private var done: [String: TextPreview] = [:]
    private var running: [String: Task<TextPreview, Error>] = [:]

    struct NotText: LocalizedError { var errorDescription: String? { "This isn't a text file" } }

    /// The first 256 KB of a file, through the phone's streaming server
    /// (so a big log isn't downloaded whole just to show its start).
    func load(_ a: Attachment, store: ChatStore) async throws -> TextPreview {
        guard let id = a.id else { throw CocoaError(.fileNoSuchFile) }
        if let p = done[id] { return p }
        if let t = running[id] { return try await t.value }
        let url = try store.streamURL(for: a)
        let t = Task { try await Self.fetch(url) }
        running[id] = t
        defer { running[id] = nil }
        let p = try await t.value
        done[id] = p
        if done.count > 60 { done.removeValue(forKey: done.keys.first!) }
        return p
    }

    nonisolated private static func fetch(_ url: URL) async throws -> TextPreview {
        var req = URLRequest(url: url)
        req.setValue("bytes=0-\(TextFiles.previewMax - 1)", forHTTPHeaderField: "Range")
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw CocoaError(.fileReadUnknown)
        }
        var total: Int64?
        if let range = http.value(forHTTPHeaderField: "Content-Range"), let slash = range.lastIndex(of: "/") {
            total = Int64(range[range.index(after: slash)...].trimmingCharacters(in: .whitespaces))
        } else if http.statusCode == 200 {
            total = Int64(data.count)
        }
        let bytes = data.prefix(TextFiles.previewMax)
        if bytes.prefix(8192).contains(0) { throw NotText() } // binary after all
        let truncated = (total ?? Int64(bytes.count)) > Int64(bytes.count)
        var text = String(decoding: bytes, as: UTF8.self)
        if truncated { while text.hasSuffix("\u{FFFD}") { text.removeLast() } } // a character cut in half
        text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        return TextPreview(text: text, truncated: truncated, total: total)
    }
}

/// A text or code file in the chat (like the desktop's, and Discord's): its
/// name, size and line count, the first lines with numbers and colours, and
/// copy / view all / save. If it turns out not to be text, it's the plain
/// file chip instead.
struct TextFileCard: View {
    let attachment: Attachment
    /// Quick Look, if it can't be shown as text.
    let openFile: () async -> Void
    @Environment(ChatStore.self) private var store
    @State private var preview: TextPreview?
    @State private var lines: [AttributedString] = []
    @State private var failed = false
    @State private var viewing = false
    @State private var share: ShareItem?
    /// Not previewed by itself on mobile data (Settings → Storage & Data).
    @State private var held = false
    @State private var allowed = false

    private let shown = 9 // lines in the chat (the desktop's)

    var body: some View {
        let p = store.palette
        VStack(alignment: .leading, spacing: 0) {
            FileCardHeader(attachment: attachment, icon: TextFiles.icon(attachment), meta: preview?.meta) {
                if let preview {
                    HeaderButton(icon: "content_copy", label: "Copy") { copy(preview) }
                    HeaderButton(icon: "open_in_full", label: "View whole file") { viewing = true }
                }
                HeaderButton(icon: "download", label: "Save or share") { Task { await saveOrShare() } }
            }
            if held {
                HeldPreview { allowed = true }
            } else if failed {
                Button { Task { await openFile() } } label: {
                    Text("Couldn’t show this as text. Tap to open it.")
                        .font(.footnote)
                        .foregroundStyle(p.textMuted)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
            } else if lines.isEmpty, preview == nil {
                Spinner(size: 18).padding(14).frame(maxWidth: .infinity, alignment: .leading)
            } else {
                let more = (preview?.lineCount ?? 0) > shown || preview?.truncated == true
                CodeLines(lines: Array(lines.prefix(shown)), wrap: false, lineHeight: 18)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .overlay(alignment: .bottom) {
                        if more {
                            LinearGradient(colors: [.clear, p.bgDarkest], startPoint: .top, endPoint: .bottom)
                                .frame(height: 36)
                                .allowsHitTesting(false)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { viewing = true }
                if more {
                    Button { viewing = true } label: {
                        Text("View all \(preview?.lineCount.formatted() ?? "")\(preview?.truncated == true ? "+" : "") lines")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(p.textMuted)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .background(p.bgLight)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(maxWidth: 380, alignment: .leading)
        .background(p.bgDarkest)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(p.border, lineWidth: 1))
        // Again when the network comes back, if it hadn't loaded.
        .task(id: "\(attachment.id ?? "")#\(preview == nil ? store.network.generation : -1)#\(allowed)#\(store.dataPolicy.previews)") { await load() }
        .fullScreenCover(isPresented: $viewing) {
            if let preview { TextViewer(attachment: attachment, preview: preview) }
        }
        .sheet(item: $share) { ActivityView(items: [$0.url]) }
    }

    private func load() async {
        guard preview == nil else { return }
        guard store.dataPolicy.previews || allowed || store.isOnPhone(attachment) else { held = true; return }
        held = false
        do {
            let pv = try await TextPreviews.shared.load(attachment, store: store)
            failed = false
            let colours = TextFiles.Colours(light: store.palette.isLight, text: store.palette.text)
            let ext = TextFiles.ext(attachment.name)
            // Only the start is needed here: highlight just that.
            let head = String(pv.text.split(separator: "\n", maxSplits: shown + 1, omittingEmptySubsequences: false)
                .prefix(shown + 1).joined(separator: "\n"))
            let ls = await Task.detached { TextFiles.lines(head, ext: ext, colours: colours, maxLines: 10) }.value
            preview = pv
            lines = ls
        } catch {
            failed = true
        }
    }

    private func copy(_ p: TextPreview) {
        UIPasteboard.general.string = p.text
        store.notice = p.truncated ? "Copied the first 256 KB" : "Copied"
    }

    private func saveOrShare() async {
        do { share = ShareItem(url: try await store.fileURL(for: attachment)) }
        catch { store.notice = "\(attachment.name): \(error.localizedDescription)" }
    }
}

/// Numbered lines of code, monospaced, like the desktop's .tf-code.
private struct CodeLines: View {
    let lines: [AttributedString]
    let wrap: Bool
    var lineHeight: CGFloat = 18
    var startAt = 1
    @Environment(ChatStore.self) private var store

    var body: some View {
        let p = store.palette
        let gutter = CGFloat(String(lines.count + startAt).count) * 8 + 10
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(lines.indices, id: \.self) { i in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("\(i + startAt)")
                        .foregroundStyle(p.textMuted.opacity(0.55))
                        .frame(width: gutter, alignment: .trailing)
                    Text(lines[i].characters.isEmpty ? AttributedString(" ") : lines[i])
                        .lineLimit(wrap ? nil : 1)
                        .fixedSize(horizontal: !wrap, vertical: wrap)
                        .frame(maxWidth: wrap ? .infinity : nil, alignment: .leading)
                }
                .font(.system(size: 12.5, design: .monospaced))
                .frame(minHeight: lineHeight, alignment: .leading)
                .padding(.trailing, 12)
            }
        }
    }
}

/// The whole text file, full screen (the desktop's text viewer): numbered,
/// coloured lines that scroll both ways, or wrapped; copy and save.
struct TextViewer: View {
    let attachment: Attachment
    let preview: TextPreview
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var lines: [AttributedString] = []
    /// The longest line, in characters (tabs as 4).
    @State private var columns = 0
    @State private var wrap = false
    @State private var share: ShareItem?

    /// How wide the unwrapped text is, worked out from the longest line
    /// (the font's monospaced). The list only lays out the lines on screen,
    /// so it can't measure that itself — left to it, the width changed as
    /// you scrolled, narrow content sat centred (the numbers drifted to the
    /// middle on some iPhones) and sideways scrolling didn't reach the ends.
    private var contentWidth: CGFloat {
        let charWidth = ("0" as NSString).size(withAttributes: [.font: UIFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)]).width
        let gutter = CGFloat(String(lines.count + 1).count) * 8 + 10
        return gutter + 10 + CGFloat(columns) * charWidth + 12 + 8
    }

    var body: some View {
        let p = store.palette
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                CircleButton(icon: "close", label: "Close") { dismiss() }
                VStack(alignment: .leading, spacing: 1) {
                    Text(attachment.name).font(.headline).foregroundStyle(p.textStrong).lineLimit(1)
                    Text(preview.meta).font(.caption).foregroundStyle(p.textMuted)
                }
                Spacer(minLength: 6)
                ToggleIconButton(icon: "wrap_text", label: "Wrap lines", on: wrap) { wrap.toggle() }
                CircleButton(icon: "content_copy", label: "Copy") {
                    UIPasteboard.general.string = preview.text
                    store.notice = preview.truncated ? "Copied the first 256 KB" : "Copied"
                }
                CircleButton(icon: "download", label: "Save or share") { Task { await saveOrShare() } }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(p.bgMid)
            Rectangle().fill(p.border).frame(height: 1)
            if lines.isEmpty {
                Spinner(size: 26).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                GeometryReader { geo in
                    ScrollView(wrap ? .vertical : [.vertical, .horizontal]) {
                        CodeLines(lines: lines, wrap: wrap, lineHeight: 19)
                            .padding(.vertical, 10)
                            // A fixed width, never narrower than the screen,
                            // and pinned to the top left.
                            .frame(width: wrap ? geo.size.width : max(geo.size.width, contentWidth),
                                   alignment: .leading)
                            .frame(minHeight: geo.size.height, alignment: .top)
                    }
                    .defaultScrollAnchor(.topLeading)
                }
            }
            if preview.truncated {
                Text("Showing the first 256 KB. Save the file for the rest.")
                    .font(.caption)
                    .foregroundStyle(p.textMuted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(p.bgMid)
            }
        }
        .background(p.bgDarkest.ignoresSafeArea())
        .task {
            let colours = TextFiles.Colours(light: store.palette.isLight, text: store.palette.text)
            let text = preview.text, ext = TextFiles.ext(attachment.name)
            let (ls, cols) = await Task.detached { () -> ([AttributedString], Int) in
                let ls = TextFiles.lines(text, ext: ext, colours: colours)
                let cols = ls.map { line in
                    line.characters.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
                }.max() ?? 0
                return (ls, cols)
            }.value
            columns = cols
            lines = ls
        }
        .sheet(item: $share) { ActivityView(items: [$0.url]) }
    }

    private func saveOrShare() async {
        do { share = ShareItem(url: try await store.fileURL(for: attachment)) }
        catch { store.notice = "\(attachment.name): \(error.localizedDescription)" }
    }
}

// MARK: - PDFs

enum PdfFiles {
    static func isPdf(_ a: Attachment) -> Bool {
        a.canOpen && (a.mime == "application/pdf" || a.name.lowercased().hasSuffix(".pdf"))
    }
}

/// First pages drawn this session.
@MainActor
final class PdfThumbs {
    static let shared = PdfThumbs()
    private var done: [String: (UIImage, Int)] = [:]

    func load(_ a: Attachment, store: ChatStore) async throws -> (image: UIImage, pages: Int, url: URL) {
        let url = try await store.fileURL(for: a)
        if let id = a.id, let d = done[id] { return (d.0, d.1, url) }
        guard let result = await Task.detached(operation: { () -> (UIImage, Int)? in
            guard let doc = PDFDocument(url: url), let page = doc.page(at: 0) else { return nil }
            let box = page.bounds(for: .cropBox)
            let width: CGFloat = 520
            let height = box.width > 0 ? width * box.height / box.width : width * 1.3
            return (page.thumbnail(of: CGSize(width: width, height: height), for: .cropBox), doc.pageCount)
        }).value else { throw CocoaError(.fileReadCorruptFile) }
        if let id = a.id { done[id] = result }
        return (result.0, result.1, url)
    }
}

/// A PDF in the chat (like the desktop's): its name, pages and size, and
/// the first page; tap it for the whole thing.
struct PdfCard: View {
    let attachment: Attachment
    let openFile: () async -> Void
    @Environment(ChatStore.self) private var store
    @State private var page: UIImage?
    @State private var pages = 0
    @State private var url: URL?
    @State private var failed = false
    @State private var viewing = false
    @State private var share: ShareItem?
    /// Not previewed by itself on mobile data (Settings → Storage & Data).
    @State private var held = false
    @State private var allowed = false

    var body: some View {
        let p = store.palette
        VStack(alignment: .leading, spacing: 0) {
            FileCardHeader(attachment: attachment, icon: "picture_as_pdf", meta: meta) {
                if url != nil { HeaderButton(icon: "open_in_full", label: "Open") { viewing = true } }
                HeaderButton(icon: "download", label: "Save or share") { Task { await saveOrShare() } }
            }
            ZStack(alignment: .top) {
                p.bgMid
                if let page {
                    Image(uiImage: page)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 260)
                        .background(Color.white)
                        .clipShape(RoundedRectangle(cornerRadius: 2))
                        .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
                        .padding(12)
                } else if held {
                    HeldPreview { allowed = true }
                } else if failed {
                    Text("Couldn’t show this PDF. Tap to open it.")
                        .font(.footnote)
                        .foregroundStyle(p.textMuted)
                        .padding(16)
                } else {
                    Spinner(size: 22).padding(28)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(maxHeight: page == nil ? 90 : 300, alignment: .top)
            .clipped()
            .overlay(alignment: .bottom) {
                if page != nil {
                    LinearGradient(colors: [.clear, p.bgMid], startPoint: .top, endPoint: .bottom)
                        .frame(height: 40)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                if url != nil { viewing = true } else if held { allowed = true } else if failed { Task { await openFile() } }
            }
        }
        .frame(maxWidth: 380, alignment: .leading)
        .background(p.bgMid)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(p.border, lineWidth: 1))
        // Again when the network comes back, if it hadn't loaded.
        .task(id: "\(attachment.id ?? "")#\(page == nil ? store.network.generation : -1)#\(allowed)#\(store.dataPolicy.previews)") {
            guard page == nil else { return }
            guard store.dataPolicy.previews || allowed || store.isOnPhone(attachment) else { held = true; return }
            held = false
            do {
                let r = try await PdfThumbs.shared.load(attachment, store: store)
                page = r.image
                pages = r.pages
                url = r.url
                failed = false
            } catch {
                failed = true
            }
        }
        .fullScreenCover(isPresented: $viewing) {
            if let url { PdfViewer(name: attachment.name, url: url) }
        }
        .sheet(item: $share) { ActivityView(items: [$0.url]) }
    }

    private var meta: String? {
        var parts: [String] = []
        if pages > 0 { parts.append("\(pages) page\(pages == 1 ? "" : "s")") }
        if let size = attachment.size, size > 0 { parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func saveOrShare() async {
        do { share = ShareItem(url: try await store.fileURL(for: attachment)) }
        catch { store.notice = "\(attachment.name): \(error.localizedDescription)" }
    }
}

/// The whole PDF, full screen (the desktop's PDF viewer): pages one after
/// another on a grey desk, pinch to zoom, which page you're on, and share.
struct PdfViewer: View {
    let name: String
    let url: URL
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var page = 1
    @State private var pages = 0
    @State private var share: ShareItem?

    var body: some View {
        let p = store.palette
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                CircleButton(icon: "close", label: "Close") { dismiss() }
                VStack(alignment: .leading, spacing: 1) {
                    Text(name).font(.headline).foregroundStyle(p.textStrong).lineLimit(1)
                    if pages > 0 {
                        Text("Page \(page) of \(pages)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(p.textMuted)
                            .contentTransition(.numericText())
                    }
                }
                Spacer(minLength: 6)
                CircleButton(icon: "download", label: "Save or share") { share = ShareItem(url: url) }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(p.bgMid)
            Rectangle().fill(p.border).frame(height: 1)
            PDFKitView(url: url, desk: Color(hex: p.isLight ? "#d6d8dc" : "#3c3f45"), page: $page, pages: $pages)
                .ignoresSafeArea(edges: .bottom)
        }
        .background(p.bgMid.ignoresSafeArea())
        .sheet(item: $share) { ActivityView(items: [$0.url]) }
    }
}

/// iOS's PDF view (it scrolls, zooms and draws pages sharply at any zoom),
/// reporting which page is showing.
private struct PDFKitView: UIViewRepresentable {
    let url: URL
    let desk: Color
    @Binding var page: Int
    @Binding var pages: Int

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> PDFView {
        let v = PDFView()
        v.displayMode = .singlePageContinuous
        v.displayDirection = .vertical
        v.autoScales = true
        v.pageShadowsEnabled = true
        v.pageBreakMargins = UIEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        v.backgroundColor = UIColor(desk)
        v.document = PDFDocument(url: url)
        context.coordinator.view = v
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.pageChanged),
                                               name: .PDFViewPageChanged, object: v)
        DispatchQueue.main.async {
            pages = v.document?.pageCount ?? 0
            context.coordinator.pageChanged()
        }
        return v
    }

    func updateUIView(_ v: PDFView, context: Context) {
        context.coordinator.parent = self
        v.backgroundColor = UIColor(desk)
    }

    static func dismantleUIView(_ v: PDFView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator)
    }

    final class Coordinator: NSObject {
        var parent: PDFKitView
        weak var view: PDFView?
        init(_ parent: PDFKitView) { self.parent = parent }

        @objc func pageChanged() {
            guard let v = view, let doc = v.document, let current = v.currentPage else { return }
            let n = doc.index(for: current) + 1
            if parent.page != n { parent.page = n }
        }
    }
}

// MARK: - Shared pieces

/// A file card's top bar (the desktop's .tf-head): icon, name, details, buttons.
private struct FileCardHeader<Buttons: View>: View {
    let attachment: Attachment
    let icon: String
    let meta: String?
    @ViewBuilder var buttons: () -> Buttons
    @Environment(ChatStore.self) private var store

    var body: some View {
        let p = store.palette
        HStack(spacing: 8) {
            Icon(icon, size: 18).foregroundStyle(p.textMuted)
            VStack(alignment: .leading, spacing: 0) {
                Text(attachment.name)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(p.textStrong)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let meta {
                    Text(meta).font(.caption2).foregroundStyle(p.textMuted).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            HStack(spacing: 2) { buttons() }
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .background(p.bgLight)
        .overlay(alignment: .bottom) { Rectangle().fill(p.border).frame(height: 1) }
    }
}

/// A small icon button in a file card's bar (the desktop's .tf-btn).
private struct HeaderButton: View {
    let icon: String
    let label: String
    let action: () -> Void
    @Environment(ChatStore.self) private var store

    var body: some View {
        Button(action: action) {
            Icon(icon, size: 19)
                .foregroundStyle(store.palette.textMuted)
                .frame(width: 34, height: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(ChromePressStyle())
        .accessibilityLabel(label)
    }
}

/// A round button that stays lit while its setting is on (wrap lines).
private struct ToggleIconButton: View {
    let icon: String
    let label: String
    let on: Bool
    let action: () -> Void
    @Environment(ChatStore.self) private var store

    var body: some View {
        let p = store.palette
        Button(action: action) {
            Icon(icon, size: 20)
                .foregroundStyle(on ? .white : p.text)
                .frame(width: 40, height: 40)
                .background(on ? p.accent : p.bgLight, in: Circle())
                .overlay(Circle().strokeBorder(p.border, lineWidth: on ? 0 : 1))
        }
        .buttonStyle(ChromePressStyle())
        .accessibilityLabel(label)
        .accessibilityValue(on ? "On" : "Off")
    }
}

/// A file preview that's waiting for a tap (mobile data or Low Data Mode, Settings →
/// Storage & Data).
struct HeldPreview: View {
    let load: () -> Void
    @Environment(ChatStore.self) private var store

    var body: some View {
        Button(action: load) {
            HStack(spacing: 8) {
                Icon("download", size: 18)
                Text("Preview not loaded, to save data. Tap to load it.")
                    .font(.footnote)
                    .multilineTextAlignment(.leading)
            }
            .foregroundStyle(store.palette.textMuted)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Thumbnails in memory

/// Pictures and video frames as shown in the chat, kept in memory only (the
/// files themselves aren't kept: attachments can be any size). Scrolling
/// back to one shows it without opening or fetching it again, until iOS
/// needs the memory back.
final class ThumbCache: @unchecked Sendable {
    static let shared = ThumbCache()
    private let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.totalCostLimit = 64 << 20 // decoded pixels, bytes
        return c
    }()

    func image(_ key: String) -> UIImage? { cache.object(forKey: key as NSString) }

    func set(_ image: UIImage, for key: String) {
        let px = image.size.width * image.size.height * image.scale * image.scale
        cache.setObject(image, forKey: key as NSString, cost: Int(px) * 4)
    }
}

// MARK: - Video thumbnails

/// A frame from each video, for its card in the chat. Read through the
/// phone's streaming server, so only the start of the video is fetched.
@MainActor
final class VideoThumbs {
    static let shared = VideoThumbs()
    private var failed: Set<String> = []
    private var running: [String: Task<UIImage?, Never>] = [:]

    /// The network's back (or switched): videos that couldn't be read
    /// may well work now.
    func networkCameBack() {
        failed.removeAll()
    }

    func thumbnail(for a: Attachment, store: ChatStore) async -> UIImage? {
        guard let id = a.id, !id.isEmpty else { return nil }
        if let img = cached(id) { return img }
        if failed.contains(id) { return nil }
        if let t = running[id] { return await t.value }
        guard let url = try? store.streamURL(for: a) else { return nil }
        let t = Task.detached(priority: .utility) { await Self.frame(url) }
        running[id] = t
        let img = await t.value
        running[id] = nil
        if let img { ThumbCache.shared.set(img, for: "video:" + id) } else { failed.insert(id) }
        return img
    }

    /// The frame, if it's still in memory.
    func cached(_ id: String) -> UIImage? { ThumbCache.shared.image("video:" + id) }

    /// Half a second in (the very first frame is often black), else the start.
    nonisolated private static func frame(_ url: URL) async -> UIImage? {
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        gen.appliesPreferredTrackTransform = true // upright, for phone videos
        gen.maximumSize = CGSize(width: 720, height: 720)
        gen.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 1, preferredTimescale: 600)
        for seconds: Double in [0.5, 0] {
            if let result = try? await gen.image(at: CMTime(seconds: seconds, preferredTimescale: 600)) {
                return UIImage(cgImage: result.image)
            }
        }
        return nil
    }
}
