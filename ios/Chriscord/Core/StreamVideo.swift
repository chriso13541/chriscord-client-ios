import AVFoundation
import CoreMedia
import UIKit
import SwiftUI

/// Shows a screen share's picture. Frames arrive from Go as H.264 access
/// units in Annex B form (start codes, as the desktop's page gets them);
/// iOS's decoder wants them length-prefixed (AVCC) with the stream's
/// SPS and PPS in a format description. So each frame is rewritten that
/// way and handed to an AVSampleBufferDisplayLayer, which decodes it on the
/// phone's hardware decoder.
///
/// The sound is the clock (as on the desktop): each frame is stamped with
/// when it was captured, and the layer's clock is kept at the capture time
/// of the sound playing right now, so a frame shows the moment its sound
/// plays — an early one waits, a late one shows straight away. With no
/// sound (a share without any), frames show as they arrive.
final class StreamVideo: @unchecked Sendable {
    let layer = AVSampleBufferDisplayLayer()
    /// The picture broke (the decoder failed): ask for a keyframe.
    var onNeedKeyframe: (() -> Void)?
    /// The first picture's shown, and its size (main thread).
    var onFirstFrame: ((CGSize) -> Void)?

    private let queue = DispatchQueue(label: "chriscord.stream.video", qos: .userInteractive)
    private var format: CMVideoFormatDescription?
    private var sps = Data()
    private var pps = Data()
    private var waitKey = true
    private var shown = false
    private var timebase: CMTimebase?
    private var clockMs: Double?      // where the sound is (capture ms), when it was last set
    private var clockAt = 0.0         // when that was (s, this phone)

    init() {
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = UIColor.black.cgColor
        var tb: CMTimebase?
        CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &tb)
        if let tb {
            CMTimebaseSetRate(tb, rate: 1)
            layer.controlTimebase = tb
            timebase = tb
        }
    }

    /// Where the stream's sound is playing (its capture time, ms): the
    /// picture's clock follows it. Called as sound arrives.
    func soundAt(_ capMs: Double) {
        queue.async { [self] in
            clockMs = capMs
            clockAt = CACurrentMediaTime()
            guard let timebase else { return }
            let now = CMTimebaseGetTime(timebase).seconds * 1000
            // Only nudged when it's drifted, so the picture's clock runs
            // smoothly in between.
            if !now.isFinite || abs(now - capMs) > 25 {
                CMTimebaseSetTime(timebase, time: CMTime(seconds: capMs / 1000, preferredTimescale: 90_000))
            }
        }
    }

    /// Starts over (watching someone else, or after the picture broke).
    func reset() {
        queue.async { [self] in
            layer.sampleBufferRenderer.flush(removingDisplayedImage: true) {}
            format = nil
            sps = Data(); pps = Data()
            waitKey = true
            shown = false
            clockMs = nil
        }
    }

    /// One whole frame (Go's goroutine).
    func push(_ au: Data, key: Bool, capMs: Double) {
        queue.async { [self] in decode(au, key: key, capMs: capMs) }
    }

    private func decode(_ au: Data, key: Bool, capMs: Double) {
        // No sound for a second (none at all, or it stopped): the picture
        // keeps its own time, shown as it comes.
        if clockMs == nil || CACurrentMediaTime() - clockAt > 1, let timebase {
            CMTimebaseSetTime(timebase, time: CMTime(seconds: capMs / 1000, preferredTimescale: 90_000))
        }
        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            renderer.flush()
            waitKey = true
            onNeedKeyframe?()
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
        }
        guard let format, !body.isEmpty, let sample = Self.makeSample(body, format: format, capMs: capMs) else { return }
        waitKey = false
        renderer.enqueue(sample)
        if !shown {
            shown = true
            let dims = CMVideoFormatDescriptionGetDimensions(format)
            let size = CGSize(width: Int(dims.width), height: Int(dims.height))
            DispatchQueue.main.async { self.onFirstFrame?(size) }
        }
    }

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

/// The picture, as a SwiftUI view.
struct StreamVideoView: UIViewRepresentable {
    let video: StreamVideo

    func makeUIView(context: Context) -> Host {
        let v = Host()
        v.backgroundColor = .black
        v.layer.addSublayer(video.layer)
        return v
    }

    func updateUIView(_ v: Host, context: Context) {
        if video.layer.superlayer !== v.layer { v.layer.addSublayer(video.layer) }
        v.setNeedsLayout()
    }

    final class Host: UIView {
        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.sublayers?.forEach { $0.frame = bounds }
            CATransaction.commit()
        }
    }
}
