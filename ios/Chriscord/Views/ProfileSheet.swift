import SwiftUI
import UIKit

/// Someone's profile card, like the desktop's: their banner (an image, else
/// their card colour, else a colour picked from their picture), the picture
/// large with a status dot, name, username, roles, join date, what they're
/// playing, About Me, and the key behind their name. An imported Discord
/// person nobody has claimed yet gets "This is me" instead of a bio.
/// Slides up from the bottom and scrolls; swipe it down or tap ✕.
struct ProfileSheet: View {
    let username: String
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var card: UserCard?
    @State private var failed: String?
    @State private var banner: UIImage?
    @State private var pictureColour: Color?
    @State private var identity: MemberIdentity?
    @State private var claimSent = false
    @State private var claiming = false
    /// Their picture, full screen (long-press it).
    @State private var viewingPicture = false
    @Namespace private var pictureNS

    private var p: Palette { store.palette }
    private var tint: Color? {
        guard let t = card?.tint, t.count == 7, t.hasPrefix("#") else { return nil }
        return Color(hex: t)
    }
    private var isOwn: Bool { username == store.username }
    private var online: Bool { isOwn || store.isOnline(username) }
    private var ownStatus: String {
        let s = store.status(username)
        return isOwn && s == "offline" ? "online" : s // you're here, whatever the list says
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                bannerView
                avatar
                details
            }
            // No bounce: pulling down at the top drags the whole card (its
            // edge stays with the banner) instead of opening a gap above it.
            .background(ScrollViewTweak { $0.bounces = false })
        }
        .scrollIndicators(.hidden)
        .background(cardBackground.ignoresSafeArea())
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(cardBackground)
        .presentationCornerRadius(24)
        .task(id: username) { await load() }
        .fullScreenCover(isPresented: $viewingPicture) {
            PictureViewer(username: username, namespace: pictureNS)
        }
    }

    /// Long-press the picture: open it full screen, as a message's pictures
    /// open (the desktop opens it with a click). Nothing for someone without
    /// one — the coloured letter isn't a picture.
    private func openPicture() {
        Task {
            let core = store.core
            var has = await AvatarCache.shared.image(for: username, core: core) != nil
            if !has, isOwn { has = core.c.ownAvatar() != nil }
            guard has else { return }
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            viewingPicture = true
        }
    }

    // MARK: Loading

    private func load() async {
        // The picture's colour fills the banner until (unless) a banner loads.
        async let picture = AvatarCache.shared.image(for: username, core: store.core)
        do {
            let c = try await store.userCard(username)
            withAnimation(.easeOut(duration: 0.2)) { card = c }
            claimSent = c.imported?.requested == true
            if c.hasBanner == true, let b = await store.userBanner(username) {
                withAnimation(.easeOut(duration: 0.25)) { banner = b }
            }
        } catch {
            failed = error.localizedDescription
        }
        if let img = await picture, let c = Self.bannerColour(img) {
            withAnimation(.easeOut(duration: 0.25)) { pictureColour = c }
        }
        if card?.imported == nil, let id = await store.identity(username), id.known {
            withAnimation(.easeOut(duration: 0.2)) { identity = id }
        }
    }

    // MARK: Top

    private var cardBackground: Color {
        guard let tint else { return p.bgMid }
        return Self.mix(tint, p.bgMid, 0.32)
    }

    private var sectionBackground: Color {
        tint == nil ? p.bgDark : Color.black.opacity(0.22)
    }

    private var bannerView: some View {
        ZStack {
            Rectangle().fill(tint ?? pictureColour ?? AvatarView.color(for: username))
            if let banner {
                Image(uiImage: banner).resizable().scaledToFill().transition(.opacity)
            }
        }
        .frame(height: 130)
        .frame(maxWidth: .infinity)
        .clipped()
        .overlay(alignment: .topTrailing) {
            CircleButton(icon: "close", label: "Close", size: 32) { dismiss() }
                .padding(14)
        }
    }

    private var avatar: some View {
        ZStack(alignment: .bottomTrailing) {
            AvatarView(username: username, size: 88, animated: true)
                .matchedTransitionSource(id: "pfp:\(username)", in: pictureNS)
                .contentShape(Circle())
                .onLongPressGesture(minimumDuration: 0.35) { openPicture() }
                .accessibilityAction(named: "View picture") { openPicture() }
                .padding(6)
                .background(cardBackground, in: Circle())
            StatusDot(status: ownStatus, size: 18)
                .padding(4)
                .background { cutout }
                .offset(x: -4, y: -4)
        }
        .padding(.leading, 14)
        .padding(.top, -50)
    }

    /// The gap cut around the status in the picture's edge: a ring for the
    /// dot, and for the phone a rounded rectangle that hugs it (the phone's
    /// taller than the dot, so a ring would leave it sticking out).
    @ViewBuilder private var cutout: some View {
        if ownStatus == "mobile" {
            // The phone's drawn 18 × 1.45 ≈ 26pt box, its body 560 / 960
            // of that wide and 880 / 960 tall (≈ 15 × 24): 3pt round it.
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(cardBackground)
                .frame(width: 21, height: 30)
        } else {
            Circle().fill(cardBackground)
        }
    }

    // MARK: Details

    private var details: some View {
        VStack(alignment: .leading, spacing: 12) {
            names
            if let failed {
                IconLabel("Couldn’t load their profile: \(failed)", icon: "warning", size: 16, spacing: 6)
                    .font(.footnote)
                    .foregroundStyle(p.textMuted)
            } else if card == nil {
                Spinner(size: 24).frame(maxWidth: .infinity).padding(.vertical, 24)
            }
            if online, let act = store.members.activities?[username], !act.name.isEmpty {
                section("Playing") {
                    HStack(spacing: 12) {
                        Icon("sports_esports", size: 26)
                            .foregroundStyle(p.accent)
                            .frame(width: 40, height: 40)
                            .background(p.bgLight.opacity(0.7), in: RoundedRectangle(cornerRadius: 10))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(act.name)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(p.textStrong)
                            if let since = Message.parseDate(act.since ?? "") {
                                // Ticks over each minute while the card's open.
                                TimelineView(.everyMinute) { ctx in
                                    Text(Self.playingFor(since, now: ctx.date))
                                        .font(.caption)
                                        .foregroundStyle(p.textMuted)
                                }
                            }
                        }
                    }
                }
            }
            if let card {
                if let im = card.imported {
                    importedSection(im)
                } else {
                    section("About Me") {
                        if let bio = card.bio?.trimmingCharacters(in: .whitespacesAndNewlines), !bio.isEmpty {
                            Text(Self.linked(bio))
                                .font(.subheadline)
                                .foregroundStyle(p.text)
                                .tint(p.accent)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            Text(isOwn ? "You haven’t written a bio yet." : "No bio yet.")
                                .font(.subheadline.italic())
                                .foregroundStyle(p.textMuted)
                        }
                    }
                }
            }
            if let roles = store.userRoles[username], !roles.isEmpty {
                section(roles.count == 1 ? "Role" : "Roles") {
                    FlowLayout(spacing: 6) {
                        ForEach(roles, id: \.self) { RolePill(role: $0) }
                    }
                }
            }
            if let identity { identitySection(identity) }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 28)
    }

    private var names: some View {
        let shown = store.displayName(username)
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Text(shown)
                    .font(.title2.weight(.heavy))
                    .foregroundStyle(store.nameColors[username] ?? p.textStrong)
                    .fixedSize(horizontal: false, vertical: true)
                if store.members.bots?.contains(username) == true { BotBadge() }
                if username == store.members.owner {
                    Icon("crown", size: 20)
                        .foregroundStyle(Color(hex: "#f0b232"))
                        .accessibilityLabel("Server owner")
                }
            }
            if shown != username {
                Text(username).font(.subheadline).foregroundStyle(p.text)
            }
            if online, let cs = store.members.custom?[username], !cs.isEmpty {
                CustomStatusLine(status: cs, emojiSize: 16)
                    .font(.subheadline)
                    .foregroundStyle(p.text)
                    .padding(.top, 4)
            }
            if let since = UserCard.parseDate(card?.memberSince) {
                Text("Member since \(since.formatted(date: .abbreviated, time: .omitted))")
                    .font(.caption)
                    .foregroundStyle(p.textMuted)
                    .padding(.top, 2)
            }
        }
    }

    private func importedSection(_ im: UserCard.Imported) -> some View {
        let whereFrom = im.source == "discord" ? "Discord" : im.source.capitalized
        let handle = (im.handle?.isEmpty == false && im.handle != im.name) ? " (@\(im.handle!))" : ""
        let first = UserCard.parseDate(im.firstMessage).map { " First message \($0.formatted(date: .abbreviated, time: .omitted))." } ?? ""
        return section("Imported from \(whereFrom)") {
            VStack(alignment: .leading, spacing: 10) {
                Text("\(im.name)\(handle) on \(whereFrom). Their messages were brought over, but nobody here has claimed them yet.\(first)")
                    .font(.subheadline)
                    .foregroundStyle(p.text)
                    .fixedSize(horizontal: false, vertical: true)
                if claimSent {
                    IconLabel("You’ve asked. The server owner will confirm it’s you.", icon: "schedule", size: 16, spacing: 6)
                        .font(.footnote)
                        .foregroundStyle(p.textMuted)
                } else {
                    Button {
                        claiming = true
                        Task {
                            if await store.requestClaim(username) {
                                UINotificationFeedbackGenerator().notificationOccurred(.success)
                                withAnimation { claimSent = true }
                            }
                            claiming = false
                        }
                    } label: {
                        HStack(spacing: 8) {
                            if claiming { Spinner(size: 16, color: .white) } else { Icon("verified_user", size: 18) }
                            Text("This is me").fontWeight(.semibold)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .foregroundStyle(.white)
                        .background(p.accent, in: RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(ChromePressStyle())
                    .disabled(claiming)
                }
            }
        }
    }

    private func identitySection(_ id: MemberIdentity) -> some View {
        let bad = id.changed
        return section("Identity", background: bad ? Color.ccRed.opacity(0.16) : nil) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 8) {
                    Icon(bad ? "gpp_maybe" : "lock", size: 18)
                        .foregroundStyle(bad ? Color.ccRedLight : p.textMuted)
                    Text(bad ? "Their key changed while you’ve been here. If they didn’t make a new account, someone may be pretending to be them. Check with them."
                         : id.isSelf ? "Your key" : "Compare this key with them to be sure it’s them")
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.subheadline)
                .foregroundStyle(bad ? Color.ccRedLight : p.text)
                Text("Key \(id.fingerprint)")
                    .font(.caption.monospaced())
                    .foregroundStyle(p.textMuted)
            }
        }
    }

    private func section<Content: View>(_ label: String, background: Color? = nil,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label.uppercased())
                .font(.caption2.weight(.heavy))
                .tracking(0.5)
                .foregroundStyle(p.textMuted)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(background ?? sectionBackground, in: RoundedRectangle(cornerRadius: 12))
        .transition(.opacity)
    }

    // MARK: Helpers

    /// "For 12 minutes", "For 2 hours 5 min", like the desktop's card.
    static func playingFor(_ since: Date, now: Date) -> String {
        let mins = max(0, Int(now.timeIntervalSince(since) / 60))
        if mins < 1 { return "Just started" }
        if mins < 60 { return "For \(mins) minute\(mins == 1 ? "" : "s")" }
        let h = mins / 60, m = mins % 60
        return "For \(h) hour\(h == 1 ? "" : "s")" + (m > 0 ? " \(m) min" : "")
    }

    /// A bio with its web links tappable.
    static func linked(_ text: String) -> AttributedString {
        var out = AttributedString(text)
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return out }
        let ns = text as NSString
        for m in detector.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            guard let url = m.url, let r = Range(m.range, in: text),
                  let lo = AttributedString.Index(r.lowerBound, within: out),
                  let hi = AttributedString.Index(r.upperBound, within: out) else { continue }
            out[lo..<hi].link = url
            out[lo..<hi].underlineStyle = .single
        }
        return out
    }

    /// a·t + b·(1−t).
    static func mix(_ a: Color, _ b: Color, _ t: Double) -> Color {
        var ar: CGFloat = 0, ag: CGFloat = 0, ab: CGFloat = 0, aa: CGFloat = 0
        var br: CGFloat = 0, bg: CGFloat = 0, bb: CGFloat = 0, ba: CGFloat = 0
        UIColor(a).getRed(&ar, green: &ag, blue: &ab, alpha: &aa)
        UIColor(b).getRed(&br, green: &bg, blue: &bb, alpha: &ba)
        let t = CGFloat(t)
        return Color(red: ar * t + br * (1 - t), green: ag * t + bg * (1 - t), blue: ab * t + bb * (1 - t))
    }

    /// The banner colour for a picture, the way the desktop (and Discord)
    /// pick one: shrink it, bucket the pixels by colour (skipping near-black,
    /// near-white and see-through ones), and average the biggest bucket.
    static func bannerColour(_ image: UIImage) -> Color? {
        guard let cg = image.cgImage else { return nil }
        let n = 32
        var px = [UInt8](repeating: 0, count: n * n * 4)
        let drawn = px.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: n, height: n, bitsPerComponent: 8,
                                      bytesPerRow: n * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: n, height: n))
            return true
        }
        guard drawn else { return nil }
        var buckets: [Int: (Int, Int, Int, Int)] = [:]
        var all = (0, 0, 0, 0)
        for i in stride(from: 0, to: px.count, by: 4) {
            let r = Int(px[i]), g = Int(px[i + 1]), b = Int(px[i + 2]), a = Int(px[i + 3])
            if a < 128 { continue }
            all = (all.0 + r, all.1 + g, all.2 + b, all.3 + 1)
            let mx = max(r, g, b), mn = min(r, g, b)
            if mx < 28 || mn > 232 { continue }
            let key = (r >> 5) << 6 | (g >> 5) << 3 | (b >> 5)
            let e = buckets[key] ?? (0, 0, 0, 0)
            buckets[key] = (e.0 + r, e.1 + g, e.2 + b, e.3 + 1)
        }
        let best = buckets.values.max { $0.3 < $1.3 } ?? all
        guard best.3 > 0 else { return nil }
        let c = Double(best.3) * 255
        return Color(red: Double(best.0) / c, green: Double(best.1) / c, blue: Double(best.2) / c)
    }
}

/// A role on someone's card: its colour as a dot, then its name.
private struct RolePill: View {
    let role: RoleTag
    @Environment(ChatStore.self) private var store

    var body: some View {
        let p = store.palette
        HStack(spacing: 5) {
            Circle().fill(role.color ?? p.textMuted).frame(width: 9, height: 9)
            Text(role.name).font(.caption.weight(.semibold)).foregroundStyle(p.text).lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(p.bgLight.opacity(0.7), in: Capsule())
    }
}
