import SwiftUI
import UIKit

/// The desktop's appearance settings: a theme colour (every panel shade is
/// derived from it), an accent colour, and an optional background picture
/// with blur and darkening. Same fields as the desktop's `appearance`
/// (client-settings.json) and a server's `theme` (/api/info).
struct Appearance: Equatable {
    var base: String?      // "#rrggbb", nil = default
    var accent: String?
    var blur: Double = 30  // 0–100 %
    var dim: Double = 40   // 0–100 %
    var image: UIImage?

    static let `default` = Appearance()

    static func == (a: Appearance, b: Appearance) -> Bool {
        a.base == b.base && a.accent == b.accent && a.blur == b.blur && a.dim == b.dim && a.image === b.image
    }

    /// From client-settings.json's "appearance" (image is a data: URL there).
    init(settings: [String: Any]) {
        base = Appearance.hex(settings["base"])
        accent = Appearance.hex(settings["accent"])
        blur = (settings["blur"] as? Double) ?? 30
        dim = (settings["dim"] as? Double) ?? 40
        if let s = settings["image"] as? String, let comma = s.firstIndex(of: ","), s.hasPrefix("data:image/"),
           let data = Data(base64Encoded: String(s[s.index(after: comma)...])) {
            image = UIImage(data: data)
        }
    }

    init() {}

    /// From a server's theme in /api/info (its picture is fetched separately).
    init(serverTheme t: [String: Any], image: UIImage?) {
        base = Appearance.hex(t["base"])
        accent = Appearance.hex(t["accent"])
        blur = (t["blur"] as? Double) ?? 30
        dim = (t["dim"] as? Double) ?? 40
        self.image = image
    }

    private static func hex(_ v: Any?) -> String? {
        guard let s = v as? String, s.count == 7, s.hasPrefix("#"), UInt32(s.dropFirst(), radix: 16) != nil else { return nil }
        return s.lowercased()
    }
}

/// Every colour the app uses, worked out from an Appearance exactly the way
/// the desktop's themeVars() does.
struct Palette: Equatable {
    var bgDarkest, bgDark, bgMid, bgLight, border: Color
    var accent, accentDim: Color
    var text, textMuted, textStrong: Color
    var isLight: Bool

    static let standard = Palette(Appearance.default)

    init(_ a: Appearance) {
        var darkest = "#0e1117", dark = "#1a1d27", mid = "#20232f", light = "#2a2d3e", border = "#2e3248"
        var accent = "#7289da", accentDim = "#4e5d94"
        var text = "#dcddde", muted = "#72767d", strong = "#ffffff"
        var isLight = false
        if let base = a.base {
            let (h, s, l) = HSL.from(hex: base)
            dark = base
            if l <= 0.55 {
                darkest = HSL.hex(h, s, max(0.02, l - 0.055)); mid = HSL.hex(h, s, l + 0.022)
                light = HSL.hex(h, s, l + 0.07); border = HSL.hex(h, s, l + 0.09)
            } else {
                isLight = true
                darkest = HSL.hex(h, s, min(0.99, l + 0.035)); mid = HSL.hex(h, s, l - 0.03)
                light = HSL.hex(h, s, l - 0.075); border = HSL.hex(h, s, l - 0.12)
                text = "#2e3338"; muted = "#5c6370"; strong = "#060607"
            }
        }
        if let ac = a.accent {
            let (h, s, l) = HSL.from(hex: ac)
            accent = ac; accentDim = HSL.hex(h, s, l * 0.68)
        }
        bgDarkest = Color(hex: darkest); bgDark = Color(hex: dark); bgMid = Color(hex: mid)
        bgLight = Color(hex: light); self.border = Color(hex: border)
        self.accent = Color(hex: accent); self.accentDim = Color(hex: accentDim)
        self.text = Color(hex: text); textMuted = Color(hex: muted); textStrong = Color(hex: strong)
        self.isLight = isLight
    }
}

enum HSL {
    static func from(hex: String) -> (Double, Double, Double) {
        let n = UInt32(hex.dropFirst(), radix: 16) ?? 0
        let r = Double(n >> 16 & 255) / 255, g = Double(n >> 8 & 255) / 255, b = Double(n & 255) / 255
        let mx = max(r, g, b), mn = min(r, g, b), l = (mx + mn) / 2
        var h = 0.0, s = 0.0
        if mx != mn {
            let d = mx - mn
            s = l > 0.5 ? d / (2 - mx - mn) : d / (mx + mn)
            if mx == r { h = (g - b) / d + (g < b ? 6 : 0) } else if mx == g { h = (b - r) / d + 2 } else { h = (r - g) / d + 4 }
            h *= 60
        }
        return (h, s, l)
    }

    static func hex(_ h: Double, _ s: Double, _ l: Double) -> String {
        let l = max(0, min(1, l))
        let a = s * min(l, 1 - l)
        func f(_ k: Double) -> String {
            let x = (k + h / 30).truncatingRemainder(dividingBy: 12)
            let v = Int((255 * (l - a * max(-1, min(x - 3, 9 - x, 1)))).rounded())
            return String(format: "%02x", max(0, min(255, v)))
        }
        return "#" + f(0) + f(8) + f(4)
    }
}

extension Color {
    init(hex: String) {
        let n = UInt32(hex.dropFirst(), radix: 16) ?? 0
        self.init(.sRGB, red: Double(n >> 16 & 255) / 255, green: Double(n >> 8 & 255) / 255, blue: Double(n & 255) / 255, opacity: 1)
    }
}

/// The backdrop behind a screen: the theme colour, or the background
/// picture blurred and darkened like the desktop's (#app-bg).
struct ThemeBackground: View {
    enum Kind { case chat, panel }
    var kind: Kind = .chat
    @Environment(ChatStore.self) private var store

    var body: some View {
        let a = store.appearance, p = store.palette
        ZStack {
            (kind == .chat ? p.bgDarkest : p.bgDark)
            if let img = a.image {
                GeometryReader { geo in
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .blur(radius: a.blur * 0.3, opaque: true) // the desktop's 0–100% → 0–30px
                        .clipped()
                }
                Color.black.opacity(a.dim / 100)
                // See-through panes over the picture, like the desktop's
                // --chat-bg / --pane-bg.
                (kind == .chat ? p.bgDarkest.opacity(0.45) : p.bgDark.opacity(0.72))
            }
        }
        .ignoresSafeArea()
    }
}
