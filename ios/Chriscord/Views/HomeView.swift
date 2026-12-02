import SwiftUI
import UIKit

/// The app once you're signed in, laid out like Discord's: the chat fills
/// the screen, and swiping right (anywhere) slides it all the way off to
/// show the drawer behind, full screen: your servers down the left, and the
/// channels of the one you're in. Tap a channel (or swipe left) to go back
/// to the chat.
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

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let openX = max(width, 1) // the chat goes right off the screen
            let x = min(max((open ? openX : 0) + drag, 0), openX)
            let shown = x / openX // 0 = chat, 1 = drawer
            ZStack(alignment: .leading) {
                // Both layers are only redrawn when what they show changes,
                // not for every frame of a swipe (the finger moving changes
                // `drag`, which redraws this view; the chat with a long
                // history loaded made the swipe stutter).
                Steady(key: [store.activeBoard?.id ?? ""]) { drawer }
                    .equatable()
                    .frame(width: openX)
                    .offset(x: (shown - 1) * 36) // drifts in a little behind the chat
                    .allowsHitTesting(shown > 0.98)
                Steady(key: [store.activeBoard?.id ?? "", shown > 0.01 ? "drawer" : "chat"]) {
                    chat(drawerShowing: shown > 0.01)
                }
                    .equatable()
                    .frame(width: width)
                    .overlay {
                        Color.black.opacity(0.3 * shown)
                            .ignoresSafeArea()
                            .allowsHitTesting(false)
                    }
                    .offset(x: x)
                    // Moved aside, the chat takes no touches: they go to the
                    // drawer. (An offset view can still be hit where it was
                    // laid out, which covered the whole drawer.)
                    .allowsHitTesting(shown < 0.02)
            }
            .onChange(of: shown > 0.01, initial: true) { _, now in
                if store.drawerShowing != now { store.drawerShowing = now }
            }
            .background(DrawerPan(isOpen: open, enabled: swipeable,
                                  avoid: { store.call.inCall && !store.call.presented ? store.call.tileFrame : .null },
                                  onBegan: { store.drawerSwipedAt = Date(); hideKeyboard() },
                                  onChanged: { drag = $0 },
                                  onEnded: { moved, speed in
                                      store.drawerSwipedAt = Date()
                                      let landing = (open ? openX : 0) + moved + speed * 0.25
                                      setOpen(landing > openX / 2)
                                  }))
        }
        .background(store.palette.bgDarkest.ignoresSafeArea())
        // The call screen, or the little tile when it's shrunk (CallViews.swift).
        .overlay { CallOverlay() }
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
                             if store.justSwipedDrawer { return }
                             store.select(board)
                             setOpen(false)
                         },
                         onAdd: { adding = true },
                         onOptions: { options = $0 })
        }
    }

    @ViewBuilder private func chat(drawerShowing: Bool) -> some View {
        if let board = store.activeBoard {
            ChatView(board: board, openDrawer: { setOpen(true) }, drawerShowing: drawerShowing)
                .id(board.id)
        } else {
            NoChannelView { setOpen(true) }
        }
    }

    // MARK: Moving

    /// Not with the call screen, a message's actions or the microphone
    /// question up over everything.
    private var swipeable: Bool {
        let call = store.call
        return store.activeBoard != nil && !call.presented && store.actionTarget == nil
            && !call.micExplain && !call.micDenied
    }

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

    /// Drops the keyboard however it's held: the first responder, and
    /// every window's editing (the composer's a UIKit text view).
    private func hideKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        for scene in UIApplication.shared.connectedScenes {
            (scene as? UIWindowScene)?.windows.forEach { $0.endEditing(true) }
        }
    }
}

/// Shows content, redrawn by its parent only when key changes. What's
/// inside still updates by itself from what it observes (the store);
/// this only stops the parent redrawing it for reasons that don't concern
/// it (a swipe's every frame).
private struct Steady<Content: View>: View, Equatable {
    let key: [String]
    @ViewBuilder let content: () -> Content

    var body: some View { content() }

    static func == (a: Steady, b: Steady) -> Bool { a.key == b.key }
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

/// The drawer's swipe: a UIKit pan on the window itself, so it only starts
/// on a sideways swipe (right to open, left to close) and leaves scrolling
/// up and down alone. On the window rather than handed to SwiftUI as a
/// gesture: there it had to wait its turn behind the buttons and gestures
/// it was swiped across, and once a call had been joined it lost to them
/// altogether, so swiping back to the chat stopped working.
struct DrawerPan: UIViewRepresentable {
    var isOpen: Bool
    var enabled: Bool
    /// Where a swipe can't start (the floating call tile, which drags), in
    /// the window's coordinates.
    var avoid: () -> CGRect
    var onBegan: () -> Void
    var onChanged: (CGFloat) -> Void
    var onEnded: (_ moved: CGFloat, _ speed: CGFloat) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> Anchor {
        let v = Anchor()
        v.isUserInteractionEnabled = false
        v.coordinator = context.coordinator
        context.coordinator.config = self
        return v
    }

    func updateUIView(_ v: Anchor, context: Context) {
        context.coordinator.config = self
        // Turned off mid-swipe (the call screen came up): let go of it, so
        // it ends and the drawer settles, rather than being left half done.
        if !enabled { context.coordinator.cancel() }
    }

    static func dismantleUIView(_ v: Anchor, coordinator: Coordinator) {
        coordinator.attach(to: nil)
    }

    /// Takes no space and no touches: it's only here to find the window.
    final class Anchor: UIView {
        weak var coordinator: Coordinator?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            coordinator?.attach(to: window)
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var config: DrawerPan?
        private let pan = UIPanGestureRecognizer()
        private weak var window: UIWindow?
        /// Where the swipe started (to see what's under it).
        private weak var touched: UIView?

        override init() {
            super.init()
            pan.addTarget(self, action: #selector(moved(_:)))
            pan.delegate = self
            pan.maximumNumberOfTouches = 1
        }

        func cancel() {
            guard pan.state == .began || pan.state == .changed else { return }
            pan.isEnabled = false
            pan.isEnabled = true
        }

        func attach(to w: UIWindow?) {
            guard w !== window else { return }
            window?.removeGestureRecognizer(pan)
            window = w
            w?.addGestureRecognizer(pan)
        }

        @objc private func moved(_ pan: UIPanGestureRecognizer) {
            guard let config else { return }
            let moved = pan.translation(in: window).x
            switch pan.state {
            case .began:
                // The drawer has the swipe: stop the list under the finger
                // scrolling up and down along with it (a slightly diagonal
                // swipe moved both).
                stopScrolling(from: touched)
                config.onBegan()
                config.onChanged(moved)
            case .changed:
                config.onChanged(moved)
            case .ended, .cancelled, .failed:
                config.onEnded(moved, pan.velocity(in: window).x)
            default:
                break
            }
        }

        func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard let config, config.enabled, let window else { return false }
            // A sheet or full-screen page (search, a picture, a stream) is up.
            if window.rootViewController?.presentedViewController != nil { return false }
            // Moving the cursor in the message box.
            if let text = touch.view as? UITextView, text.isFirstResponder { return false }
            let at = touch.location(in: window)
            touched = touch.view
            return !config.avoid().insetBy(dx: -6, dy: -6).contains(at)
        }

        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            guard let config, config.enabled, let pan = g as? UIPanGestureRecognizer else { return false }
            let v = pan.velocity(in: window)
            let t = pan.translation(in: window)
            // Clearly sideways: by speed, and by how far it's gone so far
            // (the speed alone is jumpy at the very start of a touch).
            guard abs(v.x) > abs(v.y) * 1.3, abs(t.x) >= abs(t.y) else { return false } // up and down is scrolling
            guard config.isOpen ? v.x < 0 : v.x > 0 else { return false }
            // Something under the finger that scrolls sideways itself (a
            // code preview, a row of attachments, a row of emoji) gets the
            // swipe while it can still move that way; at its end, the drawer does.
            return !sidewaysScroller(under: touched, movingRight: v.x > 0)
        }

        /// Whether a sideways-scrolling view under the touch can still scroll
        /// the way the finger's going.
        private func sidewaysScroller(under view: UIView?, movingRight: Bool) -> Bool {
            var v = view
            while let current = v, current !== window {
                if let s = current as? UIScrollView, s.isScrollEnabled {
                    let inset = s.adjustedContentInset
                    let minX = -inset.left, maxX = s.contentSize.width - s.bounds.width + inset.right
                    if maxX > minX + 1 {
                        // Finger moving right shows what's to the left.
                        if movingRight ? s.contentOffset.x > minX + 1 : s.contentOffset.x < maxX - 1 { return true }
                    }
                }
                v = current.superview
            }
            return false
        }

        /// Cancels the scrolling of every scroll view under the touch.
        private func stopScrolling(from view: UIView?) {
            var v = view
            while let current = v, current !== window {
                if let s = current as? UIScrollView, s.panGestureRecognizer.isEnabled {
                    s.panGestureRecognizer.isEnabled = false
                    s.panGestureRecognizer.isEnabled = true
                }
                v = current.superview
            }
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
