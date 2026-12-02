import Foundation
import SwiftUI

// Server plugins (the Go core's plugins.go): their commands, typed in the
// message box like the desktop's — "/music play lofi" — with suggestions
// as you type, sent to the plugin (end-to-end encrypted when it takes
// lanes), and posted in the channel too so everyone sees what was asked.

struct PluginArg: Codable, Hashable {
    var name: String
    var description: String?
    /// text, number or choice
    var type: String?
    var mustGive: Bool?
    var choices: [String]?

    enum CodingKeys: String, CodingKey {
        case name, description, type, choices
        case mustGive = "required"
    }

    var kind: String { type ?? "text" }
    var isRequired: Bool { mustGive ?? false }
}

struct PluginCommandSpec: Codable, Hashable {
    var name: String
    var description: String?
    var args: [PluginArg]?

    var arguments: [PluginArg] { args ?? [] }
}

struct ServerPlugin: Codable, Identifiable, Hashable {
    /// Whether it has a panel, and what it's called there.
    struct Panel: Codable, Hashable { var title: String? }
    /// A panel it's showing now, for a channel ("" or nil: everyone).
    struct ListedPanel: Codable, Hashable {
        var boardID: String?
        var panel: PluginPanel?
        enum CodingKeys: String, CodingKey {
            case panel
            case boardID = "board_id"
        }
    }

    var id: String
    var name: String?
    var description: String?
    var username: String?
    var connected: Bool?
    var lanes: Bool?
    var lanesOK: Bool?
    var commands: [PluginCommandSpec]?
    var panel: Panel?
    var panels: [ListedPanel]?
    /// Its own icon (a data: URL), if it ships one.
    var icon: String?

    enum CodingKeys: String, CodingKey {
        case id, name, description, username, connected, lanes, commands, panel, panels, icon
        case lanesOK = "lanes_ok"
    }

    var running: Bool { connected ?? false }

    /// What it's called (its panel's title, else its name).
    var title: String {
        if let t = panel?.title, !t.isEmpty { return t }
        if let n = name, !n.isEmpty { return n }
        return id
    }
    var encrypted: Bool { (lanes ?? false) && (lanesOK ?? false) }
    var commandList: [PluginCommandSpec] { commands ?? [] }
}

struct PluginListResponse: Codable { var plugins: [ServerPlugin] }

/// A plugin event from Go (plugin_reply, plugin_notice, plugin_panel,
/// plugins_updated).
struct PluginEvent: Decodable {
    var type: String
    var plugin: String?
    var id: String?
    var content: String?
    var text: String?
    var error: Bool?
    var boardID: String?
    var panel: PluginPanel?

    enum CodingKeys: String, CodingKey {
        case type, plugin, id, content, text, error, panel
        case boardID = "board_id"
    }
}

// MARK: - Panels

/// A plugin's panel: blocks it describes (the desktop's renderPanelBlocks).
/// title, text, progress, buttons, input and list; anything else is skipped.
struct PluginPanel: Codable, Hashable {
    var blocks: [PanelBlock]?

    enum CodingKeys: String, CodingKey { case blocks }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        blocks = try? c.decodeIfPresent([PanelBlock].self, forKey: .blocks)
    }
}

struct PanelBlock: Codable, Hashable {
    var type: String?
    var text: String?
    var sub: String?
    var link: String?
    var style: String?
    // progress
    var durationMs: Double?
    var elapsedMs: Double?
    var running: Bool?
    var live: Bool?
    // buttons
    var buttons: [PanelButton]?
    // input
    var action: String?
    var placeholder: String?
    var button: String?
    // list
    var title: String?
    var items: [PanelItem]?
    var empty: String?
    var more: String?

    enum CodingKeys: String, CodingKey {
        case type, text, sub, link, style, running, live, buttons, action, placeholder, button, title, items, empty, more
        case durationMs = "duration_ms"
        case elapsedMs = "elapsed_ms"
    }
    // Forgiving: a field of an unexpected type is left out, not the panel.
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        func str(_ k: CodingKeys) -> String? { try? c.decodeIfPresent(String.self, forKey: k) }
        func num(_ k: CodingKeys) -> Double? { try? c.decodeIfPresent(Double.self, forKey: k) }
        func flag(_ k: CodingKeys) -> Bool? { try? c.decodeIfPresent(Bool.self, forKey: k) }
        type = str(.type); text = str(.text); sub = str(.sub); link = str(.link); style = str(.style)
        durationMs = num(.durationMs); elapsedMs = num(.elapsedMs)
        running = flag(.running); live = flag(.live)
        buttons = try? c.decodeIfPresent([PanelButton].self, forKey: .buttons)
        action = str(.action); placeholder = str(.placeholder); button = str(.button)
        title = str(.title); empty = str(.empty); more = str(.more)
        items = try? c.decodeIfPresent([PanelItem].self, forKey: .items)
    }
}

struct PanelButton: Codable, Hashable {
    var label: String?
    var action: String?
    var value: String?
    var icon: String?
    /// primary, danger, or on (a switch that's on)
    var style: String?
    var disabled: Bool?

    enum CodingKeys: String, CodingKey { case label, action, value, icon, style, disabled }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        label = try? c.decodeIfPresent(String.self, forKey: .label)
        action = try? c.decodeIfPresent(String.self, forKey: .action)
        icon = try? c.decodeIfPresent(String.self, forKey: .icon)
        style = try? c.decodeIfPresent(String.self, forKey: .style)
        disabled = try? c.decodeIfPresent(Bool.self, forKey: .disabled)
        // A value can come as text or a number.
        if let s = try? c.decodeIfPresent(String.self, forKey: .value) {
            value = s
        } else if let n = try? c.decodeIfPresent(Double.self, forKey: .value) {
            value = n == n.rounded() ? String(Int(n)) : String(n)
        } else if let b = try? c.decodeIfPresent(Bool.self, forKey: .value) {
            value = b ? "true" : "false"
        }
    }
}

struct PanelItem: Codable, Hashable {
    var title: String?
    var sub: String?
    var actions: [PanelButton]?

    enum CodingKeys: String, CodingKey { case title, sub, actions }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        title = try? c.decodeIfPresent(String.self, forKey: .title)
        sub = try? c.decodeIfPresent(String.self, forKey: .sub)
        actions = try? c.decodeIfPresent([PanelButton].self, forKey: .actions)
    }
}

/// A panel as it arrived (for the progress bar's clock).
struct ShownPanel: Equatable {
    var panel: PluginPanel
    var at: Date
}

/// The answer box above the message box: what you asked a plugin, then
/// what it said (only you see it — what you asked is posted in the channel).
struct PluginReply: Equatable {
    var plugin: String
    var name: String
    var asked: String?
    var text: String?
    var pending: Bool
    var error: Bool
    var at = Date()
    /// Shown in the plugin's panel (asked from there) rather than the box.
    var inPanel = false
}

/// What's typed in the message box, read as a plugin command (the desktop's
/// parsePluginCommand): "/<plugin> <command> <arguments>". The arguments go
/// in order, one word each, the last text one taking the rest of the line.
struct ParsedPluginCommand {
    /// A command's colour (the desktop's .pc-cmd); the plugin's name is in
    /// the accent colour.
    static let commandGreen = Color(red: 0x6f / 255, green: 0xd3 / 255, blue: 0xa0 / 255)

    var ns: String            // the plugin's name as typed
    var plugin: ServerPlugin?
    var nsDone: Bool          // a space after its name
    var cmdText = ""
    var cmd: PluginCommandSpec?
    var cmdDone = false       // a space after the command
    var args: [String: String] = [:]
    var argOrder: [String] = []
    var missing: [String] = []
    var bad: [String] = []
    /// The argument being typed (index into cmd's args), and where it starts
    /// in the text (a character offset).
    var argIndex = -1
    var argStart = 0
    var argLength = 0

    /// Plugins with commands, for the box.
    static func commandPlugins(_ all: [ServerPlugin]) -> [ServerPlugin] {
        all.filter { !$0.commandList.isEmpty }
    }

    /// nil: not a command (an ordinary message).
    static func parse(_ text: String, plugins all: [ServerPlugin]) -> ParsedPluginCommand? {
        let plugins = commandPlugins(all)
        guard !plugins.isEmpty, text.first == "/", !text.contains("\n") else { return nil }
        let chars = Array(text)
        var i = 1
        while i < chars.count, chars[i].isLetter || chars[i].isNumber || chars[i] == "-" { i += 1 }
        let ns = String(chars[1..<i]).lowercased()
        var j = i
        while j < chars.count, chars[j].isWhitespace { j += 1 }
        let nsDone = j > i
        // Anything else right after the name ("/music!"): not a command.
        if !nsDone, i < chars.count { return nil }
        if ns.isEmpty && nsDone { return nil }
        let plugin = ns.isEmpty ? nil : plugins.first { $0.id == ns }
        if !ns.isEmpty, plugin == nil, nsDone || !plugins.contains(where: { $0.id.hasPrefix(ns) }) { return nil }
        var r = ParsedPluginCommand(ns: ns, plugin: plugin, nsDone: nsDone)
        guard let plugin, nsDone else { return r }

        var k = j
        while k < chars.count, !chars[k].isWhitespace { k += 1 }
        r.cmdText = String(chars[j..<k])
        let word = r.cmdText.lowercased()
        r.cmd = plugin.commandList.first { $0.name == word }
        var a = k
        while a < chars.count, chars[a].isWhitespace { a += 1 }
        r.cmdDone = a > k
        if !r.cmdText.isEmpty, r.cmd == nil, r.cmdDone || !plugin.commandList.contains(where: { $0.name.hasPrefix(word) }) {
            r.bad.append("\(plugin.title) has no command called \(r.cmdText)")
        }
        guard let cmd = r.cmd else { return r }

        let args = cmd.arguments
        var p = k
        let end = { () -> Int in
            var e = chars.count
            while e > 0, chars[e - 1].isWhitespace { e -= 1 }
            return e
        }()
        for (n, arg) in args.enumerated() {
            while p < chars.count, chars[p].isWhitespace { p += 1 }
            if p >= chars.count {
                if arg.isRequired { r.missing.append(arg.name) }
                if r.argIndex < 0, r.cmdDone { r.argIndex = n; r.argStart = p; r.argLength = 0 }
                continue
            }
            var q: Int
            if n == args.count - 1, arg.kind == "text" {
                q = max(p, end)
            } else {
                q = p
                while q < chars.count, !chars[q].isWhitespace { q += 1 }
            }
            let value = String(chars[p..<q])
            r.args[arg.name] = value
            r.argOrder.append(value)
            // The last one typed is the one being typed (the caret's at the end).
            r.argIndex = n; r.argStart = p; r.argLength = q - p
            if arg.kind == "number", Double(value) == nil {
                r.bad.append("“\(value)” isn’t a number (\(arg.name))")
            } else if arg.kind == "choice", let choices = arg.choices, !choices.isEmpty, !choices.contains(value),
                      !(q == chars.count && choices.contains(where: { $0.hasPrefix(value) })) {
                r.bad.append("\(arg.name) is one of: \(choices.joined(separator: ", "))")
            }
            p = q
            // Past it and on to the next (a space typed after it).
            if p < chars.count, chars[p].isWhitespace, n + 1 < args.count {
                var s = p
                while s < chars.count, chars[s].isWhitespace { s += 1 }
                if s >= chars.count { r.argIndex = n + 1; r.argStart = s; r.argLength = 0 }
            }
        }
        while p < chars.count, chars[p].isWhitespace { p += 1 }
        if p < chars.count { r.bad.append("/\(r.ns) \(cmd.name) doesn’t take that much") }
        if r.argIndex < 0, !args.isEmpty { r.argIndex = 0; r.argStart = chars.count }
        return r
    }

    /// A sent message that's a plugin command ("/music play …", as posted
    /// from the message box): its plugin and command as typed, and the rest.
    /// Only for a command the plugin really has (the desktop's
    /// renderMessageText).
    static func sentCommand(_ text: String, plugins: [ServerPlugin]) -> (ns: String, cmd: String, rest: String)? {
        guard text.first == "/" else { return nil }
        let chars = Array(text)
        var i = 1
        while i < chars.count, chars[i].isASCII, chars[i].isLetter || chars[i].isNumber || chars[i] == "-" { i += 1 }
        guard i > 1, i < chars.count, chars[i].isWhitespace else { return nil }
        var j = i
        while j < chars.count, chars[j].isWhitespace { j += 1 }
        var k = j
        while k < chars.count, chars[k].isASCII, chars[k].isLetter || chars[k].isNumber || chars[k] == "_" || chars[k] == "-" { k += 1 }
        guard k > j, k == chars.count || chars[k].isWhitespace else { return nil }
        let ns = String(chars[1..<i]), cmd = String(chars[j..<k])
        guard let plugin = plugins.first(where: { $0.id == ns.lowercased() }),
              plugin.commandList.contains(where: { $0.name == cmd.lowercased() }) else { return nil }
        return (ns, cmd, String(chars[k...]))
    }

    /// The argument being typed.
    var currentArg: PluginArg? {
        guard let cmd, argIndex >= 0, argIndex < cmd.arguments.count else { return nil }
        return cmd.arguments[argIndex]
    }

    /// Echo of what was asked, for the answer box.
    var summary: String {
        var s = "/\(ns) \(cmd?.name ?? "")"
        if !argOrder.isEmpty { s += " " + argOrder.joined(separator: " ") }
        return s
    }

    var argsJSON: String {
        (try? String(data: JSONEncoder().encode(args), encoding: .utf8)) ?? "{}"
    }
}
