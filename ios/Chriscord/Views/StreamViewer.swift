import SwiftUI
import UIKit

/// Watching someone's screen share, full screen: the picture as big as it
/// fits, black around it. Tap to show or hide the controls (they hide by
/// themselves after a few seconds): back to the call (still watching),
/// who's sharing, the quality you want sent, the stream's own volume and
/// mute, your mic and deafen, turning sideways, and stop watching (the red
/// button, where the call has its hang-up). Turn the phone and it follows.
/// Pinch to zoom in, drag to look around, double-tap to zoom back out, and
/// swipe down (zoomed out) to go back to the call. The picture in picture
/// button floats it over other apps.
struct StreamViewer: View {
    @Environment(ChatStore.self) private var store
    @State private var controls = true
    @State private var hideTask: Task<Void, Never>?
    @State private var choosingQuality = false
    @State private var zoom: CGFloat = 1
    @State private var zoomAtStart: CGFloat = 1
    @State private var pan: CGSize = .zero
    @State private var panAtStart: CGSize = .zero
    @State private var pullDown: CGFloat = 0

    var body: some View {
        let call = store.call
        let user = call.watching ?? ""
        GeometryReader { geo in
            let sideways = geo.size.width > geo.size.height
            ZStack {
                Color.black
                StreamVideoView(video: call.streamVideo)
                    .scaleEffect(zoom)
                    .offset(x: pan.width, y: pan.height + pullDown)
                if call.streamSize == nil {
                    VStack(spacing: 12) {
                        Spinner(size: 28, color: .white)
                        Text("Waiting for \(store.displayName(user))'s screen…")
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.7))
                    }
                }
                if controls {
                    controlsLayer(user: user, sideways: sideways)
                        .transition(.opacity)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                    zoom = 1; zoomAtStart = 1; pan = .zero; panAtStart = .zero
                }
            }
            .onTapGesture { toggleControls() }
            .gesture(zoomGesture.simultaneously(with: dragGesture(height: geo.size.height)))
        }
        .ignoresSafeArea()
        .background(Color.black.ignoresSafeArea())
        .statusBarHidden(!controls)
        .persistentSystemOverlays(controls ? .automatic : .hidden)
        .preferredColorScheme(.dark)
        .onAppear {
            OrientationLock.set(.allButUpsideDown)
            scheduleHide()
        }
        .onDisappear {
            hideTask?.cancel()
            OrientationLock.set(.portrait, rotateTo: .portrait)
        }
    }

    // MARK: Controls

    private func controlsLayer(user: String, sideways: Bool) -> some View {
        let call = store.call
        let a = call.streamAudio(user)
        return VStack(spacing: 0) {
            // Top: close, who, quality.
            HStack(spacing: 10) {
                RoundIcon(icon: "expand_more", label: "Back to the call") { call.minimizeStream() }
                AvatarView(username: user, size: 30)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(store.displayName(user)).font(.headline).foregroundStyle(.white).lineLimit(1)
                        LivePill()
                    }
                    if let size = call.streamSize {
                        Text("\(Int(size.width))×\(Int(size.height))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.6))
                    }
                }
                Spacer(minLength: 0)
                if call.pipPossible {
                    // Picture in picture: the stream floats over other apps
                    // (it also goes there by itself when you leave the app).
                    RoundIcon(icon: "picture_in_picture", label: "Picture in picture") {
                        call.startPictureInPicture()
                    }
                }
                qualityChooser
            }
            .padding(.horizontal, 16)
            .padding(.top, sideways ? 16 : 58)
            .padding(.bottom, 24)
            .background(LinearGradient(colors: [.black.opacity(0.75), .clear], startPoint: .top, endPoint: .bottom))

            Spacer()

            // Bottom: the stream's volume, your mic and deafen, turning
            // sideways, and stop watching.
            HStack(spacing: 10) {
                RoundIcon(icon: a.muted ? "volume_off" : "volume_up", label: a.muted ? "Unmute stream" : "Mute stream") {
                    call.toggleStreamMute(user)
                    scheduleHide()
                }
                Slider(value: Binding(get: { call.streamAudio(user).volume },
                                      set: { call.setStreamVolume(($0 * 100).rounded() / 100, for: user); scheduleHide() }),
                       in: 0...2)
                    .tint(store.palette.accent)
                    .frame(minWidth: 70, maxWidth: 220)
                    .opacity(a.muted ? 0.4 : 1)
                if sideways {
                    Text("\(Int((a.volume * 100).rounded()))%")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.8))
                        .frame(width: 42, alignment: .leading)
                }
                Spacer(minLength: 0)
                RoundIcon(icon: call.muted ? "mic_off" : "mic", label: call.muted ? "Unmute" : "Mute",
                          alert: call.muted) {
                    call.toggleMute()
                    scheduleHide()
                }
                RoundIcon(icon: call.deafened ? "headset_off" : "headphones", label: call.deafened ? "Undeafen" : "Deafen",
                          alert: call.deafened) {
                    call.toggleDeafen()
                    scheduleHide()
                }
                if UIDevice.current.userInterfaceIdiom == .phone {
                    RoundIcon(icon: sideways ? "fullscreen_exit" : "fullscreen",
                              label: sideways ? "Turn upright" : "Turn sideways") {
                        OrientationLock.set(.allButUpsideDown, rotateTo: sideways ? .portrait : .landscapeRight)
                        scheduleHide()
                    }
                }
                Button { call.stopWatching() } label: {
                    Icon("stop_screen_share", size: 22)
                        .foregroundStyle(.white)
                        .frame(width: 48, height: 40)
                        .background(Color.ccRed, in: Capsule())
                }
                .buttonStyle(ChromePressStyle())
                .accessibilityLabel("Stop watching the stream")
            }
            .padding(.horizontal, 16)
            .padding(.top, 24)
            .padding(.bottom, sideways ? 16 : 40)
            .background(LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .top, endPoint: .bottom))
        }
    }

    /// Source / 720p / 480p: the most you want sent to this phone. Lower
    /// saves mobile data; the sharer makes a smaller copy for whoever asks.
    private var qualityChooser: some View {
        let call = store.call
        return Button {
            withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) { choosingQuality.toggle() }
            scheduleHide()
        } label: {
            Text(call.streamQuality.label)
                .font(.footnote.weight(.bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(.white.opacity(0.18), in: Capsule())
        }
        .buttonStyle(ChromePressStyle())
        .accessibilityLabel("Quality: \(call.streamQuality.label)")
        .overlay(alignment: .topTrailing) {
            if choosingQuality {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(StreamQuality.allCases) { q in
                        Button {
                            call.setStreamQuality(q)
                            withAnimation(.easeOut(duration: 0.15)) { choosingQuality = false }
                            scheduleHide()
                        } label: {
                            HStack(spacing: 8) {
                                Text(q.label).foregroundStyle(.white)
                                Spacer(minLength: 12)
                                if q == call.streamQuality {
                                    Icon("check", size: 16).foregroundStyle(store.palette.accent)
                                }
                            }
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 12).padding(.vertical, 10)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .frame(width: 140)
                .background(Color(white: 0.12), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.12), lineWidth: 1))
                .offset(y: 42)
                .transition(.scale(scale: 0.9, anchor: .topTrailing).combined(with: .opacity))
            }
        }
    }

    private func toggleControls() {
        withAnimation(.easeOut(duration: 0.2)) {
            controls.toggle()
            if !controls { choosingQuality = false }
        }
        if controls { scheduleHide() }
    }

    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled, store.call.streamSize != nil, !choosingQuality else { return }
            withAnimation(.easeOut(duration: 0.3)) { controls = false }
        }
    }

    // MARK: Gestures

    private var zoomGesture: some Gesture {
        MagnifyGesture()
            .onChanged { v in zoom = min(6, max(1, zoomAtStart * v.magnification)) }
            .onEnded { _ in
                zoomAtStart = zoom
                if zoom <= 1.01 {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { pan = .zero; panAtStart = .zero }
                }
            }
    }

    /// Zoomed in: look around. Zoomed out: pull down to stop watching.
    private func dragGesture(height: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { v in
                if zoom > 1.01 {
                    pan = CGSize(width: panAtStart.width + v.translation.width,
                                 height: panAtStart.height + v.translation.height)
                } else if v.translation.height > 0 {
                    pullDown = v.translation.height
                }
            }
            .onEnded { v in
                if zoom > 1.01 {
                    panAtStart = pan
                } else if pullDown > 120 || v.predictedEndTranslation.height > height * 0.5 {
                    store.call.minimizeStream() // back to the call, still watching
                    pullDown = 0
                } else {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { pullDown = 0 }
                }
            }
    }
}

/// A round control on the dark viewer.
private struct RoundIcon: View {
    let icon: String
    let label: String
    var alert = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Icon(icon, size: 22)
                .foregroundStyle(alert ? Color.ccRed : .white)
                .frame(width: 40, height: 40)
                .background(alert ? Color.ccRed.opacity(0.2) : .white.opacity(0.18), in: Circle())
        }
        .buttonStyle(ChromePressStyle())
        .accessibilityLabel(label)
    }
}
