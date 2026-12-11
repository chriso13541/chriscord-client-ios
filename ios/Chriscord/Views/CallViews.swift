import SwiftUI
import AVKit
import AVFoundation

// Calls, laid out like Discord's app: joining opens the call screen (the
// people as tiles, the controls along the bottom); swiping it down shrinks
// it to a little tile that floats over the app, showing whoever's talking,
// which you can drag anywhere and tap to bring the call back.

// MARK: - In the channel list

/// A voice channel in the drawer, with the people in it underneath. Tap
/// either to join (or, if you're in it, to open the call).
struct VoiceChannelRow: View {
    let board: Board
    @Environment(ChatStore.self) private var store

    var body: some View {
        let call = store.call
        let here = call.boardID == board.id
        let people = call.occupants(board.id)
        let dropped = (call.reconnecting[board.id] ?? []).filter { !people.contains($0) }
        let elsewhere = call.isOnOtherDevice(board.id)
        let p = store.palette
        VStack(alignment: .leading, spacing: 0) {
            // Not a Button: a Button keeps hold of a sideways swipe, and
            // its tap fired as you let go, opening the call screen.
            SwipeFriendlyButton {
                if !store.justSwipedDrawer { call.open(board) }
            } label: { pressed in
                HStack(spacing: 8) {
                    Icon("volume_up", size: 22).foregroundStyle(here ? Color.ccGreen : p.textMuted)
                    Text(board.name)
                        .font(.body.weight(here ? .semibold : .medium))
                        .foregroundStyle(here ? p.textStrong : p.text)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    if here {
                        Text(call.connection == "connected" ? "IN CALL" : "JOINING")
                            .font(.system(size: 10, weight: .heavy))
                            .foregroundStyle(Color.ccGreen)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.ccGreen.opacity(0.15), in: Capsule())
                    } else if elsewhere {
                        // You're in this call on your desktop (say): tapping
                        // moves it to this iPhone.
                        IconLabel("OTHER DEVICE", icon: "devices", size: 12, spacing: 3)
                            .font(.system(size: 10, weight: .heavy))
                            .foregroundStyle(p.textMuted)
                            .padding(.leading, 5).padding(.trailing, 6).padding(.vertical, 2)
                            .background(p.bgLight, in: Capsule())
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 44)
                .background(here ? p.bgLight : .clear, in: RoundedRectangle(cornerRadius: 10))
                .contentShape(Rectangle())
                .scaleEffect(pressed ? 0.97 : 1)
                .animation(.easeOut(duration: 0.1), value: pressed)
            }
            .accessibilityLabel(here ? "\(board.name), open the call"
                                : elsewhere ? "\(board.name), you're in it on another device. Move the call here"
                                : "Join \(board.name)")

            if !people.isEmpty || !dropped.isEmpty {
                // The people: tapping one opens the call too; holding one
                // opens their menu (volume, mute for you, moderation).
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(people + dropped, id: \.self) { user in
                        VoiceOccupantRow(user: user, boardID: board.id, dropped: dropped.contains(user))
                            .contentShape(Rectangle())
                            .onTapGesture { if !store.justSwipedDrawer { call.open(board) } }
                            .onLongPressGesture(minimumDuration: 0.4) { call.openMenu(for: user) }
                    }
                }
                .padding(.leading, 30)
                .padding(.bottom, 4)
            }
        }
        .padding(.horizontal, 8)
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: people)
    }
}

/// Someone in a voice channel: picture (ringed green while they talk, in
/// your own call), name, and their mute / deafen.
private struct VoiceOccupantRow: View {
    let user: String
    let boardID: String
    let dropped: Bool
    @Environment(ChatStore.self) private var store

    var body: some View {
        let call = store.call
        let p = store.palette
        let talking = call.boardID == boardID && call.speaking.contains(user)
        let st = call.status(user)
        // You, in this call on another device: greyed, with the desktop's
        // devices icon.
        let otherDevice = user == call.me && call.boardID != boardID
        HStack(spacing: 8) {
            AvatarView(username: user, size: 26)
                .padding(2)
                .overlay(Circle().strokeBorder(Color.ccGreen, lineWidth: talking ? 2 : 0))
                .animation(.easeOut(duration: 0.15), value: talking)
            Text(store.displayName(user))
                .font(.subheadline.weight(talking ? .semibold : .regular))
                .foregroundStyle(talking ? p.textStrong : p.textMuted)
                .lineLimit(1)
            Spacer(minLength: 4)
            if call.screenOn.contains(user) {
                LivePill()
            }
            if otherDevice {
                Icon("devices", size: 16)
                    .foregroundStyle(p.textMuted)
                    .accessibilityLabel("On your other device")
            }
            MuteBadges(user: user, status: st, size: 16)
        }
        .frame(height: 34)
        .opacity(dropped || otherDevice ? 0.45 : 1)
        .accessibilityElement(children: .combine)
    }
}

/// Red mic / headset icons for someone muted or deafened (server-muted
/// shows the same, dimmer).
struct MuteBadges: View {
    let user: String
    let status: PeerMute
    var size: CGFloat = 16
    /// On the call screen: the call's server's server mutes (it may not be
    /// the one on screen).
    var onCall = false
    @Environment(ChatStore.self) private var store

    var body: some View {
        let call = store.call
        let serverMuted = onCall ? call.callServerMuted : call.serverMuted
        let serverDeafened = onCall ? call.callServerDeafened : call.serverDeafened
        HStack(spacing: 3) {
            if user != call.me, call.audio(user).muted {
                Icon("volume_off", size: size).foregroundStyle(store.palette.textMuted)
                    .accessibilityLabel("Muted by you")
            }
            if serverMuted.contains(user) {
                Icon("mic_off", size: size).foregroundStyle(Color.ccRed.opacity(0.6))
            } else if status.muted || status.deafened {
                Icon("mic_off", size: size).foregroundStyle(Color.ccRed)
            }
            if serverDeafened.contains(user) {
                Icon("headset_off", size: size).foregroundStyle(Color.ccRed.opacity(0.6))
            } else if status.deafened {
                Icon("headset_off", size: size).foregroundStyle(Color.ccRed)
            }
        }
    }
}

// MARK: - Over the whole app

/// The call screen and the little tile, over everything; and the
/// microphone questions.
struct CallOverlay: View {
    @Environment(ChatStore.self) private var store

    static var screenHeight: CGFloat {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        return scene?.screen.bounds.height ?? 1000
    }

    var body: some View {
        let call = store.call
        ZStack {
            // Only over the chat: in the drawer, tap the call's voice channel
            // (or the people in it) for the call screen.
            if call.inCall && !call.presented && !store.drawerShowing {
                FloatingCallTile()
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
            if call.inCall && call.presented {
                CallScreen()
                    // Down by the whole screen's height, not the view's:
                    // its background reaches past the safe area, and moving
                    // it only its own height left that part showing at the
                    // bottom until the animation's tail ran out.
                    .transition(.offset(y: Self.screenHeight + 40))
                    .zIndex(1)
            }
        }
        // Up with a spring; down fast at first, easing off once it's off the screen (the end of the curve happens out of sight).
        .animation(call.presented ? .spring(response: 0.42, dampingFraction: 0.88) : .easeOut(duration: 0.3),
                   value: call.presented)
        .animation(.spring(response: 0.42, dampingFraction: 0.88), value: call.inCall)
        .animation(.easeOut(duration: 0.2), value: store.drawerShowing)
        // Watching someone's screen share: full screen (StreamViewer.swift).
        // Shrinking it keeps watching; the stream's tile in the call shows
        // the picture, and the red button there stops watching.
        .fullScreenCover(isPresented: Binding(get: { call.watching != nil && call.streamPresented },
                                              set: { if !$0 { call.streamPresented = false } })) {
            StreamViewer()
        }
        // Holding someone (their tile, or their row in the drawer).
        .sheet(item: Binding(get: { call.menuUser.map(ProfileTarget.init) },
                             set: { call.menuUser = $0?.id })) { CallUserSheet(user: $0.id) }
        // "View profile" from that menu, once it's down.
        .background(
            Color.clear.sheet(item: Binding(get: { call.profileUser.map(ProfileTarget.init) },
                                            set: { call.profileUser = $0?.id })) { ProfileSheet(username: $0.id) }
        )
        // The whole screen, even with nothing in it (no call): the modals
        // below are laid out in this view's size, and an empty ZStack has
        // none, which squeezed them into a sliver. Empty space takes no
        // touches, so the app underneath still works.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .chriscordModal(
            isPresented: Binding(get: { call.micExplain },
                                 set: { call.micExplain = $0; if !$0 { call.micPromptClosed() } }),
            title: "Use your microphone?",
            message: "Chriscord needs your microphone so people in the call can hear you. Your voice is encrypted on this iPhone before it leaves, so only the people in the call can hear it. iOS will ask you next.",
            actions: [ModalAction(label: "Continue") { call.askForMicrophone() }])
        .chriscordModal(
            isPresented: Binding(get: { call.micDenied },
                                 set: { call.micDenied = $0; if !$0 { call.micPromptClosed() } }),
            title: "Microphone is off for Chriscord",
            message: "Turn on Microphone for Chriscord in Settings so people can hear you."
                + (call.pendingJoin != nil ? " You can still join and listen." : ""),
            actions: [ModalAction(label: "Open Settings") { call.openSettings() }]
                + (call.pendingJoin != nil
                   ? [ModalAction(label: "Join muted", kind: .ghost) { call.joinWithoutMicrophone() }] : []))
    }
}

// MARK: - The call screen

struct CallScreen: View {
    @Environment(ChatStore.self) private var store
    @State private var drag: CGFloat = 0
    @State private var showingEncryption = false

    var body: some View {
        let call = store.call
        let p = store.palette
        // The content stays inside the safe area (clear of the Dynamic
        // Island and the home bar); the background is a shape of its own
        // that reaches the screen's edges, rounded while you swipe it
        // down. (Clipping the whole thing to a rounded shape cut the
        // background back to the safe area, and the chat showed through
        // above and below.)
        GeometryReader { geo in
            VStack(spacing: 0) {
                header
                statusLine
                tiles(width: geo.size.width)
                CallControls(onChat: minimize, onEncryption: { showingEncryption = true })
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                RoundedRectangle(cornerRadius: drag > 0 ? 36 : 0, style: .continuous)
                    .fill(p.bgDarkest)
                    .ignoresSafeArea()
            }
            .scaleEffect(1 - min(drag, 400) / 2400, anchor: .top)
            .offset(y: drag)
            .simultaneousGesture(
                DragGesture(minimumDistance: 14)
                    .onChanged { v in
                        let dy = v.translation.height
                        if dy > 0, abs(dy) > abs(v.translation.width) { drag = dy }
                    }
                    .onEnded { v in
                        if drag > 140 || v.predictedEndTranslation.height > 420 {
                            minimize()
                        } else {
                            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { drag = 0 }
                        }
                    }
            )
        }
        .sheet(isPresented: $showingEncryption) { CallEncryptionSheet() }
        .onChange(of: call.presented) { _, on in if on { drag = 0 } }
    }

    /// Down and away, from wherever a swipe left it (drag stays as it is
    /// while it goes — setting it back to 0 first pulled it back up a
    /// little before it left; it's reset when the call screen next opens).
    private func minimize() {
        withAnimation(.easeOut(duration: 0.3)) {
            store.call.presented = false
        }
    }

    private var header: some View {
        let call = store.call
        let p = store.palette
        return HStack(spacing: 10) {
            CircleButton(icon: "expand_more", label: "Shrink the call", size: 40, action: minimize)
            Button { showingEncryption = true } label: {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 4) {
                        Text(call.boardName)
                            .font(.title3.weight(.heavy))
                            .foregroundStyle(p.textStrong)
                            .lineLimit(1)
                        Icon("chevron_right", size: 20).foregroundStyle(p.textMuted)
                    }
                    // The call's on another server than the one on screen.
                    if call.away != nil, !call.callServerName.isEmpty {
                        Text(call.callServerName)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(p.textMuted)
                            .lineLimit(1)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(ChromePressStyle())
            .accessibilityHint("Shows the call's encryption")
            Spacer(minLength: 0)
            if call.away != nil, let server = store.savedServer(call.callDomain) {
                // Back to the call's server (its connection's still open:
                // it comes straight back).
                CircleButton(icon: "dns", label: "Go to \(server.name)", size: 40) {
                    minimize()
                    Task { _ = await store.switchServer(to: server) }
                }
            }
            NoiseButton()
            AudioRouteButton()
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 4)
        .overlay(alignment: .top) {
            // A grab handle: it swipes down.
            Capsule().fill(p.textMuted.opacity(0.5)).frame(width: 36, height: 5).offset(y: -2)
        }
    }

    /// Connecting / reconnecting, or the lock — and a warning when nobody
    /// can hear you.
    @ViewBuilder private var statusLine: some View {
        let call = store.call
        let p = store.palette
        let enc = call.encryption
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                switch call.connection {
                case "connected":
                    Icon("lock", size: 14).foregroundStyle(Color.ccGreen)
                    Text(enc.active ? "End-to-end encrypted" : "Connected")
                case "failed", "reconnecting", "disconnected":
                    Spinner(size: 12, color: Color.ccYellow)
                    Text("Reconnecting…")
                default:
                    Spinner(size: 12)
                    Text("Connecting…")
                }
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(p.textMuted)
            if let why = enc.noKeys, !why.isEmpty, call.participants.count > 1 {
                HStack(alignment: .top, spacing: 8) {
                    Icon("warning", size: 16)
                    Text("Others can’t hear you yet: \(why).")
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.footnote)
                .foregroundStyle(Color.ccYellow)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.ccYellow.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                .padding(.horizontal, 16)
            }
        }
        .padding(.bottom, 6)
        .animation(.easeOut(duration: 0.2), value: call.connection)
    }

    /// Two to a row; an odd one out sits in the middle (as Discord).
    private func tiles(width: CGFloat) -> some View {
        let call = store.call
        let people = call.participants
        // Everyone, then a tile for each screen being shared (as the
        // desktop's call shows them).
        let entries = people.map { CallEntry(user: $0, screen: false) }
            + people.filter { $0 != call.me && call.callScreenOn.contains($0) }.map { CallEntry(user: $0, screen: true) }
        let gap: CGFloat = 14
        let alone = entries.count == 1
        let side = alone ? min(width - 64, 300) : (width - gap * 3) / 2
        let rows = stride(from: 0, to: entries.count, by: 2).map { Array(entries[$0..<min($0 + 2, entries.count)]) }
        let grid = VStack(spacing: gap) {
            ForEach(rows, id: \.self) { row in
                HStack(spacing: gap) {
                    ForEach(row, id: \.self) { e in
                        if e.screen {
                            StreamTile(user: e.user, side: side)
                        } else {
                            ParticipantTile(user: e.user, side: side)
                        }
                    }
                }
            }
            if alone {
                Text("Nobody else is here yet")
                    .font(.subheadline)
                    .foregroundStyle(store.palette.textMuted)
                    .padding(.top, 6)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        return ViewThatFits(in: .vertical) {
            VStack { Spacer(minLength: 0); grid; Spacer(minLength: 0) }
            ScrollView { grid }
        }
        .frame(maxHeight: .infinity)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: entries)
    }
}

private struct CallEntry: Hashable {
    var user: String
    var screen: Bool
}

/// The desktop's red LIVE label.
struct LivePill: View {
    var body: some View {
        Text("LIVE")
            .font(.system(size: 10, weight: .heavy))
            .foregroundStyle(.white)
            .padding(.horizontal, 5).padding(.vertical, 1.5)
            .background(Color.ccRed, in: RoundedRectangle(cornerRadius: 4))
            .accessibilityLabel("Sharing their screen")
    }
}

/// Someone's screen share in the call (the desktop's "is sharing their
/// screen" tile). Watching starts only from its Watch Stream button — the
/// whole tile used to be the button, so a swipe across the call (to shrink
/// it, say) that started on the tile could start watching. Once you're
/// watching, tapping the picture opens it full screen again.
private struct StreamTile: View {
    let user: String
    let side: CGFloat
    @Environment(ChatStore.self) private var store

    var body: some View {
        let call = store.call
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let live = call.watching == user && !call.streamPresented
        ZStack {
            shape.fill(RadialGradient(colors: [Color(hex: "#232a36"), Color(hex: "#0b0d11")],
                                      center: UnitPoint(x: 0.5, y: 0.4), startRadius: 0, endRadius: side * 0.8))
            if live {
                // Still watching, shrunk: the picture itself. A tap (not a
                // swipe) brings it back full screen.
                StreamVideoView(video: call.streamVideo)
                    .contentShape(shape)
                    .onTapGesture { call.expandStream() }
                VStack {
                    Spacer()
                    HStack {
                        Text("\(store.displayName(user))'s stream")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                        Spacer()
                    }
                }
                .padding(8)
                .allowsHitTesting(false)
            } else {
                VStack(spacing: 8) {
                    Icon("screen_share", size: 30).foregroundStyle(.white.opacity(0.85))
                    Text("\(store.displayName(user))'s stream")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.85))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .padding(.horizontal, 10)
                    Button { call.watch(user) } label: {
                        Text("Watch Stream")
                            .font(.footnote.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(store.palette.accent, in: RoundedRectangle(cornerRadius: 6))
                            .contentShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(ChromePressStyle())
                    .accessibilityLabel("Watch \(store.displayName(user))'s stream")
                }
            }
            VStack {
                HStack { LivePill(); Spacer() }
                Spacer()
            }
            .padding(8)
            .allowsHitTesting(false)
        }
        .frame(width: side, height: side)
        .clipShape(shape)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(store.displayName(user))'s screen")
    }
}

/// One person in the call, styled like the desktop's tiles: their picture
/// on a tile of their profile colour (else their own colour), their name
/// in a chip at the bottom left with their mute and deafen, outlined green
/// while they talk. Hold it for their menu.
private struct ParticipantTile: View {
    let user: String
    let side: CGFloat
    @Environment(ChatStore.self) private var store

    var body: some View {
        let call = store.call
        let talking = call.speaking.contains(user)
        let st = call.callStatus(user)
        let peer = call.encryption.peers.first { $0.user == user }
        let tile = call.tileColor(user)
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        ZStack {
            shape.fill(tile.color)
            // The desktop darkens the colour a little (less for a chosen one).
            shape.fill(.black.opacity(tile.tinted ? 0.1 : 0.28))
            AvatarView(username: user, size: side * 0.42)
                .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
            VStack(alignment: .leading) {
                HStack {
                    Spacer()
                    if let peer, peer.status != "ok" {
                        PeerKeyBadge(status: peer.status)
                    }
                }
                Spacer()
                HStack(spacing: 6) {
                    AvatarView(username: user, size: 18)
                    Text(user == call.me ? "\(store.displayName(user)) (you)" : store.displayName(user))
                        .lineLimit(1)
                    if call.callScreenOn.contains(user) { LivePill() }
                    MuteBadges(user: user, status: st, size: 15, onCall: true)
                }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.leading, 5).padding(.trailing, 8).padding(.vertical, 4)
                .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
            }
            .padding(8)
        }
        .frame(width: side, height: side)
        .clipShape(shape)
        .overlay(shape.strokeBorder(Color.ccGreen, lineWidth: talking ? 2.5 : 0))
        .animation(.easeOut(duration: 0.15), value: talking)
        .contentShape(shape)
        .onLongPressGesture(minimumDuration: 0.4) { call.openMenu(for: user, fromCall: true) }
        .task(id: user) { await call.loadTint(user) }
        .accessibilityElement(children: .combine)
        .accessibilityValue(talking ? "talking" : (st.deafened ? "deafened" : (st.muted ? "muted" : "")))
        .accessibilityAction(named: "Options") { call.openMenu(for: user, fromCall: true) }
    }
}

/// A key problem with one person, on their tile.
private struct PeerKeyBadge: View {
    let status: String

    var body: some View {
        let (icon, color): (String, Color) = switch status {
        case "changed": ("warning", .ccRed)
        case "unsupported", "unapproved": ("lock_open", .ccYellow)
        default: ("schedule", .white.opacity(0.8)) // keys on their way
        }
        Icon(icon, size: 16)
            .foregroundStyle(color)
            .padding(6)
            .background(.black.opacity(0.45), in: Circle())
    }
}

// MARK: - The controls

struct CallControls: View {
    var onChat: () -> Void
    var onEncryption: () -> Void
    @Environment(ChatStore.self) private var store

    var body: some View {
        let call = store.call
        let p = store.palette
        VStack(spacing: 12) {
            Capsule().fill(p.textMuted.opacity(0.4)).frame(width: 36, height: 4)
            HStack {
                ControlButton(icon: call.deafened ? "headset_off" : "headphones",
                              label: call.deafened ? "Undeafen" : "Deafen",
                              style: call.deafened ? .alert : .normal) { call.toggleDeafen() }
                Spacer(minLength: 0)
                ControlButton(icon: call.muted ? "mic_off" : "mic",
                              label: call.muted ? "Unmute" : "Mute",
                              style: call.muted ? .alert : .lit) { call.toggleMute() }
                Spacer(minLength: 0)
                ControlButton(icon: "chat_bubble", label: "Back to the chat", style: .normal, action: onChat)
                Spacer(minLength: 0)
                ControlButton(icon: call.encryption.active ? "verified_user" : "lock",
                              label: "Encryption", style: .normal, action: onEncryption)
                Spacer(minLength: 0)
                // Watching a stream, the red button stops watching; with none,
                // it leaves the call.
                if call.watching != nil {
                    ControlButton(icon: "stop_screen_share", label: "Stop watching the stream", style: .hangUp) {
                        call.stopWatching()
                    }
                } else {
                    ControlButton(icon: "call_end", label: "Leave the call", style: .hangUp) { call.leave() }
                }
            }
        }
        .padding(.top, 10)
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
        .background(p.bgDark, in: RoundedRectangle(cornerRadius: 30, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 30, style: .continuous).strokeBorder(p.border, lineWidth: 1))
    }
}

private struct ControlButton: View {
    enum Style { case normal, lit, alert, hangUp }
    let icon: String
    let label: String
    let style: Style
    let action: () -> Void
    @Environment(ChatStore.self) private var store

    var body: some View {
        let p = store.palette
        let (bg, fg): (Color, Color) = switch style {
        case .normal: (p.bgLight, p.text)
        case .lit: (.white, Color(hex: "#1a1d27"))
        case .alert: (Color.ccRed.opacity(0.2), Color.ccRed)
        case .hangUp: (Color.ccRed, .white)
        }
        Button(action: action) {
            Icon(icon, size: 28)
                .foregroundStyle(fg)
                .frame(width: 60, height: 60)
                .background(bg, in: Circle())
        }
        .buttonStyle(ChromePressStyle())
        .accessibilityLabel(label)
        .animation(.spring(response: 0.25, dampingFraction: 0.7), value: style)
    }
}

/// Noise suppression (RNNoise), like the desktop's call button: lit while
/// it's on. Tap to switch it; hold your own tile for what it does.
private struct NoiseButton: View {
    @Environment(ChatStore.self) private var store

    var body: some View {
        let call = store.call
        let p = store.palette
        let on = call.noiseSuppression
        Button { call.setNoiseSuppression(!on, announce: true) } label: {
            Icon("graphic_eq", size: 22)
                .foregroundStyle(on ? .white : p.textMuted)
                .frame(width: 40, height: 40)
                .background(on ? p.accent : p.bgMid, in: Circle())
                .overlay(Circle().strokeBorder(on ? .clear : p.border, lineWidth: 1))
        }
        .buttonStyle(ChromePressStyle())
        .accessibilityLabel("Noise suppression")
        .accessibilityValue(on ? "on" : "off")
        .animation(.easeOut(duration: 0.15), value: on)
    }
}

/// Where the call's sound goes (speaker, the phone at your ear, AirPods…):
/// iOS's own route picker behind Chriscord's button.
struct AudioRouteButton: View {
    @Environment(ChatStore.self) private var store
    @State private var route = AudioRouteButton.current()

    var body: some View {
        ZStack {
            Icon(route.icon, size: 22)
                .foregroundStyle(Color(hex: "#1a1d27"))
                .frame(width: 40, height: 40)
                .background(.white, in: Circle())
            RoutePicker()
                .frame(width: 40, height: 40)
        }
        .accessibilityElement()
        .accessibilityLabel("Sound: \(route.name)")
        .accessibilityHint("Choose where the call plays")
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { _ in
            DispatchQueue.main.async { route = AudioRouteButton.current() }
        }
    }

    static func current() -> (icon: String, name: String) {
        guard let out = AVAudioSession.sharedInstance().currentRoute.outputs.first else { return ("volume_up", "Speaker") }
        switch out.portType {
        case .builtInSpeaker: return ("volume_up", "Speaker")
        case .builtInReceiver: return ("volume_up", "iPhone")
        default: return ("headphones", out.portName)
        }
    }

    /// AVRoutePickerView with its own glyph hidden; taps go through to it.
    private struct RoutePicker: UIViewRepresentable {
        func makeUIView(context: Context) -> AVRoutePickerView {
            let v = AVRoutePickerView()
            v.tintColor = .clear
            v.activeTintColor = .clear
            v.prioritizesVideoDevices = false
            return v
        }
        func updateUIView(_ v: AVRoutePickerView, context: Context) {}
    }
}

// MARK: - The little tile

/// The call, shrunk: whoever's talking (or you), outlined green while they
/// talk. Drag it anywhere — it settles against the nearer side — and tap
/// it to bring the call back.
struct FloatingCallTile: View {
    @Environment(ChatStore.self) private var store
    @State private var dragging: CGSize = .zero
    private let side: CGFloat = 104

    /// Watching a stream (and not full screen): the tile becomes the stream
    /// itself, shaped like it, like Discord's little player.
    private var streaming: Bool {
        let call = store.call
        return call.watching != nil && !call.streamPresented && !call.pipActive
    }

    /// The tile's size: square for the call, the stream's shape for a stream
    /// (wide ones 216 across, tall ones 200 high).
    private func size(in screen: CGSize) -> CGSize {
        guard streaming else { return CGSize(width: side, height: side) }
        let s = store.call.streamSize ?? CGSize(width: 16, height: 9)
        let aspect = max(0.3, min(3, s.width / max(s.height, 1)))
        let maxWidth = min(216, screen.width * 0.6)
        if aspect >= 1 { return CGSize(width: maxWidth, height: (maxWidth / aspect).rounded()) }
        return CGSize(width: (200 * aspect).rounded(), height: 200)
    }

    var body: some View {
        let call = store.call
        let p = store.palette
        let user = call.tileUser
        let talking = call.speaking.contains(user)
        GeometryReader { geo in
            let box = size(in: geo.size)
            let home = defaultCenter(box, in: geo.size)
            // Changing shape (a stream starting or ending), it stays against
            // its side: the square call tile snaps back to the edge the
            // wider stream reached, rather than floating where its middle was.
            let center = call.tileCenter.map { settle($0, box, in: geo.size, toSide: true) } ?? home
            ZStack {
                if streaming {
                    streamFace
                } else {
                    callFace(user: user)
                }
            }
            .frame(width: box.width, height: box.height)
            .clipShape(RoundedRectangle(cornerRadius: streaming ? 14 : 26, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: streaming ? 14 : 26, style: .continuous)
                    .strokeBorder(talking && !streaming ? Color.ccGreen : p.border, lineWidth: talking && !streaming ? 3 : 1)
            )
            .shadow(color: .black.opacity(0.4), radius: 14, y: 6)
            .scaleEffect(dragging == .zero ? 1 : 1.05)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { call.tileFrame = $0 }
            .onDisappear { call.tileFrame = .null }
            .position(x: center.x + dragging.width, y: center.y + dragging.height)
            .animation(.easeOut(duration: 0.15), value: talking)
            .animation(.spring(response: 0.3, dampingFraction: 0.8), value: user)
            .animation(.spring(response: 0.38, dampingFraction: 0.82), value: streaming)
            .animation(.spring(response: 0.38, dampingFraction: 0.82), value: call.streamSize)
            .task(id: user) { await call.loadTint(user) }
            .gesture(
                DragGesture(minimumDistance: 4)
                    .onChanged { dragging = $0.translation }
                    .onEnded { v in
                        let flung = CGPoint(x: center.x + v.predictedEndTranslation.width,
                                            y: center.y + v.predictedEndTranslation.height)
                        withAnimation(.spring(response: 0.38, dampingFraction: 0.78)) {
                            call.tileCenter = settle(flung, box, in: geo.size, toSide: true)
                            dragging = .zero
                        }
                    }
            )
            .onTapGesture {
                withAnimation(.spring(response: 0.42, dampingFraction: 0.88)) {
                    // The stream: full screen. The call: its screen.
                    if streaming { call.expandStream() } else { call.presented = true }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(streaming ? "\(store.displayName(call.watching ?? ""))'s stream" : "Call in \(call.boardName)")
            .accessibilityValue(!streaming && talking ? "\(store.displayName(user)) is talking" : "")
            .accessibilityHint(streaming ? "Opens the stream" : "Opens the call")
            .accessibilityAddTraits(.isButton)
        }
    }

    /// The call: whoever's talking, on their colour.
    @ViewBuilder private func callFace(user: String) -> some View {
        let call = store.call
        RoundedRectangle(cornerRadius: 26, style: .continuous)
            .fill(call.tileColor(user).color)
        RoundedRectangle(cornerRadius: 26, style: .continuous)
            .fill(.black.opacity(call.tileColor(user).tinted ? 0.1 : 0.28))
        AvatarView(username: user, size: side * 0.6)
            .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
            .id(user)
            .transition(.scale.combined(with: .opacity))
        VStack {
            HStack {
                Spacer()
                if call.connection != "connected" {
                    Spinner(size: 12).padding(6)
                }
            }
            Spacer()
            HStack {
                muteBadge
                Spacer()
            }
        }
        .padding(6)
    }

    /// The stream: its picture, with who it is and your mute along the bottom.
    @ViewBuilder private var streamFace: some View {
        let call = store.call
        Color.black
        StreamVideoView(video: call.streamVideo)
        if call.streamSize == nil {
            Spinner(size: 18, color: .white)
        }
        VStack {
            Spacer()
            HStack(spacing: 4) {
                Text(store.displayName(call.watching ?? ""))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 5))
                Spacer(minLength: 0)
                muteBadge
            }
        }
        .padding(6)
    }

    @ViewBuilder private var muteBadge: some View {
        let call = store.call
        if call.muted || call.deafened {
            Icon(call.deafened ? "headset_off" : "mic_off", size: 14)
                .foregroundStyle(.white)
                .padding(5)
                .background(Color.ccRed, in: Circle())
        }
    }

    private func defaultCenter(_ box: CGSize, in size: CGSize) -> CGPoint {
        CGPoint(x: size.width - box.width / 2 - 12, y: 100 + box.height / 2)
    }

    /// Kept on the screen; let go of, against the nearer side.
    private func settle(_ pt: CGPoint, _ box: CGSize, in size: CGSize, toSide: Bool = false) -> CGPoint {
        let left = box.width / 2 + 12, right = size.width - box.width / 2 - 12
        let x = toSide ? (pt.x < size.width / 2 ? left : right) : min(max(pt.x, left), right)
        let y = min(max(pt.y, box.height / 2 + 8), size.height - box.height / 2 - 8)
        return CGPoint(x: x, y: y)
    }
}

// MARK: - Encryption

/// The call's encryption: the call code to compare out loud, and how each
/// person's keys are doing.
struct CallEncryptionSheet: View {
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let call = store.call
        let enc = call.encryption
        let p = store.palette
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: "Encryption", subtitle: call.boardName) { dismiss() }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if !enc.active {
                        EmptyState(icon: "lock", title: "Setting up encryption",
                                   text: "The call's keys are being swapped. Nothing plays until they are.")
                    } else {
                        VStack(alignment: .leading, spacing: 8) {
                            FieldLabel("Call code")
                            Text(enc.code)
                                .font(.system(size: 24, weight: .heavy, design: .monospaced))
                                .foregroundStyle(p.textStrong)
                                .minimumScaleFactor(0.6)
                                .lineLimit(1)
                                .textSelection(.enabled)
                            FieldNote("Everyone in the call should see the same code. Read it out to each other: if it's different for someone, someone's being listened in on.")
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(p.bgMid, in: RoundedRectangle(cornerRadius: 12))

                        if let why = enc.noKeys, !why.isEmpty {
                            ErrorBox("Nobody gets this iPhone's call key, so they can't hear you: \(why). You can still hear them.")
                        }

                        if !enc.peers.isEmpty {
                            VStack(alignment: .leading, spacing: 0) {
                                ForEach(enc.peers, id: \.self) { peer in
                                    HStack(spacing: 10) {
                                        AvatarView(username: peer.user, size: 32)
                                        Text(store.displayName(peer.user))
                                            .foregroundStyle(p.text)
                                            .lineLimit(1)
                                        Spacer()
                                        Text(Self.label(peer.status))
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(Self.color(peer.status))
                                            .multilineTextAlignment(.trailing)
                                    }
                                    .padding(.vertical, 8)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .background(p.bgMid, in: RoundedRectangle(cornerRadius: 12))
                        }
                        FieldNote("Your voice is encrypted on this iPhone with a key only the people in the call get (and only those the server's signed member list allows). The server passes it on but can't hear it. The key changes whenever someone joins or leaves.")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
        }
        .background(p.bgDark)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(p.bgDark)
        .presentationCornerRadius(24)
    }

    static func label(_ status: String) -> String {
        switch status {
        case "ok": return "Encrypted"
        case "waiting": return "Swapping keys…"
        case "unsupported": return "App can't encrypt — needs updating"
        case "changed": return "Identity key changed!"
        case "playonly": return "Bot — hears nothing"
        case "unapproved": return "Not on the member list — can't hear you"
        default: return status
        }
    }

    static func color(_ status: String) -> Color {
        switch status {
        case "ok", "playonly": return .ccGreen
        case "changed": return .ccRed
        case "waiting": return .secondary
        default: return .ccYellow
        }
    }
}

// MARK: - Someone's menu

/// Holding someone in a call: how loud they are for you, muting them for
/// you, and — if your roles allow it and you outrank them — server mute,
/// server deafen, moving them and disconnecting them (the desktop's
/// right-click menu on a call member).
struct CallUserSheet: View {
    let user: String
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var confirmDisconnect = false

    var body: some View {
        let call = store.call
        let p = store.palette
        let me = user == call.me
        let mod = call.canModerate(user)
        let inVoice = (call.menuFromCall ? call.callChannels : call.channels).values.contains { $0.contains(user) }
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                AvatarView(username: user, size: 52)
                VStack(alignment: .leading, spacing: 2) {
                    Text(store.displayName(user))
                        .font(.title3.weight(.heavy))
                        .foregroundStyle(p.textStrong)
                        .lineLimit(1)
                    if store.displayName(user) != user {
                        Text(user).font(.caption).foregroundStyle(p.textMuted)
                    }
                }
                Spacer()
                CircleButton(icon: "close", label: "Close", size: 32) { dismiss() }
            }
            .padding(.horizontal, 16)
            .padding(.top, 18)
            .padding(.bottom, 12)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if me {
                        // Your own microphone: the same settings as Account →
                        // Voice & Video, with its meter moving as you talk.
                        VStack(alignment: .leading, spacing: 10) {
                            MicSettings(offerTest: false)
                            Rectangle().fill(p.border).frame(height: 1)
                            FieldNote("Also in Account → Settings → Voice & Video. Your mute and deafen are along the bottom of the call.")
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(p.bgMid, in: RoundedRectangle(cornerRadius: 12))
                    } else {
                        audioCard
                    }
                    if inVoice, mod.mute || mod.deafen || mod.move {
                        moderationCard(mod)
                    }
                    Button {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { call.profileUser = user }
                    } label: {
                        IconLabel("View profile", icon: "person")
                    }
                    .buttonStyle(.chriscord(.ghost, large: true, fill: true))
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
        }
        .background(p.bgDark)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(p.bgDark)
        .presentationCornerRadius(24)
        .chriscordConfirm(isPresented: $confirmDisconnect, title: "Disconnect \(store.displayName(user))?",
                          message: "They'll be taken out of the call. They can join again unless their roles stop them.",
                          confirm: "Disconnect", destructive: true) {
            call.move(user, to: nil)
            dismiss()
        }
    }

    /// Mute for you, and their volume (0–200%, like the desktop's).
    private var audioCard: some View {
        let call = store.call
        let p = store.palette
        let a = call.audio(user)
        return VStack(alignment: .leading, spacing: 12) {
            ToggleRow(label: "Mute",
                      isOn: Binding(get: { call.audio(user).muted }, set: { _ in call.toggleLocalMute(user) }),
                      detail: "Only for you. Nobody else is affected.")
            Rectangle().fill(p.border).frame(height: 1)
            HStack {
                FieldLabel("User volume")
                Spacer()
                Text("\(Int((a.volume * 100).rounded()))%")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(a.volume == 1 ? p.textMuted : p.textStrong)
            }
            HStack(spacing: 10) {
                Icon("volume_off", size: 18).foregroundStyle(p.textMuted)
                Slider(value: Binding(get: { call.audio(user).volume },
                                      set: { call.setVolume(($0 * 100).rounded() / 100, for: user) }),
                       in: 0...2)
                    .tint(p.accent)
                Icon("volume_up", size: 18).foregroundStyle(p.textMuted)
            }
            .opacity(a.muted ? 0.45 : 1)
            if a.volume != 1 {
                Button("Reset to 100%") { call.setVolume(1, for: user) }
                    .buttonStyle(.chriscord(.link))
            }
        }
        .padding(14)
        .background(p.bgMid, in: RoundedRectangle(cornerRadius: 12))
    }

    private func moderationCard(_ mod: (mute: Bool, deafen: Bool, move: Bool)) -> some View {
        let call = store.call
        let p = store.palette
        let targets = mod.move ? call.moveTargets(for: user) : []
        return VStack(alignment: .leading, spacing: 12) {
            if mod.mute {
                ToggleRow(label: "Server mute",
                          isOn: Binding(get: { call.serverMuted.contains(user) }, set: { call.serverMute(user, $0) }),
                          detail: "Nobody hears them until it's lifted.")
            }
            if mod.deafen {
                ToggleRow(label: "Server deafen",
                          isOn: Binding(get: { call.serverDeafened.contains(user) }, set: { call.serverDeafen(user, $0) }),
                          detail: "They hear nobody until it's lifted.")
            }
            if !targets.isEmpty {
                Rectangle().fill(p.border).frame(height: 1)
                FieldLabel("Move to")
                ForEach(targets) { board in
                    Button {
                        call.move(user, to: board)
                        dismiss()
                    } label: {
                        HStack(spacing: 8) {
                            Icon("volume_up", size: 18).foregroundStyle(p.textMuted)
                            Text(board.name).foregroundStyle(p.text).lineLimit(1)
                            Spacer()
                        }
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(ChromePressStyle())
                }
            }
            if mod.move {
                Button { confirmDisconnect = true } label: {
                    IconLabel("Disconnect", icon: "call_end")
                }
                .buttonStyle(.chriscord(.danger, large: true, fill: true))
            }
        }
        .padding(14)
        .background(p.bgMid, in: RoundedRectangle(cornerRadius: 12))
    }
}
