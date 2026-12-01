import SwiftUI
import UIKit

/// The app once you're signed in, laid out like Discord's: the chat fills
/// the screen, and swiping right (anywhere) slides it aside to show the
/// drawer behind: your servers down the left, and the channels of the one
/// you're in. Tap a channel (or swipe back) to return to the chat.
///
/// On launch it joins the auto-join server if one's set, else the server
/// you were in last time, and opens the channel you were last in there.
struct HomeView: View {
    @Environment(ChatStore.self) private var store
    @State private var open = true          // the drawer
    @State private var drag: CGFloat = 0    // the finger, while swiping
    @State private var adding = false
    @State private var account = false
    @State private var options: SavedServer?

    /// How much of the chat stays showing at the right with the drawer open.
    private let peek: CGFloat = 60

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let openX = max(width - peek, 1)
            let x = min(max((open ? openX : 0) + drag, 0), openX)
            let shown = x / openX // 0 = chat, 1 = drawer
            ZStack(alignment: .leading) {
                drawer
                    .frame(width: openX)
                    .offset(x: (shown - 1) * 36) // drifts in a little behind the chat
                    .allowsHitTesting(shown > 0.98)
                chat
                    .frame(width: width)
                    .overlay {
                        Color.black.opacity(0.3 * shown)
                            .ignoresSafeArea()
                            .allowsHitTesting(false)
                    }
                    .shadow(color: .black.opacity(0.4 * shown), radius: 18)
                    .offset(x: x)
                    // Moved aside, the chat takes no touches: they go to the
                    // drawer. (An offset view can still be hit where it was
                    // laid out, which covered the whole drawer.)
                    .allowsHitTesting(shown < 0.02)
                // With the drawer out, the strip of chat still showing closes
                // it: laid out there for real, not offset.
                if shown > 0.98, store.activeBoard != nil {
                    Color.clear
                        .contentShape(Rectangle())
                        .frame(width: peek)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                        .ignoresSafeArea()
                        .onTapGesture { setOpen(false) }
                        .accessibilityLabel("Back to the chat")
                        .accessibilityAddTraits(.isButton)
                }
            }
            .gesture(DrawerPan(isOpen: open, enabled: store.activeBoard != nil,
                               onBegan: { hideKeyboard() },
                               onChanged: { drag = $0 },
                               onEnded: { moved, speed in
                                   let landing = (open ? openX : 0) + moved + speed * 0.25
                                   setOpen(landing > openX / 2)
                               }))
        }
        .background(store.palette.bgDarkest.ignoresSafeArea())
        .task {
            // Where you were: once per sign-in.
            if store.activeBoard != nil { open = false; return }
            if await store.resumeOnLaunch() {
                withAnimation(.spring(response: 0.4, dampingFraction: 0.88)) { open = false }
            }
        }
        // No channel (left the server, removed from it): back to the drawer.
        .onChange(of: store.activeBoard == nil) { _, none in if none { setOpen(true) } }
        // A search result or message link in another channel.
        .onChange(of: store.navigateRequest) { _, target in
            guard let target else { return }
            store.navigateRequest = nil
            store.select(target)
            setOpen(false)
        }
        .sheet(isPresented: $adding) {
            AddServerSheet { _ in
                if let b = store.lastBoard() { store.select(b) }
            }
        }
        .sheet(isPresented: $account) { AccountSheet() }
        .sheet(item: $options) { ServerSheet(server: $0) }
    }

    // MARK: Layers

    private var drawer: some View {
        HStack(spacing: 0) {
            ServerRail(onAccount: { account = true },
                       onAdd: { adding = true },
                       onPick: pick,
                       onOptions: { options = $0 })
            ChannelPanel(onPick: { board in
                             store.select(board)
                             setOpen(false)
                         },
                         onAdd: { adding = true },
                         onOptions: { options = $0 })
        }
    }

    @ViewBuilder private var chat: some View {
        if let board = store.activeBoard {
            ChatView(board: board, openDrawer: { setOpen(true) })
                .id(board.id)
        } else {
            NoChannelView { setOpen(true) }
        }
    }

    // MARK: Moving

    private func setOpen(_ value: Bool) {
        if value { hideKeyboard() }
        withAnimation(.spring(response: 0.35, dampingFraction: 0.86)) {
            open = value || store.activeBoard == nil
            drag = 0
        }
    }

    private func pick(_ server: SavedServer) {
        if store.connectedDomain?.lowercased() == server.domain.lowercased() { return }
        Task { _ = await store.switchServer(to: server) }
    }

    private func hideKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}

/// Behind the drawer when no channel's open.
private struct NoChannelView: View {
    let openDrawer: () -> Void
    @Environment(ChatStore.self) private var store

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                CircleButton(icon: "menu", label: "Servers and channels", action: openDrawer)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Spacer()
            EmptyState(icon: "forum",
                       title: store.connectedDomain == nil ? "Pick a server" : "Pick a channel",
                       text: "Swipe right to see your servers and channels.")
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ThemeBackground(kind: .chat))
    }
}

/// The drawer's swipe: a UIKit pan, so it only starts on a sideways swipe
/// (right to open, left to close) and leaves scrolling up and down alone.
struct DrawerPan: UIGestureRecognizerRepresentable {
    var isOpen: Bool
    var enabled: Bool
    var onBegan: () -> Void
    var onChanged: (CGFloat) -> Void
    var onEnded: (_ moved: CGFloat, _ speed: CGFloat) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.delegate = context.coordinator
        pan.maximumNumberOfTouches = 1
        return pan
    }

    func updateUIGestureRecognizer(_ pan: UIPanGestureRecognizer, context: Context) {
        context.coordinator.isOpen = isOpen
        context.coordinator.enabled = enabled
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        let moved = pan.translation(in: pan.view).x
        switch pan.state {
        case .began:
            onBegan()
            onChanged(moved)
        case .changed:
            onChanged(moved)
        case .ended, .cancelled, .failed:
            onEnded(moved, pan.velocity(in: pan.view).x)
        default:
            break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var isOpen = true
        var enabled = true

        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            guard enabled, let pan = g as? UIPanGestureRecognizer else { return false }
            let v = pan.velocity(in: pan.view)
            guard abs(v.x) > abs(v.y) * 1.3 else { return false } // up and down is scrolling
            return isOpen ? v.x < 0 : v.x > 0
        }

        func gestureRecognizer(_ g: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}

/// Leave (disconnect from) a server: hold it for two seconds while a red
/// ring fills, since leaving makes you go offline there, like the desktop's ✕.
struct HoldToLeaveButton: View {
    let serverName: String
    let leave: () -> Void
    @Environment(ChatStore.self) private var store
    @State private var progress: CGFloat = 0
    @State private var finished = false
    private let hold = 2.0

    var body: some View {
        let p = store.palette
        let holding = progress > 0
        ZStack {
            Circle().fill(holding ? Color.ccRed.opacity(0.18) : p.bgLight)
            Circle()
                .trim(from: 0, to: progress)
                .stroke(Color.ccRed, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .padding(1.5)
            Icon("logout", size: 20)
                .foregroundStyle(holding ? Color.ccRed : p.text)
                .scaleEffect(holding ? 0.9 : 1)
        }
        .frame(width: 40, height: 40)
        .contentShape(Circle())
        .onLongPressGesture(minimumDuration: hold, maximumDistance: 40) {
            finished = true
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            leave()
        } onPressingChanged: { pressing in
            if pressing {
                finished = false
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                withAnimation(.linear(duration: hold)) { progress = 1 }
            } else {
                withAnimation(.easeOut(duration: 0.2)) { progress = 0 }
                // Let go early: say how it works.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    if !finished { store.notice = "Hold for 2 seconds to leave \(serverName)" }
                }
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Leave \(serverName)")
        .accessibilityHint("Hold for two seconds. You'll go offline on this server.")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { leave() }
    }
}
