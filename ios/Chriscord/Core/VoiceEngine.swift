import AVFoundation
import QuartzCore
import Copus   // libopus, from the swift-opus package (project.yml)
import RNNoise // noise suppression, Packages/RNNoise (the desktop's)
import OpusTuning // Opus settings Swift can't reach itself, Packages/OpusTuning
import os

/// The sound side of a call: the microphone in, everyone else out. The Go
/// core (core/voice.go) does the connection and the encryption; this does
/// what the desktop does with PortAudio and libopus.
///
/// - Microphone: AVAudioEngine with iOS's voice processing on (echo
///   cancelling, noise suppression and level, the same processing FaceTime
///   uses), turned into 48 kHz mono, cut into 20 ms frames, gated by the
///   cleaned by RNNoise when noise suppression is on (as the desktop,
///   before anything else looks at it), gated by the
///   speaking detector (the desktop's automatic input sensitivity) and
///   encoded as Opus. Each packet goes to `onFrame` (→ Go → the call).
/// - Speaker: each person's Opus packets arrive through `receive` and are
///   decoded into their own little queue; one source node mixes them all.
///   A queue waits until it holds 60 ms before it plays (so a late packet
///   doesn't click), and a backlog after a network stall is skipped rather
///   than kept as delay (the desktop's trimVoiceQueue).
///
/// Thread-safe: `receive` runs on Go's goroutines, the mixer on the audio
/// thread, the microphone on the engine's tap thread. Starting, stopping
/// and rebuilding run on `queue`, never the main thread: activating the
/// audio session can take a moment (iOS warns it can freeze the UI there).
final class VoiceEngine: @unchecked Sendable {
    static let sampleRate = 48_000.0
    static let frame = 960 // 20 ms

    /// One encoded 20 ms frame from the microphone (tap thread). Not called
    /// while muted.
    var onFrame: ((Data) -> Void)?
    /// Your speaking ring turned on or off (tap thread).
    var onSpeaking: ((Bool) -> Void)?
    /// Your microphone's level (dBFS, after your input volume), the
    /// sensitivity threshold it's measured against, and whether it's open —
    /// a few times a second, for the settings' meter (tap thread).
    var onLevel: ((Float, Float, Bool) -> Void)?
    /// The engine stopped and couldn't restart by itself (main thread).
    var onFailure: ((String) -> Void)?

    /// Where the engine and the audio session are started, stopped and
    /// rebuilt, one thing at a time. Everything from `engine` to
    /// `observers` below is only touched on it.
    private let queue = DispatchQueue(label: "chriscord.voice.engine", qos: .userInitiated)

    private let engine = AVAudioEngine()
    private var source: AVAudioSourceNode?
    /// The sound pack, already at 48 kHz mono: mixed in with the voices
    /// (see mix) rather than through a player node of their own, which
    /// resampled them on the fly and lost or stuttered the first one.
    private var sfx: [String: [Float]] = [:]
    private var running = false
    private var built = false
    /// Bumped by start and stop: a delayed stop that's been overtaken
    /// (leaving one call for another) does nothing.
    private var stopToken = 0
    private var observers: [NSObjectProtocol] = []

    // Shared with the audio thread: everything below `lock`.
    private let lock = UnfairLock()
    private var remotes: [String: RemoteVoice] = [:]
    private var _muted = false
    private var _deafened = false
    private var _noiseSuppression = true
    private var volumes: [String: Float] = [:]
    // Voice settings (the desktop's Voice & Video page).
    private var _inputGain: Float = 1
    private var _outputVolume: Float = 1
    private var _autoSensitivity = true
    private var _thresholdDB: Float = -50
    /// Testing your microphone: what would be sent plays back to you
    /// instead, and nothing goes anywhere.
    private var _testing = false
    private var loop = [Float](repeating: 0, count: 48_000)
    private var loopHead = 0
    private var loopCount = 0
    private var levelTick = 0
    /// Sounds playing, and how far into each.
    private var playing: [(samples: [Float], at: Int)] = []
    /// Output since the engine (re)started. Sounds wait for the first
    /// moments to pass: the phone's voice processing is still settling
    /// then, and a sound started in it came out broken up and late (the
    /// first join of a launch, mostly).
    private var rendered = 0
    private static let warmUp = Int(sampleRate * 0.25)

    // Microphone state, only touched on the tap thread.
    private var converter: AVAudioConverter?
    private var encoder: OpaquePointer?
    private var pending: [Float] = []
    private let gate = SpeakingGate()
    private var pcm = [Int16](repeating: 0, count: VoiceEngine.frame)
    /// The frame before this one, sent a frame late: when you start talking
    /// the frame just before goes too, so the start of a word isn't cut off.
    private var held = [Float](repeating: 0, count: VoiceEngine.frame)
    private var heldOpen = false
    /// The volume being sent (0 closed, 1 open), eased across each frame so
    /// the mic opening and closing doesn't click.
    private var sendGain: Float = 0
    private var packet = [UInt8](repeating: 0, count: 1500)
    private var denoiser: OpaquePointer?   // RNNoise's state, made on first use
    private var nsIn = [Float](repeating: 0, count: 480)
    private var nsOut = [Float](repeating: 0, count: 480)

    /// What's played: stereo, so a screen share's sound keeps its sides
    /// (voices go to both).
    private static let stereo48k = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                                 channels: 2, interleaved: false)!
    private static let mono48k = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                               channels: 1, interleaved: false)!

    init() {
        var err: Int32 = 0
        encoder = opus_encoder_create(Int32(Self.sampleRate), 1, OPUS_APPLICATION_VOIP, &err)
        if err != OPUS_OK { encoder = nil }
        // Forward error correction: each packet also carries a rough copy of
        // the one before it, so when mobile data drops a packet the other
        // end rebuilds it instead of guessing (see decode). Tuned for ~10%
        // loss — a weak signal's, not Wi-Fi's — which costs a few kbit/s.
        if let encoder { _ = chriscord_opus_tune(encoder, 1, 10) }
        for name in ["join", "leave", "mute", "unmute", "deafen", "undeafen", "webcam_start", "webcam_stop", "mention"] {
            if let url = Bundle.main.url(forResource: name, withExtension: "wav"),
               let samples = Self.load(url) {
                sfx[name] = samples
            }
        }
        playing.reserveCapacity(8)
    }

    /// A sound file as 48 kHz mono samples.
    private static func load(_ url: URL) -> [Float]? {
        guard let file = try? AVAudioFile(forReading: url),
              let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: buf)) != nil,
              let converter = AVAudioConverter(from: buf.format, to: mono48k) else { return nil }
        converter.downmix = true
        let cap = AVAudioFrameCount(Double(buf.frameLength) * sampleRate / buf.format.sampleRate + 64)
        guard let out = AVAudioPCMBuffer(pcmFormat: mono48k, frameCapacity: cap) else { return nil }
        var fed = false
        var err: NSError?
        _ = converter.convert(to: out, error: &err) { _, status in
            if fed { status.pointee = .endOfStream; return nil }
            fed = true
            status.pointee = .haveData
            return buf
        }
        guard err == nil, let ch = out.floatChannelData?[0], out.frameLength > 0 else { return nil }
        return Array(UnsafeBufferPointer(start: ch, count: Int(out.frameLength)))
    }

    deinit {
        if let encoder { opus_encoder_destroy(encoder) }
        if let denoiser { rnnoise_destroy(denoiser) }
    }

    var muted: Bool {
        get { lock.locked { _muted } }
        set { lock.locked { _muted = newValue } }
    }

    var deafened: Bool {
        get { lock.locked { _deafened } }
        set { lock.locked { _deafened = newValue } }
    }

    /// RNNoise on your microphone (the desktop's noise suppression). Takes
    /// effect from the next 20 ms frame.
    var noiseSuppression: Bool {
        get { lock.locked { _noiseSuppression } }
        set { lock.locked { _noiseSuppression = newValue } }
    }

    /// Your microphone's volume before anything else (1 = 100%, up to 2).
    var inputGain: Float {
        get { lock.locked { _inputGain } }
        set { lock.locked { _inputGain = max(0, min(2, newValue)) } }
    }

    /// Everything you hear (1 = 100%, up to 2).
    var outputVolume: Float {
        get { lock.locked { _outputVolume } }
        set { lock.locked { _outputVolume = max(0, min(2, newValue)) } }
    }

    /// Sensitivity: worked out from your background noise, or this level
    /// (dBFS, −100 to 0) you have to be louder than.
    func setSensitivity(auto: Bool, thresholdDB: Float) {
        lock.locked {
            _autoSensitivity = auto
            _thresholdDB = max(-100, min(0, thresholdDB))
        }
    }

    var testing: Bool {
        get { lock.locked { _testing } }
        set { lock.locked { _testing = newValue; loopCount = 0 } }
    }

    /// How loud someone plays for you (1 = 100%, 0 = muted for you).
    func setVolume(_ v: Float, for user: String) {
        lock.locked { volumes[user] = v == 1 ? nil : v }
    }

    // MARK: - Starting and stopping

    /// Starts the call's sound (off the main thread).
    func start() async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    try self.startOnQueue()
                    done.resume()
                } catch {
                    done.resume(throwing: error)
                }
            }
        }
    }

    private func startOnQueue() throws {
        guard !running else { return }
        stopToken += 1
        let session = AVAudioSession.sharedInstance()
        // .voiceChat is what turns on the phone's call processing; speaker
        // by default (like Discord), Bluetooth headsets allowed.
        //
        // Mixed with other apps, and turning them down (like Discord): music
        // or a video in another app plays quietly under the call instead of
        // taking the audio from it. Without .mixWithOthers, another app
        // starting its sound interrupted the call's — the engine stopped,
        // nothing was playing any more, so iOS suspended Chriscord in the
        // background and the call dropped.
        try session.setCategory(.playAndRecord, mode: .voiceChat,
                                options: [.allowBluetoothHFP, .defaultToSpeaker, .mixWithOthers, .duckOthers])
        try? session.setPreferredSampleRate(Self.sampleRate)
        try? session.setPreferredIOBufferDuration(0.01)
        try session.setActive(true)
        if built { teardown() } // the last call's, still winding down
        try build()
        built = true
        running = true
        watch()
    }

    /// Stops after `after` seconds (time for the leave sound to play).
    func stop(after: TimeInterval = 0) {
        queue.async { self.stopOnQueue(after: after) }
    }

    private func stopOnQueue(after: TimeInterval) {
        guard running else { return }
        running = false
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers = []
        stopToken += 1
        let token = stopToken
        let finish = { [self] in
            guard token == stopToken else { return } // started again meanwhile
            teardown()
            built = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            lock.locked { remotes = [:]; playing.removeAll(keepingCapacity: true) }
        }
        if after > 0 {
            queue.asyncAfter(deadline: .now() + after, execute: finish)
        } else {
            finish()
        }
    }

    private func build() throws {
        let input = engine.inputNode
        // Echo cancelling: without it the phone's speaker comes straight
        // back into its microphone.
        try input.setVoiceProcessingEnabled(true)

        let src = AVAudioSourceNode(format: Self.stereo48k) { [unowned self] silence, _, frames, abl in
            let out = UnsafeMutableAudioBufferListPointer(abl)
            guard out.count >= 2,
                  let left = out[0].mData?.assumingMemoryBound(to: Float.self),
                  let right = out[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            let n = Int(frames)
            left.update(repeating: 0, count: n)
            right.update(repeating: 0, count: n)
            if !self.mix(left: left, right: right, count: n) { silence.pointee = true }
            return noErr
        }
        source = src
        engine.attach(src)
        engine.connect(src, to: engine.mainMixerNode, format: Self.stereo48k)
        lock.locked { rendered = 0 }

        let inFormat = input.outputFormat(forBus: 0)
        guard inFormat.sampleRate > 0, inFormat.channelCount > 0 else {
            throw NSError(domain: "chriscord.voice", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "No microphone is available"])
        }
        converter = AVAudioConverter(from: inFormat, to: Self.mono48k)
        converter?.downmix = true
        pending.removeAll(keepingCapacity: true)
        gate.reset()
        clearHeld()
        input.installTap(onBus: 0, bufferSize: 1024, format: inFormat) { [unowned self] buf, _ in
            self.captured(buf)
        }
        engine.prepare()
        try engine.start()
    }

    private func teardown() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        if let source { engine.detach(source) }
        source = nil
        converter = nil
        // A fresh one next call: RNNoise learns the room's noise as it
        // listens, and the next call may be somewhere else.
        if let denoiser { rnnoise_destroy(denoiser) }
        denoiser = nil
        if gate.reset() { onSpeaking?(false) }
    }

    /// Rebuilds the graph after iOS changed it under us (a headset
    /// plugged in, a phone call ended, the media server restarting).
    private func rebuild() {
        guard running else { return }
        teardown()
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            try build()
        } catch {
            built = false
            let text = "The call's sound stopped: \(error.localizedDescription)"
            DispatchQueue.main.async { self.onFailure?(text) }
        }
    }

    private func watch() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.queue.async {
                // iOS stops the engine when the hardware changes under it; a
                // change it carried on through needs nothing.
                if !self.engine.isRunning { self.rebuild() }
            }
        })
        observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
            self?.queue.async { self?.rebuild() } // a phone call (say) took the microphone; it's back
        })
        observers.append(nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil) { [weak self] _ in
            self?.queue.async { self?.rebuild() }
        })
    }

    // MARK: - Sounds

    /// One of the desktop's sound pack (join, leave, mute, unmute, deafen,
    /// undeafen, webcam_start, webcam_stop, mention), mixed into the call.
    func play(_ name: String) {
        queue.async { [self] in
            guard running, let samples = sfx[name] else { return }
            lock.locked { playing.append((samples: samples, at: 0)) }
        }
    }

    // MARK: - Everyone else

    /// One Opus packet from `user` (from Go, on its goroutine). `lost`
    /// packets just before it went missing: they're filled in with Opus'
    /// loss concealment, so a gap sounds like a smear rather than a click.
    func receive(user: String, opus: Data, lost: Int) {
        decode(key: user, channels: 1, opus: opus, lost: lost)
    }

    /// One packet of the sound of a screen share you're watching (stereo).
    /// Kept apart from their voice as "screen:<user>": its own volume, and
    /// deafening doesn't silence it (as on the desktop).
    func receiveStream(user: String, opus: Data, lost: Int) {
        decode(key: "screen:" + user, channels: 2, opus: opus, lost: lost)
    }

    /// How much longer than usual a screen share's sound waits before it
    /// plays, to line it up with its picture (ms; 0 to 400).
    func setStreamDelay(_ ms: Double, for user: String) {
        let extra = Int(max(0, min(400, ms)) * 48)
        lock.locked { remotes["screen:" + user]?.extra = extra }
    }

    /// For the log: each voice's (and stream's) times it ran dry since last
    /// asked, its cushion and what's queued.
    func playbackStats() -> [(key: String, dry: Int, cushionMs: Int, queuedMs: Int)] {
        lock.locked {
            remotes.map { key, r in
                defer { r.dry = 0 }
                return (key, r.dry, r.marginMs + 40 + r.extra / 48, Int(r.queuedMs))
            }.sorted { $0.key < $1.key }
        }
    }

    /// How much of a screen share's sound is waiting to play (ms): with the
    /// capture time of the newest packet, where its sound is playing now —
    /// the clock its picture follows.
    func streamQueuedMs(_ user: String) -> Double? {
        lock.locked { remotes["screen:" + user].map { $0.queuedMs } }
    }

    private func decode(key: String, channels: Int, opus: Data, lost: Int) {
        let r: RemoteVoice? = lock.locked {
            if let r = remotes[key] { return r }
            guard let r = RemoteVoice(channels: channels) else { return nil }
            remotes[key] = r
            return r
        }
        guard let r else { return }
        r.decodeLock.lock()
        defer { r.decodeLock.unlock() }
        if lost > 0, lost <= 5 {
            // All but the last missing packet: Opus' concealment (a smear
            // rather than a click). The last one is rebuilt from the copy
            // of it inside this packet (Opus' in-band FEC, which the phone
            // now sends), which sounds far closer to what was said. From a
            // sender that doesn't include the copy, it's concealed instead.
            for _ in 0..<(lost - 1) {
                let n = r.scratch.withUnsafeMutableBufferPointer {
                    opus_decode_float(r.decoder, nil, 0, $0.baseAddress!, Int32(Self.frame), 0)
                }
                if n > 0 { push(r, frames: Int(n)) }
            }
            var n = opus.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Int32 in
                guard let p = raw.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                return r.scratch.withUnsafeMutableBufferPointer {
                    opus_decode_float(r.decoder, p, Int32(raw.count), $0.baseAddress!, Int32(Self.frame), 1)
                }
            }
            if n <= 0 {
                n = r.scratch.withUnsafeMutableBufferPointer {
                    opus_decode_float(r.decoder, nil, 0, $0.baseAddress!, Int32(Self.frame), 0)
                }
            }
            if n > 0 { push(r, frames: Int(n)) }
        }
        let n = opus.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Int32 in
            guard let p = raw.bindMemory(to: UInt8.self).baseAddress else { return -1 }
            return r.scratch.withUnsafeMutableBufferPointer {
                opus_decode_float(r.decoder, p, Int32(raw.count), $0.baseAddress!, Int32(RemoteVoice.maxFrame), 0)
            }
        }
        if n > 0 { push(r, frames: Int(n)) }
    }

    private func push(_ r: RemoteVoice, frames: Int) {
        lock.locked { r.write(r.scratch, frames: frames) }
    }

    /// Someone left the call: their queue and decoder go.
    func forget(_ user: String) {
        lock.locked { remotes[user] = nil }
    }

    /// Stopped watching someone's screen: its sound goes.
    func forgetStream(_ user: String) {
        lock.locked { remotes["screen:" + user] = nil }
    }

    /// Audio thread. false when nothing was playing.
    private func mix(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, count n: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var any = false
        let deaf = _deafened
        for (key, r) in remotes {
            // Deafened: voices go quiet, streams you're watching don't.
            let vol = (deaf && r.channels == 1) ? 0 : (volumes[key] ?? 1)
            if r.read(left: left, right: right, count: n, volume: vol) { any = true }
        }
        // Your own microphone, while you're testing it.
        if _testing, loopCount >= 960 { // a little in hand first, so it doesn't stutter
            let cap = loop.count
            let m = min(n, loopCount)
            for i in 0..<m {
                let v = loop[(loopHead + i) % cap]
                left[i] += v
                right[i] += v
            }
            loopHead = (loopHead + m) % cap
            loopCount -= m
            any = true
        }
        // The sounds (join, mute…), once the engine's past its first moments.
        rendered += n
        if !playing.isEmpty, rendered >= Self.warmUp {
            for k in playing.indices {
                let s = playing[k].samples
                let start = playing[k].at
                let m = min(n, s.count - start)
                if m > 0 {
                    s.withUnsafeBufferPointer { b in
                        for i in 0..<m {
                            let v = b[start + i] * 0.8
                            left[i] += v
                            right[i] += v
                        }
                    }
                    any = true
                }
                playing[k].at = start + max(m, 0)
            }
            playing.removeAll { $0.at >= $0.samples.count }
        }
        if any {
            let vol = _outputVolume
            for i in 0..<n {
                left[i] = Self.soften(left[i] * vol)
                right[i] = Self.soften(right[i] * vol)
            }
        }
        return any
    }

    /// A soft limiter: below 0.8 untouched, above it eased towards 1 rather
    /// than cut off flat. Hard clipping (several loud voices, a stream at
    /// 200%) is what makes a short burst of static on a peak.
    @inline(__always)
    private static func soften(_ x: Float) -> Float {
        let a = abs(x)
        guard a > 0.8 else { return x }
        let y = 0.8 + 0.2 * tanh((a - 0.8) / 0.2)
        return x < 0 ? -y : y
    }

    // MARK: - The microphone

    /// Tap thread: converts what the microphone gave to 48 kHz mono and
    /// sends it on in 20 ms frames.
    private func captured(_ buf: AVAudioPCMBuffer) {
        guard let converter else { return }
        let ratio = Self.sampleRate / buf.format.sampleRate
        let cap = AVAudioFrameCount(Double(buf.frameLength) * ratio + 32)
        guard let out = AVAudioPCMBuffer(pcmFormat: Self.mono48k, frameCapacity: cap) else { return }
        var fed = false
        var err: NSError?
        _ = converter.convert(to: out, error: &err) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buf
        }
        guard err == nil, let ch = out.floatChannelData?[0] else { return }
        pending.append(contentsOf: UnsafeBufferPointer(start: ch, count: Int(out.frameLength)))
        while pending.count >= Self.frame {
            frame(Array(pending[0..<Self.frame]))
            pending.removeFirst(Self.frame)
        }
    }

    private func clearHeld() {
        for i in held.indices { held[i] = 0 }
        heldOpen = false
        sendGain = 0
    }

    private func frame(_ input: [Float]) {
        let (testing, gain, auto, threshold) = lock.locked { (_testing, _inputGain, _autoSensitivity, _thresholdDB) }
        if muted && !testing {
            if levelTick != 0 { levelTick = 0; onLevel?(-100, threshold, false) }
            // A real mute: nothing is sent at all (as the desktop).
            if gate.reset() { onSpeaking?(false) }
            clearHeld()
            return
        }
        var samples = input
        // Background noise out first, so the speaking detection and
        // everyone else only hear your voice. RNNoise also says how likely
        // the frame is to be speech: with it, only a voice opens the mic,
        // not a door, a keyboard or the TV's bangs.
        var voice: Float?
        if noiseSuppression { voice = denoise(&samples) }
        // Your input volume, then the speaking detection on the result (as
        // the desktop: the threshold means the same whatever the volume).
        if gain != 1 {
            for i in samples.indices { samples[i] = max(-1, min(1, samples[i] * gain)) }
        }
        let g = gate.process(samples, voice: voice, auto: auto, manualDB: threshold)
        let open = g.open
        if g.changed, !testing { onSpeaking?(open) }
        levelTick += 1
        if levelTick % 3 == 0 { onLevel?(g.level, g.threshold, open) }
        // Send the frame before this one: open if it was, or if this one
        // is (the lead-in to a word). Below the threshold, silence is sent
        // instead, which keeps the stream's timing steady rather than
        // stopping and starting it; the change is a 20 ms fade, not a cut.
        let target: Float = heldOpen || open ? 1 : 0
        let start = sendGain
        let n = Float(Self.frame)
        for i in 0..<Self.frame {
            let fade = start + (target - start) * Float(i + 1) / n
            pcm[i] = Int16(max(-1, min(1, held[i] * fade)) * 32767)
        }
        sendGain = target
        held = samples
        heldOpen = open
        if testing {
            // Back to you, as it would be sent.
            lock.locked {
                let cap = loop.count
                for i in 0..<Self.frame where loopCount < cap {
                    loop[(loopHead + loopCount) % cap] = Float(pcm[i]) / 32767
                    loopCount += 1
                }
            }
            return
        }
        guard let encoder else { return }
        let bytes = pcm.withUnsafeBufferPointer { p in
            packet.withUnsafeMutableBufferPointer { o in
                opus_encode(encoder, p.baseAddress!, Int32(Self.frame), o.baseAddress!, Int32(o.count))
            }
        }
        if bytes > 0 { onFrame?(Data(packet[0..<Int(bytes)])) }
    }
}

extension VoiceEngine {
    /// RNNoise on one 20 ms frame: two of its 10 ms frames, so no extra
    /// delay or resampling. It works on 16-bit-scaled samples (tap thread).
    /// Returns how likely the frame is to be speech (0–1, the likelier of
    /// its two halves).
    fileprivate func denoise(_ s: inout [Float]) -> Float? {
        if denoiser == nil { denoiser = rnnoise_create(nil) }
        guard let st = denoiser else { return nil }
        var voice: Float = 0
        for off in stride(from: 0, to: s.count - 479, by: 480) {
            for i in 0..<480 { nsIn[i] = s[off + i] * 32768 }
            let p = nsIn.withUnsafeBufferPointer { inp in
                nsOut.withUnsafeMutableBufferPointer { outp in
                    rnnoise_process_frame(st, outp.baseAddress!, inp.baseAddress!)
                }
            }
            voice = max(voice, p)
            for i in 0..<480 { s[off + i] = max(-1, min(1, nsOut[i] / 32768)) }
        }
        return voice
    }
}

/// One other person's voice (mono), or a screen share's sound (stereo):
/// its decoder and what's waiting to play, in frames (one sample per
/// channel). Everything except the decoder (decodeLock) is under the
/// engine's lock.
///
/// The cushion it keeps adapts to the connection, like the desktop's
/// smooth playback (playout.go): 40 ms to start with, 20 ms more each time
/// it runs dry while packets are still coming (up to 200 ms more), and
/// 20 ms less after every 15 s without running dry. A phone on Wi-Fi with a
/// stream coming in at the same time gets its packets much less evenly
/// than a desktop on a cable, and a fixed cushion made voices choppy.
final class RemoteVoice {
    static let maxFrame = 5760     // the longest Opus packet (120 ms)
    static let capacity = 48_000   // 1 s
    static let base = 48 * 40      // the least cushion: 40 ms
    static let step = 48 * 20      // grows and shrinks 20 ms at a time
    static let maxMargin = 48 * 200
    static let calm = 48_000 * 15  // 15 s without running dry: shrink
    static let streamStartMargin = 48 * 80   // a stream's sound starts with 120 ms in all
    static let streamMaxMargin = 48 * 400

    let channels: Int
    let decoder: OpaquePointer
    let decodeLock = NSLock()
    var scratch: [Float]
    /// Held back this much more (frames): a screen share's sound waiting
    /// for its picture.
    var extra = 0
    private var margin = 0          // the adaptive part of the cushion
    var dry = 0                     // times it ran dry with packets still coming (for the log)
    var marginMs: Int { margin / 48 }
    private var sinceDry = 0        // frames played since it last ran dry
    private var lastWrite = 0.0     // when the last packet arrived (s)
    private var ring: [Float]
    private var head = 0  // next frame to read
    private var count = 0 // frames queued
    private var priming = true
    private var fade = 0  // frames left of a fade-in
    private var highFor = 0
    private var frac = 0.0 // position between frames (a stream, playing a touch fast or slow)
    private var streamStarted = false
    private var lowest = Int.max     // least waiting so far this second (a stream)
    private var lowestLast = Int.max // ... over the last whole second
    private var lowestFor = 0        // frames played this second
    private var highest = 0          // most waiting so far this second
    private var highestLast = 0      // ... over the last whole second

    var queuedMs: Double { (Double(count) - frac) / 48 }

    init?(channels: Int = 1) {
        var err: Int32 = 0
        guard let d = opus_decoder_create(Int32(VoiceEngine.sampleRate), Int32(channels), &err), err == OPUS_OK else { return nil }
        decoder = d
        self.channels = channels
        scratch = [Float](repeating: 0, count: Self.maxFrame * channels)
        ring = [Float](repeating: 0, count: Self.capacity * channels)
    }

    deinit { opus_decoder_destroy(decoder) }

    /// What it fills up to before playing, and catches up to.
    private var target: Int { Self.base + margin + extra }

    /// n frames from src (interleaved when stereo).
    func write(_ src: [Float], frames n: Int) {
        lastWrite = CACurrentMediaTime()
        let ch = channels
        for i in 0..<n {
            if count == Self.capacity { head = (head + 1) % Self.capacity; count -= 1 } // full: oldest goes
            let at = ((head + count) % Self.capacity) * ch
            for c in 0..<ch { ring[at + c] = src[i * ch + c] }
            count += 1
        }
        // A burst after a stall far beyond the cushion: catch up at once.
        if count > target + 48 * 400 { skip(to: target) }
    }

    private func skip(to keep: Int) {
        let drop = count - keep
        guard drop > 0 else { return }
        head = (head + drop) % Self.capacity
        count = keep
        fade = 240
    }

    /// Adds up to n frames into left and right (a mono voice into both).
    /// true if anything played.
    func read(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, count n: Int, volume: Float) -> Bool {
        if channels == 2 { return readSteady(left: left, right: right, count: n, volume: volume) }
        if priming {
            guard count >= target else { return false }
            priming = false
            fade = 240 // 5 ms fade-in: no click as it starts
        }
        // More than 150 ms over the cushion for 2 s straight (after a
        // stall): skipped, so it doesn't stay as delay.
        if count > target + 48 * 150 {
            highFor += n
            if highFor > 96_000 { skip(to: target); highFor = 0 }
        } else {
            highFor = 0
        }
        let take = min(n, count)
        let ch = channels
        // Running out: the last 5 ms fade to silence (a hard stop clicks).
        let fadeOutFrom = take < n ? max(0, take - 240) : Int.max
        for i in 0..<take {
            var g = volume
            if fade > 0 { g *= Float(240 - fade) / 240; fade -= 1 }
            if i >= fadeOutFrom { g *= Float(take - i) / Float(max(1, take - fadeOutFrom)) }
            let at = ((head + i) % Self.capacity) * ch
            let l = ring[at] * g
            left[i] += l
            right[i] += ch == 2 ? ring[at + 1] * g : l
        }
        head = (head + take) % Self.capacity
        count -= take
        sinceDry += take
        if take < n {
            // Ran dry. If packets were still arriving a moment ago it was the
            // network being uneven (not them muting or leaving): keep a
            // bigger cushion from now on.
            if CACurrentMediaTime() - lastWrite < 0.3 {
                margin = min(Self.maxMargin, margin + Self.step)
                dry += 1
            }
            sinceDry = 0
            priming = true // wait for a cushion again
        } else if sinceDry > Self.calm, margin > 0 {
            margin -= Self.step
            sinceDry = 0
        }
        return take > 0
    }
}

extension RemoteVoice {
    /// A screen share's sound: the clock its picture follows, so it plays
    /// steadily, never jumping. When there's more waiting than it needs (the
    /// delay changed, or the two computers' sound clocks drift apart) it
    /// plays 1% faster until it's back, or 1% slower when it's nearly run
    /// out — too little to hear. Only a real gap (no sound arriving) makes
    /// it wait and start again.
    ///
    /// The decision goes by the least that was waiting over the last second,
    /// not by what's waiting this instant: the sound arrives in bursts, so
    /// the instant amount swings up and down all the time, and following it
    /// flipped the speed back and forth several times a second — a warble
    /// that sounded like the stream playing over itself.
    ///
    /// Its cushion adapts like a voice's, but starts bigger and grows faster:
    /// a sharer's computer sends its sound in uneven bursts (gaps of 150–250
    /// ms are normal), and each time the sound ran dry it stopped and
    /// started again — the crackle. The picture follows the sound, so a
    /// bigger cushion delays both, and they stay in step.
    fileprivate func readSteady(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, count n: Int, volume: Float) -> Bool {
        if !streamStarted {
            streamStarted = true
            margin = Self.streamStartMargin
        }
        if priming {
            guard count >= target else { return false }
            priming = false
            fade = 240
            frac = 0
            lowest = Int.max; lowestLast = Int.max; lowestFor = 0
            highest = 0; highestLast = 0
        }
        // Far too much waiting (a burst after a long stall): catch up now.
        if count > target + 48 * 400 { skipSteady(to: target); lowest = count; lowestLast = count }
        // The least and the most waiting over each second.
        lowest = min(lowest, count)
        highest = max(highest, count)
        lowestFor += n
        if lowestFor >= 48_000 {
            lowestLast = lowest
            highestLast = highest
            lowest = count
            highest = count
            lowestFor = 0
        }
        // Even its least over the last second was 20 ms more than it needs:
        // spare delay, played off 1% fast. Even its most was short of what
        // it needs (the delay was raised), or it nearly ran out (under
        // 10 ms): 1% slow, to build up. Otherwise normal speed.
        let rate: Double
        if lowestLast == Int.max { rate = 1 }
        else if lowestLast - target > 48 * 20 { rate = 1.01 }
        else if highestLast < target || lowestLast < 48 * 10 { rate = 0.99 }
        else { rate = 1 }
        var pos = frac
        var made = 0
        // About to run out: what's left fades to silence over its last 5 ms
        // instead of stopping dead (a hard stop clicks).
        let canMake = count > 1 ? min(n, Int((Double(count - 1) - pos) / rate) + 1) : 0
        let fadeOutFrom = canMake < n ? max(0, canMake - 240) : Int.max
        for i in 0..<n {
            let i0 = Int(pos)
            guard i0 + 1 < count else { break }
            let t = Float(pos - Double(i0))
            let a = ((head + i0) % Self.capacity) * 2
            let b = ((head + i0 + 1) % Self.capacity) * 2
            var g = volume
            if fade > 0 { g *= Float(240 - fade) / 240; fade -= 1 }
            if i >= fadeOutFrom { g *= Float(canMake - i) / Float(max(1, canMake - fadeOutFrom)) }
            left[i] += (ring[a] * (1 - t) + ring[b] * t) * g
            right[i] += (ring[a + 1] * (1 - t) + ring[b + 1] * t) * g
            pos += rate
            made += 1
        }
        let used = min(Int(pos), count)
        head = (head + used) % Self.capacity
        count -= used
        frac = pos - Double(Int(pos))
        sinceDry += made
        if made < n {
            // Ran dry. Still arriving a moment ago: the sound comes in
            // bursts, so keep a bigger cushion (40 ms more, up to 400).
            if CACurrentMediaTime() - lastWrite < 0.5 {
                margin = min(Self.streamMaxMargin, margin + 2 * Self.step)
            }
            dry += 1
            sinceDry = 0
            priming = true // wait for a cushion again
        } else if sinceDry > 2 * Self.calm, margin > Self.streamStartMargin {
            margin -= Self.step // 30 s without running dry: 20 ms less
            sinceDry = 0
        }
        return made > 0
    }

    private func skipSteady(to keep: Int) {
        let drop = count - keep
        guard drop > 0 else { return }
        head = (head + drop) % Self.capacity
        count = keep
        fade = 240
        frac = 0
    }
}

/// The desktop's automatic input sensitivity: open while the frame is
/// clearly above the room's background (12 dB over it, kept between −65
/// and −30 dBFS), held open through short pauses between words.
final class SpeakingGate {
    private var noise: Float = -60
    private var hang = 0
    private(set) var open = false

    /// Closes the gate. true if it was open.
    @discardableResult
    func reset() -> Bool {
        let was = open
        open = false
        hang = 0
        return was
    }

    /// voice: RNNoise's speech probability for the frame, when noise
    /// suppression's on. auto: the threshold follows the background noise;
    /// else it's manualDB. Also returns the frame's level and the threshold.
    func process(_ s: [Float], voice: Float? = nil, auto: Bool = true, manualDB: Float = -50)
        -> (open: Bool, changed: Bool, level: Float, threshold: Float) {
        var sum: Float = 0
        for v in s { sum += v * v }
        let rms = (sum / Float(s.count)).squareRoot()
        let db = rms > 0 ? 20 * log10(rms) : -100
        // The background: follows quiet quickly and loudness only slowly,
        // and never learns from frames taken for speech (as the desktop).
        // It used to creep up about 1 dB a second while you talked, so in
        // a long stretch of talking the threshold rose until quieter words
        // and the ends of sentences were cut off.
        if db < noise {
            noise += (db - noise) * 0.1
        } else if !open {
            noise += (db - noise) * 0.01
        }
        let threshold = auto ? max(-65, min(-30, noise + 12)) : manualDB
        let loud = db > threshold
        let speech: Bool
        if let voice {
            // A voice to open it; once open, anything still voice-like
            // (quieter syllables, trailing words) keeps it open.
            speech = loud && voice >= (open ? 0.15 : 0.5)
        } else {
            speech = loud
        }
        if speech { hang = 15 } else if hang > 0 { hang -= 1 }
        let now = hang > 0
        defer { open = now }
        return (now, now != open, max(-100, db), threshold)
    }
}

/// os_unfair_lock, which is fine to take on the audio thread (briefly).
final class UnfairLock: @unchecked Sendable {
    private let p: UnsafeMutablePointer<os_unfair_lock>
    init() {
        p = .allocate(capacity: 1)
        p.initialize(to: os_unfair_lock())
    }
    deinit { p.deallocate() }
    func lock() { os_unfair_lock_lock(p) }
    func unlock() { os_unfair_lock_unlock(p) }
    func locked<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}
