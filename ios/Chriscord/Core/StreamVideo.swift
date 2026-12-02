import AVFoundation
import AVKit
import CoreMedia
import VideoToolbox
import UIKit
import SwiftUI

/// Shows a screen share's picture. Frames arrive from Go as H.264 access
/// units in Annex B form (start codes, as the desktop's page gets them);
/// iOS's decoder wants them length-prefixed (AVCC) with the stream's
/// SPS and PPS in a format description. So each frame is rewritten that
/// way and decoded once, on the phone's hardware decoder (VideoToolbox).
///
/// The decoded picture then goes to every place that's showing it right
/// now (a surface each): the full screen, the stream's tile in the call,
/// the little floating player, and picture in picture. Each has its own
/// display layer, so they can come and go without taking the picture from
/// one another; a new one shows the latest frame straight away.
///
/// The sound is the clock (as on the desktop): each frame is stamped with
/// when it was captured, and every layer's clock is kept at the capture
/// time of the sound playing right now, so a frame shows the moment its
/// sound plays — an early one waits, a late one shows straight away. With
/// no sound (a share without any), frames show as they arrive.
final class StreamVideo: @unchecked Sendable {
    /// The picture broke (the decoder failed): ask for a keyframe.
    var onNeedKeyframe: (() -> Void)?
    /// The picture's size, when it first shows and when it changes (main
    /// thread).
    var onSize: ((CGSize) -> Void)?

    private let queue = DispatchQueue(label: "chriscord.stream.video", qos: .userInteractive)
    // Everything below is only touched on `queue`.
    private var format: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var sps = Data()
    private var pps = Data()
    private var waitKey = true
    private var size: CGSize?
    /// The clock the surfaces' clocks are kept at (it's on no layer itself).
    private let clock: CMTimebase
    private var clockMs: Double?      // where the sound is (capture ms), when it was last set
    private var clockAt = 0.0         // when that was (s, this phone)
    private var surfaces: [WeakSurface] = []
    private var latest: (image: CVImageBuffer, pts: CMTime)?
    private var askedForKey = 0.0

    private struct WeakSurface { weak var surface: StreamSurface? }

    init() {
        var tb: CMTimebase?
        CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &tb)
        clock = tb!
        CMTimebaseSetRate(clock, rate: 1)
    }

    // MARK: Surfaces

    /// A new place to show the picture. It shows the latest frame at once.
    func makeSurface() -> StreamSurface {
        let surface = StreamSurface()
        queue.async { [self] in
            surfaces.removeAll { $0.surface == nil }
            surfaces.append(WeakSurface(surface: surface))
            CMTimebaseSetTime(surface.timebase, time: CMTimebaseGetTime(clock))
            if let latest { surface.show(latest.image, at: latest.pts) }
        }
        return surface
    }

    /// Done with a surface (its view went away).
    func remove(_ surface: StreamSurface) {
        queue.async { [self] in
            surfaces.removeAll { $0.surface == nil || $0.surface === surface }
        }
    }

    private var live: [StreamSurface] { surfaces.compactMap(\.surface) }

    private func setClock(_ time: CMTime) {
        CMTimebaseSetTime(clock, time: time)
        for s in live { CMTimebaseSetTime(s.timebase, time: time) }
    }

    // MARK: Feeding

    /// Where the stream's sound is playing (its capture time, ms): the
    /// picture's clock follows it. Called as sound arrives.
    func soundAt(_ capMs: Double) {
        queue.async { [self] in
            clockMs = capMs
            clockAt = CACurrentMediaTime()
            let now = CMTimebaseGetTime(clock).seconds * 1000
            // Only nudged when it's drifted, so the picture's clock runs
            // smoothly in between.
            if !now.isFinite || abs(now - capMs) > 25 {
                setClock(CMTime(seconds: capMs / 1000, preferredTimescale: 90_000))
            }
        }
    }

    /// Starts over (watching someone else, or after the picture broke).
    func reset() {
        queue.async { [self] in
            for s in live { s.clear() }
            dropSession()
            format = nil
            sps = Data(); pps = Data()
            waitKey = true
            size = nil
            latest = nil
            clockMs = nil
        }
    }

    /// One whole frame (Go's goroutine).
    func push(_ au: Data, key: Bool, capMs: Double) {
        queue.async { [self] in decode(au, key: key, capMs: capMs) }
    }

    private func dropSession() {
        if let session {
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
    }

    /// The picture's broken: wait for a keyframe, and ask for one (not more
    /// than once a second — in the background, without picture in picture,
    /// every frame fails).
    private func needKey() {
        waitKey = true
        let now = CACurrentMediaTime()
        if now - askedForKey > 1 {
            askedForKey = now
            onNeedKeyframe?()
        }
    }

    private func decode(_ au: Data, key: Bool, capMs: Double) {
        // No sound for a second (none at all, or it stopped): the picture
        // keeps its own time, shown as it comes.
        if clockMs == nil || CACurrentMediaTime() - clockAt > 1 {
            setClock(CMTime(seconds: capMs / 1000, preferredTimescale: 90_000))
        }
        if waitKey && !key { return }

        // Split into NAL units; keep the parameter sets, length-prefix the rest.
        var body = Data()
        var newSPS: Data?, newPPS: Data?
        for nal in Self.nalUnits(au) {
            guard let first = nal.first else { continue }
            switch first & 0x1f {
            case 7: newSPS = nal
            case 8: newPPS = nal
            case 9: continue // access unit delimiter: not needed
            default:
                var len = UInt32(nal.count).bigEndian
                body.append(Data(bytes: &len, count: 4))
                body.append(nal)
            }
        }
        if let s = newSPS, let p = newPPS, s != sps || p != pps || format == nil {
            sps = s; pps = p
            format = Self.makeFormat(sps: s, pps: p)
            dropSession() // a new size or profile: a decoder made for it
        }
        guard let format, !body.isEmpty, let sample = Self.makeSample(body, format: format, capMs: capMs) else { return }
        if session == nil {
            session = Self.makeSession(format)
            if session == nil { needKey(); return }
        }
        guard let session else { return }
        var failed = false
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [],
                                                       infoFlagsOut: nil) { [self] status, _, image, pts, _ in
            // Decoding without the asynchronous flag: this runs before
            // DecodeFrame returns, on this queue.
            guard status == noErr, let image else { failed = true; return }
            frameOut(image, pts: pts)
        }
        if status != noErr || failed {
            // Coming back from the background (say): a fresh decoder, from
            // the next keyframe.
            dropSession()
            needKey()
            return
        }
        waitKey = false
    }

    private func frameOut(_ image: CVImageBuffer, pts: CMTime) {
        latest = (image, pts)
        for s in live { s.show(image, at: pts) }
        let now = CGSize(width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image))
        if now != size {
            size = now
            DispatchQueue.main.async { self.onSize?(now) }
        }
    }

    private static func makeSession(_ format: CMVideoFormatDescription) -> VTDecompressionSession? {
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [String: Any](),
        ]
        var s: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: format,
                                                  decoderSpecification: nil,
                                                  imageBufferAttributes: attrs as CFDictionary,
                                                  outputCallback: nil, decompressionSessionOut: &s)
        guard status == noErr, let s else { return nil }
        VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        return s
    }

    // MARK: H.264

    /// The NAL units in an Annex B access unit (without their start codes).
    static func nalUnits(_ au: Data) -> [Data] {
        let b = [UInt8](au)
        var out: [Data] = []
        var start = -1
        var i = 0
        while i + 2 < b.count {
            if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
                if start >= 0 {
                    var end = i
                    while end > start, b[end - 1] == 0 { end -= 1 } // a 4-byte start code's extra 00
                    if end > start { out.append(Data(b[start..<end])) }
                }
                i += 3
                start = i
            } else {
                i += 1
            }
        }
        if start >= 0, start < b.count { out.append(Data(b[start...])) }
        return out
    }

    static func makeFormat(sps: Data, pps: Data) -> CMVideoFormatDescription? {
        var fmt: CMVideoFormatDescription?
        let status = sps.withUnsafeBytes { s in
            pps.withUnsafeBytes { p in
                let ptrs: [UnsafePointer<UInt8>] = [
                    s.bindMemory(to: UInt8.self).baseAddress!,
                    p.bindMemory(to: UInt8.self).baseAddress!,
                ]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: 2,
                    parameterSetPointers: ptrs, parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4, formatDescriptionOut: &fmt)
            }
        }
        return status == noErr ? fmt : nil
    }

    static func makeSample(_ body: Data, format: CMVideoFormatDescription, capMs: Double) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: body.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: body.count, flags: 0, blockBufferOut: &block) == noErr, let block else { return nil }
        let copied = body.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: body.count)
        }
        guard copied == noErr else { return nil }
        var sample: CMSampleBuffer?
        var size = body.count
        // Shown when the layer's clock (the sound) reaches its capture time.
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMTime(seconds: capMs / 1000, preferredTimescale: 90_000),
                                        decodeTimeStamp: .invalid)
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
              let sample else { return nil }
        return sample
    }
}

/// One place the picture's shown: a display layer with its own clock (kept
/// with the stream's). Made by StreamVideo.makeSurface.
final class StreamSurface: @unchecked Sendable {
    let layer = AVSampleBufferDisplayLayer()
    let timebase: CMTimebase

    fileprivate init() {
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = UIColor.black.cgColor
        var tb: CMTimebase?
        CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &tb)
        timebase = tb!
        CMTimebaseSetRate(timebase, rate: 1)
        layer.controlTimebase = timebase
    }

    /// A decoded frame, shown when the clock reaches `pts`.
    fileprivate func show(_ image: CVImageBuffer, at pts: CMTime) {
        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding { renderer.flush() }
        var fmt: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image,
                                                           formatDescriptionOut: &fmt) == noErr, let fmt else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image,
                                                       formatDescription: fmt, sampleTiming: &timing,
                                                       sampleBufferOut: &sample) == noErr, let sample else { return }
        renderer.enqueue(sample)
    }

    fileprivate func clear() {
        layer.sampleBufferRenderer.flush(removingDisplayedImage: true) {}
    }
}

/// The picture, as a SwiftUI view: a surface of its own while it's on the
/// screen.
struct StreamVideoView: UIViewRepresentable {
    let video: StreamVideo

    func makeUIView(context: Context) -> Host {
        let v = Host()
        v.backgroundColor = .black
        v.isUserInteractionEnabled = false
        let surface = video.makeSurface()
        v.surface = surface
        v.video = video
        v.layer.addSublayer(surface.layer)
        return v
    }

    func updateUIView(_ v: Host, context: Context) {
        v.setNeedsLayout()
    }

    static func dismantleUIView(_ v: Host, coordinator: ()) {
        if let s = v.surface { v.video?.remove(s) }
    }

    final class Host: UIView {
        var surface: StreamSurface?
        weak var video: StreamVideo?
        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            surface?.layer.frame = bounds
            CATransaction.commit()
        }
    }
}

/// Picture in picture for the stream you're watching: it carries on over
/// the home screen and other apps when you leave Chriscord, and from the
/// full screen's button. Its picture is a surface of its own, on a tiny
/// view tucked behind the app (iOS wants the layer on the screen
/// somewhere; it isn't seen there).
@MainActor
final class StreamPiP: NSObject, AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {
    private let video: StreamVideo
    private var surface: StreamSurface?
    private var host: UIView?
    private var controller: AVPictureInPictureController?
    private var possible: NSKeyValueObservation?
    /// Picture in picture can start now (a frame's been shown, the app's
    /// in front): the full screen's button shows.
    private(set) var isPossible = false
    var isActive: Bool { controller?.isPictureInPictureActive ?? false }
    var onChange: (() -> Void)?

    init(video: StreamVideo) {
        self.video = video
        super.init()
    }

    /// Watching started: ready for picture in picture.
    func prepare() {
        guard controller == nil, AVPictureInPictureController.isPictureInPictureSupported(),
              let window = Self.window else { return }
        let surface = video.makeSurface()
        let host = UIView(frame: CGRect(x: 0, y: 0, width: 16, height: 9))
        host.isUserInteractionEnabled = false
        surface.layer.frame = host.bounds
        host.layer.addSublayer(surface.layer)
        window.insertSubview(host, at: 0) // behind everything
        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: surface.layer,
                                                                 playbackDelegate: self)
        let c = AVPictureInPictureController(contentSource: source)
        c.delegate = self
        c.canStartPictureInPictureAutomaticallyFromInline = true
        c.requiresLinearPlayback = true // live: no skipping
        possible = c.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] c, _ in
            let now = c.isPictureInPicturePossible
            Task { @MainActor in
                guard let self, self.isPossible != now else { return }
                self.isPossible = now
                self.onChange?()
            }
        }
        self.surface = surface
        self.host = host
        self.controller = c
    }

    /// Stopped watching: picture in picture goes too.
    func tearDown() {
        controller?.stopPictureInPicture()
        possible = nil
        controller = nil
        if let surface { video.remove(surface) }
        surface = nil
        host?.removeFromSuperview()
        host = nil
        if isPossible { isPossible = false; onChange?() }
    }

    func start() {
        guard let controller, controller.isPictureInPicturePossible else { return }
        controller.startPictureInPicture()
    }

    /// Back in the app: the picture's in the app again.
    func stop() {
        controller?.stopPictureInPicture()
    }

    private static var window: UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap(\.windows)
        return windows.first { $0.isKeyWindow } ?? windows.first
    }

    // MARK: AVPictureInPictureControllerDelegate

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ c: AVPictureInPictureController) {
        Task { @MainActor in self.onChange?() }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ c: AVPictureInPictureController) {
        Task { @MainActor in self.onChange?() }
    }

    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController,
                                                restoreUserInterfaceForPictureInPictureStopWithCompletionHandler done: @escaping (Bool) -> Void) {
        // The app's own little player is already there to go back to.
        done(true)
    }

    // MARK: AVPictureInPictureSampleBufferPlaybackDelegate (it's live)

    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController, setPlaying playing: Bool) {}

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ c: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ c: AVPictureInPictureController) -> Bool { false }

    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController,
                                                didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController, skipByInterval skipInterval: CMTime,
                                                completion done: @escaping () -> Void) {
        done()
    }
}
