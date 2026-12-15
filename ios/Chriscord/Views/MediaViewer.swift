import SwiftUI
import UIKit
import AVKit
import MediaPlayer
import Photos
import Combine

/// The full-screen picture/video viewer — the desktop's lightbox, done the
/// iOS way: it zooms out of the thumbnail you tapped (and back into it when
/// closed — swipe down or tap ✕), pinch or double-tap to zoom, swipe
/// sideways through the message's pictures and videos. Videos stream as
/// they decrypt, so they start right away.
struct MediaViewer: View {
    let items: [Attachment]
    let message: Message
    let namespace: Namespace.ID
    @State var index: Int

    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var chrome = true
    @State private var zoomed = false
    @State private var working = false
    @State private var share: ShareItem?

    private var current: Attachment { items[min(index, items.count - 1)] }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            TabView(selection: $index) {
                ForEach(Array(items.enumerated()), id: \.offset) { i, att in
                    Group {
                        if store.isCovered(att) {
                            SpoilerPage(attachment: att) // swiped to one not uncovered yet
                        } else if att.isVideo {
                            VideoPage(attachment: att, isCurrent: i == index)
                        } else {
                            ImagePage(attachment: att, zoomed: $zoomed) { withAnimation(.easeOut(duration: 0.15)) { chrome.toggle() } }
                        }
                    }
                    .tag(i)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea()
            .scrollDisabled(zoomed) // a zoomed picture pans instead of paging

            if chrome { header.transition(.opacity) }
        }
        // "Saved to Photos" and friends, shown here too (the app's own
        // banner is behind this full-screen view).
        .overlay(alignment: .bottom) { NoticeBanner().padding(.bottom, 30) }
        .statusBarHidden(!chrome)
        .interactiveDismissDisabled(zoomed)
        .navigationTransition(.zoom(sourceID: current.id ?? "", in: namespace))
        .sheet(item: $share) { ActivityView(items: [$0.url]) }
        .preferredColorScheme(.dark)
        .onDisappear {
            // Closed: nothing left on the lock screen, and other apps' sound
            // can carry on (not in a call, which keeps its own audio session).
            guard items.contains(where: \.isVideo) else { return }
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            // Off the main thread: deactivating waits for the audio
            // hardware to stop (a video was just playing), which can take a
            // moment — long enough to catch on the close animation.
            if !store.call.inCall {
                DispatchQueue.global(qos: .userInitiated).async {
                    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            AvatarView(username: message.username, size: 34)
            VStack(alignment: .leading, spacing: 1) {
                Text(message.displayName).font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                Text(message.date.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption).foregroundStyle(.white.opacity(0.6))
            }
            .lineLimit(1)
            Spacer(minLength: 8)
            if items.count > 1 {
                Text("\(index + 1) of \(items.count)").font(.caption.monospacedDigit()).foregroundStyle(.white.opacity(0.7))
            }
            HStack(spacing: 2) {
                if working {
                    Spinner(size: 28, color: .white).frame(width: 40, height: 40)
                } else {
                    barButton("download", "Save to Photos") { Task { await save() } }
                    barButton("share", "Share") { Task { await shareCurrent() } }
                }
                barButton("close", "Close") { dismiss() }
            }
            .padding(3)
            .background(Color.black.opacity(0.55), in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.15), lineWidth: 1))
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 24)
        .background(LinearGradient(colors: [.black.opacity(0.75), .clear], startPoint: .top, endPoint: .bottom).ignoresSafeArea())
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func barButton(_ icon: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Icon(icon, size: 22).foregroundStyle(.white).frame(width: 40, height: 40)
        }
        .accessibilityLabel(label)
    }

    private func shareCurrent() async {
        working = true
        defer { working = false }
        do { share = ShareItem(url: try await store.fileURL(for: current)) } catch { store.notice = error.localizedDescription }
    }

    private func save() async {
        working = true
        defer { working = false }
        do {
            let url = try await store.fileURL(for: current)
            try await MediaSaver.saveToPhotos(url, isVideo: current.isVideo)
            store.notice = current.isVideo ? "Video saved to Photos" : "Picture saved to Photos"
        } catch {
            store.notice = "Couldn't save: \(error.localizedDescription)"
        }
    }
}

/// Someone's profile picture full screen — long-press it on their profile
/// card. The message viewer's look and handling: it zooms out of the
/// picture, pinch or double-tap to zoom, tap for the bar, swipe down or ✕ to
/// close, save to Photos or share. The full picture as they set it (the
/// app's list sizes are only for showing small), and a GIF moves.
struct PictureViewer: View {
    let username: String
    let namespace: Namespace.ID

    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    @State private var file: URL?
    @State private var failed = false
    @State private var chrome = true
    @State private var zoomed = false
    @State private var share: ShareItem?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            Group {
                if let image {
                    ZoomableImage(image: image, zoomed: $zoomed) { withAnimation(.easeOut(duration: 0.15)) { chrome.toggle() } }
                } else if failed {
                    IconLabel("Couldn't load this picture", icon: "warning").foregroundStyle(.white.opacity(0.7))
                } else {
                    Spinner(size: 28, color: .white)
                }
            }
            .ignoresSafeArea()

            if chrome { header.transition(.opacity) }
        }
        .overlay(alignment: .bottom) { NoticeBanner().padding(.bottom, 30) }
        .statusBarHidden(!chrome)
        .interactiveDismissDisabled(zoomed)
        .navigationTransition(.zoom(sourceID: "pfp:\(username)", in: namespace))
        .sheet(item: $share) { ActivityView(items: [$0.url]) }
        .preferredColorScheme(.dark)
        .task { await load() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            AvatarView(username: username, size: 34)
            VStack(alignment: .leading, spacing: 1) {
                Text(store.displayName(username)).font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                Text("Profile picture").font(.caption).foregroundStyle(.white.opacity(0.6))
            }
            .lineLimit(1)
            Spacer(minLength: 8)
            HStack(spacing: 2) {
                if file != nil {
                    barButton("download", "Save to Photos") { Task { await save() } }
                    barButton("share", "Share") { if let file { share = ShareItem(url: file) } }
                }
                barButton("close", "Close") { dismiss() }
            }
            .padding(3)
            .background(Color.black.opacity(0.55), in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.15), lineWidth: 1))
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 24)
        .background(LinearGradient(colors: [.black.opacity(0.75), .clear], startPoint: .top, endPoint: .bottom).ignoresSafeArea())
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func barButton(_ icon: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Icon(icon, size: 22).foregroundStyle(.white).frame(width: 40, height: 40)
        }
        .accessibilityLabel(label)
    }

    /// The picture as stored, into a temporary file (named so a save or
    /// share keeps its type), then shown like a message's picture.
    private func load() async {
        let core = store.core
        let user = username
        let own = username == store.username
        let url: URL? = await Task.detached(priority: .userInitiated) { () -> URL? in
            var data = try? core.c.avatar(user)
            if data == nil, own { data = core.c.ownAvatar() }
            guard let data, !data.isEmpty else { return nil }
            let safe = user.filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(safe.isEmpty ? "profile" : safe)-picture.\(Self.fileExtension(data))")
            do { try data.write(to: url, options: .atomic) } catch { return nil }
            return url
        }.value
        guard let url else { failed = true; return }
        file = url
        image = await Task.detached {
            Thumbnailer.animated(url, maxPixel: 1200) ?? Thumbnailer.downsample(url, maxPixel: 3000)
        }.value
        failed = image == nil
    }

    private func save() async {
        guard let file else { return }
        do {
            try await MediaSaver.saveToPhotos(file, isVideo: false)
            store.notice = "Picture saved to Photos"
        } catch {
            store.notice = "Couldn't save: \(error.localizedDescription)"
        }
    }

    /// From the picture's first bytes (pictures can be PNG, JPEG, GIF,
    /// WebP, BMP or AVIF: profile.go's pfpMime).
    nonisolated static func fileExtension(_ d: Data) -> String {
        let b = [UInt8](d.prefix(12))
        func starts(_ p: [UInt8], at i: Int = 0) -> Bool { b.count >= i + p.count && Array(b[i..<i + p.count]) == p }
        if starts([0x89, 0x50, 0x4E, 0x47]) { return "png" }
        if starts([0xFF, 0xD8, 0xFF]) { return "jpg" }
        if starts([0x47, 0x49, 0x46, 0x38]) { return "gif" }
        if starts([0x52, 0x49, 0x46, 0x46]), starts([0x57, 0x45, 0x42, 0x50], at: 8) { return "webp" }
        if starts([0x42, 0x4D]) { return "bmp" }
        if starts([0x66, 0x74, 0x79, 0x70], at: 4) { return "avif" }
        return "img"
    }
}

enum MediaSaver {
    static func saveToPhotos(_ url: URL, isVideo: Bool) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw NSError(domain: "chriscord", code: 1, userInfo: [NSLocalizedDescriptionKey: "Chriscord isn't allowed to add to Photos (Settings → Chriscord → Photos)"])
        }
        try await PHPhotoLibrary.shared().performChanges {
            if isVideo {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            } else {
                PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: url)
            }
        }
    }
}

struct ShareItem: Identifiable {
    let url: URL
    var id: String { url.path }
}

struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

// MARK: - Pages

private struct ImagePage: View {
    let attachment: Attachment
    @Binding var zoomed: Bool
    let onSingleTap: () -> Void
    @Environment(ChatStore.self) private var store
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            if let image {
                ZoomableImage(image: image, zoomed: $zoomed, onSingleTap: onSingleTap)
            } else if failed {
                IconLabel("Couldn't load this picture", icon: "warning").foregroundStyle(.white.opacity(0.7))
            } else {
                Spinner(size: 28, color: .white)
            }
        }
        .task(id: attachment.id) {
            do {
                let url = try await store.fileURL(for: attachment)
                // Big enough to zoom into, without decoding a huge photo at
                // full size. A GIF (or animated PNG / WebP) plays: all its
                // frames, a little smaller, as one moving picture.
                image = await Task.detached {
                    Thumbnailer.animated(url, maxPixel: 1200) ?? Thumbnailer.downsample(url, maxPixel: 3000)
                }.value
                failed = image == nil
            } catch {
                failed = true
            }
        }
    }
}

private struct VideoPage: View {
    let attachment: Attachment
    let isCurrent: Bool
    @Environment(ChatStore.self) private var store
    @State private var player: AVPlayer?
    @State private var error: String?
    /// The video stopped because the network did, and is being picked up again.
    @State private var recovering = false

    var body: some View {
        ZStack {
            if let player {
                InAppVideoPlayer(player: player)
            } else if let error {
                IconLabel(error, icon: "warning").foregroundStyle(.white.opacity(0.7)).padding()
            } else {
                Spinner(size: 28, color: .white)
            }
            if recovering {
                HStack(spacing: 8) {
                    Spinner(size: 14, color: .white)
                    Text(store.network.online ? "Reconnecting…" : "Waiting for the network…")
                        .font(.footnote.weight(.semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.black.opacity(0.6), in: Capsule())
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.2), value: recovering)
        .task(id: attachment.id) { await play() }
        .onChange(of: isCurrent) { _, now in
            if now { player?.play() } else { player?.pause() }
        }
        // Videos only play in the app: leaving it pauses them.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            player?.pause()
        }
        .onDisappear { player?.pause() }
    }

    /// Streams the video, and keeps it going when the network changes under
    /// it. The Go core already retries a broken fetch for a while (nothing
    /// is kept on the phone: videos can be any size); if the player still gives
    /// up (no network for longer than that, or iOS closed the local
    /// server), it's given a fresh item where it was, once there's a
    /// network again — rather than staying a black frame with a greyed-out
    /// play button.
    private func play() async {
        // Sound even with the silent switch on — but not in a call, whose
        // audio session (microphone, echo cancelling) mustn't be changed.
        if !store.call.inCall { try? AVAudioSession.sharedInstance().setCategory(.playback) }
        let p: AVPlayer
        do {
            p = AVPlayer(url: try store.streamURL(for: attachment))
        } catch {
            self.error = error.localizedDescription
            return
        }
        player = p
        if isCurrent { p.play() }
        var everPlayed = false
        var failures = 0
        var resumeAt: CMTime? // where to pick up once a fresh item's ready
        var fresh = true       // the item hasn't been ready yet
        while !Task.isCancelled {
            guard let item = p.currentItem else { return }
            let ready = await Self.outcome(of: item, waitingForReady: fresh)
            if Task.isCancelled { return }
            if ready {
                fresh = false
                everPlayed = true
                failures = 0
                if let at = resumeAt {
                    resumeAt = nil
                    await p.seek(to: at, toleranceBefore: .zero, toleranceAfter: .positiveInfinity)
                    if isCurrent { p.play() }
                }
                recovering = false
                continue // now wait for it to fail
            }
            failures += 1
            print("video: playback stopped (\(item.error?.localizedDescription ?? "?")), attempt \(failures)")
            // Never played at all, with a working network: it's not the
            // network, it's the stream (a format AVPlayer won't stream, say).
            // Download it and play that, as before — only if it's small:
            // a big video isn't written to the phone.
            if !everPlayed, store.network.online, failures >= 2 {
                recovering = false
                guard let size = attachment.size, size <= 200 << 20 else {
                    error = "This video can’t be played here. Save it, or open it on a computer."
                    player = nil
                    return
                }
                do {
                    let local = try await store.fileURL(for: attachment)
                    p.replaceCurrentItem(with: AVPlayerItem(url: local))
                    if isCurrent { p.play() }
                } catch {
                    self.error = error.localizedDescription
                    player = nil
                }
                return
            }
            recovering = true
            let at = resumeAt ?? p.currentTime() // (a fresh item that failed too hasn't moved)
            await store.network.waitUntilOnline()
            try? await Task.sleep(nanoseconds: UInt64(min(failures, 5)) * 700_000_000)
            if Task.isCancelled { return }
            guard let url = try? store.streamURL(for: attachment) else {
                recovering = false
                error = "This video isn’t available any more"
                player = nil
                return
            }
            if at.isValid, at.seconds > 0.5 { resumeAt = at }
            p.replaceCurrentItem(with: AVPlayerItem(url: url))
            fresh = true
            if isCurrent && resumeAt == nil { p.play() }
        }
    }

    /// Waits until the item can't go on — it failed, or gave up partway
    /// through (false) — or, for one that hasn't been ready yet, until it's
    /// ready to play (true).
    private static func outcome(of item: AVPlayerItem, waitingForReady: Bool) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { @MainActor in
                for await status in item.publisher(for: \.status).values {
                    if status == .failed { return false }
                    if status == .readyToPlay, waitingForReady { return true }
                }
                return false
            }
            group.addTask { @MainActor in
                for await _ in NotificationCenter.default.notifications(named: AVPlayerItem.failedToPlayToEndTimeNotification, object: item) {
                    return false
                }
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }
}

/// The system video player, kept to the app: it doesn't put itself on the
/// lock screen and Control Center ("Now Playing"), or float off into
/// picture in picture.
private struct InAppVideoPlayer: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let vc = AVPlayerViewController()
        vc.updatesNowPlayingInfoCenter = false
        vc.allowsPictureInPicturePlayback = false
        vc.canStartPictureInPictureAutomaticallyFromInline = false
        vc.player = player
        return vc
    }

    func updateUIViewController(_ vc: AVPlayerViewController, context: Context) {
        if vc.player !== player { vc.player = player }
    }
}

/// Decodes a picture at the size it's shown rather than full size.
enum Thumbnailer {
    nonisolated static func downsample(_ url: URL, maxPixel: Int) -> UIImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }

    /// A moving picture (GIF, APNG, animated WebP) as one animated UIImage,
    /// which a UIImageView plays by itself; nil if it has only one frame.
    /// Frames are decoded at up to maxPixel, and at most 400 of them (and
    /// about 150 MB of pixels), so a huge GIF can't run the phone out of memory.
    nonisolated static func animated(_ url: URL, maxPixel: Int) -> UIImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let count = CGImageSourceGetCount(src)
        guard count > 1 else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        var frames: [UIImage] = []
        var total = 0.0
        var bytes = 0
        for i in 0..<min(count, 400) {
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, i, opts as CFDictionary) else { continue }
            bytes += cg.bytesPerRow * cg.height
            if bytes > 150 << 20 { break }
            frames.append(UIImage(cgImage: cg))
            total += frameDelay(src, i)
        }
        guard frames.count > 1 else { return frames.first }
        return UIImage.animatedImage(with: frames, duration: max(total, 0.1))
    }

    /// How long one frame shows, as browsers do it (0 or nearly: 100 ms).
    nonisolated private static func frameDelay(_ src: CGImageSource, _ i: Int) -> Double {
        guard let props = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any] else { return 0.1 }
        for key in [kCGImagePropertyGIFDictionary, kCGImagePropertyPNGDictionary, kCGImagePropertyWebPDictionary] {
            if let d = props[key] as? [CFString: Any] {
                let unclamped = (d[kCGImagePropertyGIFUnclampedDelayTime] ?? d[kCGImagePropertyAPNGUnclampedDelayTime]
                                 ?? d[kCGImagePropertyWebPUnclampedDelayTime]) as? Double
                let delay = (d[kCGImagePropertyGIFDelayTime] ?? d[kCGImagePropertyAPNGDelayTime]
                             ?? d[kCGImagePropertyWebPDelayTime]) as? Double
                let v = unclamped ?? delay ?? 0.1
                return v < 0.02 ? 0.1 : v
            }
        }
        return 0.1
    }
}

// MARK: - Pinch / double-tap zoom

/// UIScrollView does pinch-zoom, panning and bouncing best; SwiftUI hosts it.
struct ZoomableImage: UIViewRepresentable {
    let image: UIImage
    @Binding var zoomed: Bool
    let onSingleTap: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> ZoomScrollView {
        let sv = ZoomScrollView()
        let c = context.coordinator
        sv.delegate = c
        sv.minimumZoomScale = 1
        sv.maximumZoomScale = 6
        sv.showsHorizontalScrollIndicator = false
        sv.showsVerticalScrollIndicator = false
        sv.contentInsetAdjustmentBehavior = .never
        sv.decelerationRate = .fast
        sv.backgroundColor = .clear
        let iv = UIImageView(image: image)
        iv.contentMode = .scaleAspectFit
        sv.addSubview(iv)
        c.imageView = iv
        sv.onLayout = { [weak sv, weak c] in if let sv { c?.fit(sv) } }

        let double = UITapGestureRecognizer(target: c, action: #selector(Coordinator.doubleTap(_:)))
        double.numberOfTapsRequired = 2
        sv.addGestureRecognizer(double)
        let single = UITapGestureRecognizer(target: c, action: #selector(Coordinator.singleTap))
        single.require(toFail: double)
        sv.addGestureRecognizer(single)
        return sv
    }

    func updateUIView(_ sv: ZoomScrollView, context: Context) {
        context.coordinator.parent = self
        if context.coordinator.imageView?.image !== image {
            context.coordinator.imageView?.image = image
            sv.zoomScale = 1
            context.coordinator.fit(sv)
        }
    }

    final class ZoomScrollView: UIScrollView {
        var onLayout: (() -> Void)?
        override func layoutSubviews() {
            super.layoutSubviews()
            onLayout?()
        }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        var parent: ZoomableImage
        weak var imageView: UIImageView?
        private var lastBounds = CGSize.zero

        init(_ parent: ZoomableImage) { self.parent = parent }

        /// At 1×, the picture is sized to fit and centred.
        func fit(_ sv: UIScrollView) {
            guard let iv = imageView, let img = iv.image, sv.bounds.width > 0 else { return }
            if sv.zoomScale == 1, sv.bounds.size != lastBounds || iv.frame.width == 0 {
                lastBounds = sv.bounds.size
                let s = min(sv.bounds.width / img.size.width, sv.bounds.height / img.size.height)
                iv.frame = CGRect(x: 0, y: 0, width: img.size.width * s, height: img.size.height * s)
                sv.contentSize = iv.frame.size
            }
            center(sv)
        }

        private func center(_ sv: UIScrollView) {
            let x = max(0, (sv.bounds.width - sv.contentSize.width) / 2)
            let y = max(0, (sv.bounds.height - sv.contentSize.height) / 2)
            sv.contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

        func scrollViewDidZoom(_ sv: UIScrollView) {
            center(sv)
            let z = sv.zoomScale > 1.01
            if z != parent.zoomed { parent.zoomed = z }
        }

        @objc func doubleTap(_ g: UITapGestureRecognizer) {
            guard let sv = g.view as? UIScrollView, let iv = imageView else { return }
            if sv.zoomScale > 1.01 {
                sv.setZoomScale(1, animated: true)
            } else {
                let p = g.location(in: iv), scale: CGFloat = 2.5
                let size = CGSize(width: sv.bounds.width / scale, height: sv.bounds.height / scale)
                sv.zoom(to: CGRect(x: p.x - size.width / 2, y: p.y - size.height / 2, width: size.width, height: size.height), animated: true)
            }
        }

        @objc func singleTap() { parent.onSingleTap() }
    }
}
