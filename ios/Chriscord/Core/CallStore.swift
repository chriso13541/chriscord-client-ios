import Foundation
import SwiftUI
import Observation
import AVFoundation
import UIKit
import Chriscord

/// Someone's mute and deafen, as everyone sees them.
struct PeerMute: Codable, Hashable {
    var muted: Bool
    var deafened: Bool
}

/// How loud someone plays for you, and whether you've muted them — on
/// this iPhone only, nobody else is affected (the desktop's userAudio).
struct UserAudio: Codable, Equatable {
    var volume: Double = 1   // 1 = 100%, up to 2
    var muted = false
}

/// The call's encryption (core/voice_crypto.go's snapshot).
struct CallEncryption: Decodable, Equatable {
    struct Peer: Decodable, Equatable, Hashable {
        var user: String
        /// ok, waiting, unsupported, changed, playonly, unapproved
        var status: String
    }
    var active = false
    var code = ""
    var peers: [Peer] = []
    /// Why nobody's getting this phone's key ("" if they are): then nobody
    /// can hear you.
    var noKeys: String?

    enum CodingKeys: String, CodingKey {
        case active, code, peers
        case noKeys = "no_keys"
    }
}

/// Hands everyone's voices from Go straight to the sound engine (on Go's
/// goroutines; never touches the main thread).
final class VoiceSinkBridge: NSObject, ChriscordVoiceSinkProtocol, @unchecked Sendable {
    let engine: VoiceEngine
    init(engine: VoiceEngine) { self.engine = engine }

    func onVoiceAudio(_ username: String?, opus: Data?, lost: Int) {
        guard let username, let opus, !opus.isEmpty else { return }
        engine.receive(user: username, opus: opus, lost: lost)
    }
}

/// Hands the screen share you're watching from Go to the picture and the
/// sound engine, and keeps the two in step (on Go's goroutines).
///
/// Like the desktop: both come stamped with when they were captured on the
/// sharer's clock. How long after capture each reaches this phone (on this
/// phone's clock — the two clocks' difference is the same for both, so it
/// cancels out) shows how far the picture lags the sound; the sound is held
/// back by that much more.
final class StreamSinkBridge: NSObject, ChriscordStreamSinkProtocol, @unchecked Sendable {
    let engine: VoiceEngine
    let video: StreamVideo
    private let lock = NSLock()
    private var watching: String?
    private var videoLag: Double?
    private var audioLag: Double?
    private var packets = 0
    private var delay: Double = 0
    private var offSince: Date?

    init(engine: VoiceEngine, video: StreamVideo) {
        self.engine = engine
        self.video = video
    }

    /// Whose screen to pass on (nil: nobody's).
    func watch(_ user: String?) {
        lock.lock()
        watching = user
        videoLag = nil; audioLag = nil; packets = 0; delay = 0; offSince = nil
        lock.unlock()
    }

    private func isWatched(_ user: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return watching == user
    }

    private static func nowMs() -> Double { Date().timeIntervalSince1970 * 1000 }

    func onStreamFrame(_ user: String?, frame: Data?, key: Bool, capMs: Double) {
        guard let user, let frame, isWatched(user) else { return }
        video.push(frame, key: key, capMs: capMs)
        let lag = Self.nowMs() - capMs
        lock.lock()
        // Smoothed, so one slow frame doesn't count; a big jump (a new
        // share, a reconnect) is taken as it is.
        if let v = videoLag, abs(v - lag) < 500 { videoLag = v * 0.9 + lag * 0.1 } else { videoLag = lag }
        lock.unlock()
    }

    func onStreamAudio(_ user: String?, opus: Data?, lost: Int, capMs: Double) {
        guard let user, let opus, !opus.isEmpty, isWatched(user) else { return }
        engine.receiveStream(user: user, opus: opus, lost: lost)
        // The sound is the clock: where it's playing now is this packet's
        // capture time, less what's still waiting ahead of it.
        let queued = engine.streamQueuedMs(user) ?? 40
        video.soundAt(capMs + 20 - queued)
        let lag = Self.nowMs() - capMs
        lock.lock()
        if let a = audioLag, abs(a - lag) < 500 { audioLag = a * 0.95 + lag * 0.05 } else { audioLag = lag }
        packets += 1
        var apply: Double?
        if packets % 25 == 0, let v = videoLag, let a = audioLag {
            // How much further behind capture the sound should play (beyond
            // what's already waiting) so the picture (decoded in ~15 ms) has
            // arrived by then. It only changes once
            // that's settled somewhere clearly different for 3 s — never
            // chasing one slow stretch — and the sound then eases there by
            // playing a touch slower or faster (no jumps, no gaps).
            // (what's waiting, less the extra already asked for — so the
            // answer doesn't chase its own tail)
            let want = max(0, min(400, (v + 15) - (a + queued - delay)))
            if abs(want - delay) > 40 {
                if offSince == nil { offSince = Date() }
                if let since = offSince, Date().timeIntervalSince(since) > 3 {
                    delay = want
                    apply = want
                    offSince = nil
                }
            } else {
                offSince = nil
            }
        }
        lock.unlock()
        if let apply { engine.setStreamDelay(apply, for: user) }
    }
}

/// How big a screen share you want sent to this phone (the desktop's
/// "Override stream native settings"): the server asks the sharer for a
/// smaller version when someone wants less.
enum StreamQuality: String, CaseIterable, Identifiable {
    case source, hd, sd
    var id: String { rawValue }
    var label: String {
        switch self {
        case .source: "Source"
        case .hd: "720p"
        case .sd: "480p"
        }
    }
    var limit: (height: Int, fps: Int) {
        switch self {
        case .source: (0, 0)
        case .hd: (720, 30)
        case .sd: (480, 30)
        }
    }
}

/// One server's voice channels, as its voice_state says.
struct VoiceSnapshot {
    var channels: [String: [String]] = [:]
    var reconnecting: [String: [String]] = [:]
    var muteStates: [String: PeerMute] = [:]
    var serverMuted: Set<String> = []
    var serverDeafened: Set<String> = []
    var screenOn: Set<String> = []
}

/// Calls: who's in which voice channel on the server, and the one this
/// phone is in. Like the desktop, mute and deafen stay as you left them,
/// for the next call.
@MainActor
@Observable
final class CallStore {
    // The whole server's voice channels (voice_state).
    var channels: [String: [String]] = [:]
    var reconnecting: [String: [String]] = [:]
    var muteStates: [String: PeerMute] = [:]
    var serverMuted: Set<String> = []
    var serverDeafened: Set<String> = []
    /// Who's sharing their screen (in any call).
    var screenOn: Set<String> = []

    /// Whose screen share this phone is watching (nil: nobody's).
    var watching: String?
    /// The stream's full screen (false: shrunk back to the call, still
    /// watching — its tile shows the picture).
    var streamPresented = false
    /// Its picture's size, once the first frame's shown (nil: waiting).
    var streamSize: CGSize?
    /// Picture in picture can start (the full screen's button shows), and
    /// whether it's up.
    var pipPossible = false
    var pipActive = false
    var streamQuality = StreamQuality(rawValue: UserDefaults.standard.string(forKey: "streamQuality") ?? "") ?? .source

    // The call this phone is in.
    var boardID: String?
    var boardName = ""
    /// connecting, connected, disconnected, failed, reconnecting
    var connection = ""
    /// Who's talking in this call (everyone else's from the server, yours
    /// from your own microphone).
    var speaking: Set<String> = []
    /// Whoever talked last (the little tile shows them).
    var lastSpeaker: String?
    var encryption = CallEncryption()
    var joinedAt: Date?

    var muted = UserDefaults.standard.bool(forKey: "voiceMuted")
    var deafened = UserDefaults.standard.bool(forKey: "voiceDeafened")
    /// RNNoise on your microphone — on unless you turn it off, like the desktop.
    var noiseSuppression = UserDefaults.standard.object(forKey: "noiseSuppression") as? Bool ?? true

    // Voice settings (Account → Settings → Voice & Video, and holding your own tile),
    // the desktop's defaults.
    /// Your microphone's volume (1 = 100%, up to 2).
    var inputGain = UserDefaults.standard.object(forKey: "inputGain") as? Double ?? 1
    /// Everything you hear in calls (1 = 100%, up to 2).
    var outputVolume = UserDefaults.standard.object(forKey: "outputVolume") as? Double ?? 1
    /// Input sensitivity worked out from your background noise…
    var autoSensitivity = UserDefaults.standard.object(forKey: "autoSensitivity") as? Bool ?? true
    /// …or how loud you have to be (dBFS, −100 to 0) to be sent.
    var sensitivityDB = UserDefaults.standard.object(forKey: "sensitivityDB") as? Double ?? -50
    /// The meter: your level, the threshold it's against (the automatic
    /// one, when that's on), and whether you're being sent. Only moves
    /// while the microphone's on (in a call, or testing).
    var inputLevel: Double = -100
    var inputThreshold: Double = -50
    var inputOpen = false
    /// Testing your microphone (not in a call): you hear yourself as
    /// you'd be sent.
    var micTesting = false

    /// Per-person volume and mute, kept on this iPhone by username.
    var userAudio: [String: UserAudio] = {
        guard let d = UserDefaults.standard.data(forKey: "userAudio"),
              let m = try? JSONDecoder().decode([String: UserAudio].self, from: d) else { return [:] }
        return m
    }()
    /// Each person's profile colour for their tile (#rrggbb, "" for none),
    /// as the desktop paints them.
    var tints: [String: String] = [:]
    @ObservationIgnored private var tintLoads: Set<String> = []

    /// The call screen is up (false: the little tile floats instead).
    var presented = false
    /// Whose menu is open (holding their tile or their row).
    var menuUser: String?
    /// Whose profile to show (from that menu).
    var profileUser: String?
    /// Where the little tile sits (its centre), once it's been dragged.
    var tileCenter: CGPoint?
    /// Where the floating tile is on the screen (the drawer's swipe stays
    /// off it). Not observed: it changes as the tile's dragged.
    @ObservationIgnored var tileFrame: CGRect = .null

    // Asking for the microphone.
    var micExplain = false
    var micDenied = false
    /// The channel waiting on the microphone question.
    private(set) var pendingJoin: Board?

    var inCall: Bool { boardID != nil }

    // MARK: The call on another server
    //
    // channels, reconnecting, muteStates, serverMuted, serverDeafened and
    // screenOn above are always the server on screen's (its channel list
    // shows them). When you open another server during a call, the call
    // stays up on its own connection (core/calllink.go) and its server's
    // voice state goes in `away` instead; the call* values below read
    // whichever one the call is on.

    /// The server the call's on (nil: no call).
    var callDomain: String?
    /// Its name, for the call screen while you're looking at another one.
    var callServerName = ""
    /// Your username there.
    @ObservationIgnored private var callMe = ""
    /// The call's server's voice state while another server's on screen
    /// (nil: the call's on the server on screen, or there's no call).
    var away: VoiceSnapshot?
    /// The open menu came from the call screen (not the channel list).
    var menuFromCall = false

    var callChannels: [String: [String]] { away?.channels ?? channels }
    var callReconnecting: [String: [String]] { away?.reconnecting ?? reconnecting }
    var callScreenOn: Set<String> { away?.screenOn ?? screenOn }
    var callServerMuted: Set<String> { away?.serverMuted ?? serverMuted }
    var callServerDeafened: Set<String> { away?.serverDeafened ?? serverDeafened }

    /// Someone's mute and deafen in the call (the call screen's tiles).
    func callStatus(_ user: String) -> PeerMute {
        if user == me, inCall { return PeerMute(muted: muted || deafened, deafened: deafened) }
        return (away?.muteStates ?? muteStates)[user] ?? PeerMute(muted: false, deafened: false)
    }

    private var viewSnapshot: VoiceSnapshot {
        VoiceSnapshot(channels: channels, reconnecting: reconnecting, muteStates: muteStates,
                      serverMuted: serverMuted, serverDeafened: serverDeafened, screenOn: screenOn)
    }

    private func clearView() {
        channels = [:]
        reconnecting = [:]
        muteStates = [:]
        serverMuted = []
        screenOn = []
        serverDeafened = []
    }

    @ObservationIgnored let engine = VoiceEngine()
    @ObservationIgnored let streamVideo = StreamVideo()
    @ObservationIgnored private let sink: VoiceSinkBridge
    @ObservationIgnored private let streamSink: StreamSinkBridge
    @ObservationIgnored private let core: Core
    @ObservationIgnored weak var chat: ChatStore?
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var pip: StreamPiP?
    @ObservationIgnored private var activeObserver: NSObjectProtocol?

    init(core: Core) {
        self.core = core
        sink = VoiceSinkBridge(engine: engine)
        streamSink = StreamSinkBridge(engine: engine, video: streamVideo)
        core.c.setVoiceSink(sink)
        core.c.setStreamSink(streamSink)
        let c = core
        engine.onFrame = { data in c.c.sendVoiceFrame(data) }
        engine.onSpeaking = { [weak self] open in
            c.c.setSpeaking(open)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.setSpeaking(self?.me ?? "", open) }
            }
        }
        engine.onFailure = { [weak self] text in
            MainActor.assumeIsolated { self?.chat?.notice = text }
        }
        streamVideo.onNeedKeyframe = { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let user = self?.watching else { return }
                    Task.detached { _ = try? c.c.requestScreenKeyframe(user) }
                }
            }
        }
        streamVideo.onSize = { [weak self] size in
            MainActor.assumeIsolated { self?.streamSize = size }
        }
        let pip = StreamPiP(video: streamVideo)
        pip.onChange = { [weak self, weak pip] in
            guard let self, let pip else { return }
            if self.pipPossible != pip.isPossible { self.pipPossible = pip.isPossible }
            if self.pipActive != pip.isActive { self.pipActive = pip.isActive }
        }
        self.pip = pip
        // Back in the app: the stream comes back from picture in picture
        // to the app's own player.
        activeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.pip?.stop() }
        }
        engine.muted = muted
        engine.deafened = deafened
        engine.noiseSuppression = noiseSuppression
        engine.inputGain = Float(inputGain)
        engine.outputVolume = Float(outputVolume)
        engine.setSensitivity(auto: autoSensitivity, thresholdDB: Float(sensitivityDB))
        engine.onLevel = { [weak self] level, threshold, open in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.inputLevel = Double(level)
                    self.inputThreshold = Double(threshold)
                    if self.inputOpen != open { self.inputOpen = open }
                }
            }
        }
        for (user, a) in userAudio { engine.setVolume(Float(a.muted ? 0 : a.volume), for: user) }
    }

    // MARK: - Watching screen shares

    /// Starts watching someone's screen share (one at a time on the phone).
    func watch(_ user: String) {
        guard inCall, user != me else { return }
        if watching == user { streamPresented = true; return }
        if let old = watching { stopWatching(old, tellServer: true) }
        watching = user
        streamPresented = true
        streamSize = nil
        streamVideo.reset()
        streamSink.watch(user)
        engine.setVolume(Float(streamAudio(user).muted ? 0 : streamAudio(user).volume), for: "screen:" + user)
        sendWatch(user, true)
        pip?.prepare()
    }

    /// The stream in picture in picture (the full screen's button).
    func startPictureInPicture() {
        streamPresented = false
        pip?.start()
    }

    /// The stream full screen (tapping the floating player).
    func expandStream() {
        guard watching != nil else { return }
        streamPresented = true
    }

    /// Back to the call screen from the stream's full screen, still watching.
    func minimizeStream() {
        streamPresented = false
        presented = true
    }

    /// Stops watching (closing the viewer, or the share ended).
    func stopWatching() {
        guard let user = watching else { return }
        stopWatching(user, tellServer: true)
    }

    private func stopWatching(_ user: String, tellServer: Bool) {
        pip?.tearDown()
        streamSink.watch(nil)
        engine.forgetStream(user)
        streamVideo.reset()
        if watching == user {
            watching = nil
            streamSize = nil
            streamPresented = false
        }
        if tellServer, inCall { sendWatch(user, false) }
    }

    private func sendWatch(_ user: String, _ on: Bool) {
        let core = self.core, limit = streamQuality.limit
        Task.detached {
            do {
                try core.c.watchScreen(user, watch: on, height: limit.height, fps: limit.fps)
            } catch {
                await MainActor.run { self.chat?.notice = "Couldn’t \(on ? "watch" : "stop watching"): \(error.localizedDescription)" }
            }
        }
    }

    func setStreamQuality(_ q: StreamQuality) {
        streamQuality = q
        UserDefaults.standard.set(q.rawValue, forKey: "streamQuality")
        if let user = watching { sendWatch(user, true) } // the server goes by the latest
    }

    /// A stream's own volume and mute (the desktop keeps them per sharer).
    func streamAudio(_ user: String) -> UserAudio { audio("screen:" + user) }

    func setStreamVolume(_ v: Double, for user: String) { setVolume(v, for: "screen:" + user) }

    func toggleStreamMute(_ user: String) { toggleLocalMute("screen:" + user) }

    // MARK: - Noise suppression

    func setInputGain(_ v: Double) {
        inputGain = min(2, max(0, v))
        engine.inputGain = Float(inputGain)
        UserDefaults.standard.set(inputGain, forKey: "inputGain")
    }

    func setOutputVolume(_ v: Double) {
        outputVolume = min(2, max(0, v))
        engine.outputVolume = Float(outputVolume)
        UserDefaults.standard.set(outputVolume, forKey: "outputVolume")
    }

    func setSensitivity(auto: Bool? = nil, db: Double? = nil) {
        if let auto { autoSensitivity = auto }
        if let db { sensitivityDB = min(0, max(-100, db)) }
        engine.setSensitivity(auto: autoSensitivity, thresholdDB: Float(sensitivityDB))
        UserDefaults.standard.set(autoSensitivity, forKey: "autoSensitivity")
        UserDefaults.standard.set(sensitivityDB, forKey: "sensitivityDB")
    }

    /// Hear yourself as you'd be sent (not in a call: in one, the meter
    /// already moves). Asks for the microphone the first time.
    func startMicTest() {
        guard !inCall, !micTesting else { return }
        if AVAudioApplication.shared.recordPermission != .granted {
            AVAudioApplication.requestRecordPermission { ok in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        if ok { self.startMicTest() } else { self.micDenied = true }
                    }
                }
            }
            return
        }
        micTesting = true
        Task {
            do {
                try await engine.start()
                guard micTesting, !inCall else { return }
                engine.testing = true
            } catch {
                micTesting = false
                chat?.notice = "Couldn’t start your microphone: \(error.localizedDescription)"
            }
        }
    }

    func stopMicTest() {
        guard micTesting else { return }
        micTesting = false
        engine.testing = false
        inputLevel = -100
        inputOpen = false
        if !inCall { engine.stop() }
    }

    func setNoiseSuppression(_ on: Bool, announce: Bool = false) {
        noiseSuppression = on
        engine.noiseSuppression = on
        UserDefaults.standard.set(on, forKey: "noiseSuppression")
        UISelectionFeedbackGenerator().selectionChanged()
        if announce { chat?.notice = "Noise suppression \(on ? "on" : "off")" }
    }

    // MARK: - Per-person settings

    func openMenu(for user: String, fromCall: Bool = false) {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        menuFromCall = fromCall
        menuUser = user
    }

    func audio(_ user: String) -> UserAudio { userAudio[user] ?? UserAudio() }

    func setVolume(_ volume: Double, for user: String) {
        var a = audio(user)
        a.volume = min(2, max(0, volume))
        saveAudio(a, for: user)
    }

    func toggleLocalMute(_ user: String) {
        var a = audio(user)
        a.muted.toggle()
        saveAudio(a, for: user)
        UISelectionFeedbackGenerator().selectionChanged()
    }

    private func saveAudio(_ a: UserAudio, for user: String) {
        userAudio[user] = (a == UserAudio()) ? nil : a
        engine.setVolume(Float(a.muted ? 0 : a.volume), for: user)
        if let d = try? JSONEncoder().encode(userAudio) { UserDefaults.standard.set(d, forKey: "userAudio") }
    }

    /// Their tile's colour: their profile colour, else their picture-less
    /// colour (the desktop's avatarColour).
    func tileColor(_ user: String) -> (color: Color, tinted: Bool) {
        if let t = tints[user], !t.isEmpty { return (Color(hex: t), true) }
        return (AvatarView.color(for: user), false)
    }

    func loadTint(_ user: String) async {
        guard tints[user] == nil, !tintLoads.contains(user), let chat else { return }
        tintLoads.insert(user)
        defer { tintLoads.remove(user) }
        var t = ""
        if user == me { t = core.c.ownTint() }
        if t.isEmpty, let card = try? await chat.userCard(user) { t = card.tint ?? "" }
        tints[user] = t
    }

    /// Their profile changed: their tile's colour is fetched again.
    func profileChanged(_ user: String) {
        tints[user] = nil
        if participants.contains(user) { Task { await loadTint(user) } }
    }

    // MARK: - Moderating (server mute / deafen, move, disconnect)

    /// The other voice channels someone can be moved to.
    func moveTargets(for user: String) -> [Board] {
        let here = channels.first { $0.value.contains(user) }?.key
        return (chat?.rooms ?? []).filter(\.isVoice).flatMap(\.boards).filter { $0.id != here }
    }

    /// What moderation you're offered for them (and the server allows).
    func canModerate(_ user: String) -> (mute: Bool, deafen: Bool, move: Bool) {
        // From the call screen while the call's on another server: your
        // roles and the moderation messages would be the server on
        // screen's, not the call's. Open the call's server to moderate.
        if menuFromCall, away != nil { return (false, false, false) }
        guard let chat, chat.permsV2, chat.outranks(user) else { return (false, false, false) }
        return (chat.can(Perm.muteMembers), chat.can(Perm.deafenMembers), chat.can(Perm.moveMembers))
    }

    func serverMute(_ user: String, _ on: Bool) {
        moderate(on ? "server mute them" : "lift the server mute") { try $0.c.serverMuteMember(user, muted: on) }
    }

    func serverDeafen(_ user: String, _ on: Bool) {
        moderate(on ? "server deafen them" : "lift the server deafen") { try $0.c.serverDeafenMember(user, deafened: on) }
    }

    /// Moves them to another voice channel, or with nil disconnects them.
    func move(_ user: String, to board: Board?) {
        moderate(board == nil ? "disconnect them" : "move them") { try $0.c.moveMember(user, boardID: board?.id ?? "") }
    }

    private func moderate(_ what: String, _ work: @escaping @Sendable (Core) throws -> Void) {
        let core = self.core
        Task {
            do {
                try await background { try work(core) }
            } catch {
                self.chat?.notice = "Couldn’t \(what): \(error.localizedDescription)"
            }
        }
    }

    /// You: on the call's server while it's off screen, else on the one on screen.
    var me: String {
        if away != nil, !callMe.isEmpty { return callMe }
        return chat?.username ?? ""
    }

    /// Everyone in this call, you first, then by name.
    var participants: [String] {
        guard let b = boardID else { return [] }
        var list = (callChannels[b] ?? []).filter { $0 != me }
        list.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        return [me] + list
    }

    /// Who the little tile shows: whoever's talking (someone else first),
    /// else whoever talked last, else you.
    var tileUser: String {
        if let s = lastSpeaker, speaking.contains(s), s != me { return s }
        if let other = participants.first(where: { $0 != me && speaking.contains($0) }) { return other }
        if speaking.contains(me) { return me }
        if let s = lastSpeaker, participants.contains(s) { return s }
        return me
    }

    func occupants(_ boardID: String) -> [String] {
        var list = channels[boardID] ?? []
        if boardID == self.boardID, !list.contains(me) { list.append(me) }
        return list.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// You're in this voice channel, but on another device (the server
    /// lists you there, and this iPhone isn't in it).
    func isOnOtherDevice(_ boardID: String) -> Bool {
        !me.isEmpty && self.boardID != boardID && (channels[boardID] ?? []).contains(me)
    }

    func status(_ user: String) -> PeerMute {
        if user == me, inCall { return PeerMute(muted: muted || deafened, deafened: deafened) }
        return muteStates[user] ?? PeerMute(muted: false, deafened: false)
    }

    // MARK: - Joining and leaving

    /// Tapping a voice channel (or its people): opens the call if you're in
    /// it, joins it otherwise. The first time, the microphone is asked for.
    func open(_ board: Board) {
        if boardID == board.id {
            withAnimation(.spring(response: 0.4, dampingFraction: 0.88)) { presented = true }
            return
        }
        guard chat?.can(Perm.connect) ?? false else {
            chat?.notice = "You don’t have permission to join voice channels on this server"
            return
        }
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            start(board)
        case .denied:
            pendingJoin = board
            micDenied = true
        default:
            pendingJoin = board
            micExplain = true
        }
    }

    /// After Chriscord's own explanation: iOS's microphone question.
    func askForMicrophone() {
        let board = pendingJoin
        micExplain = false
        Task {
            let ok = await AVAudioApplication.requestRecordPermission()
            guard let board else { return }
            if ok {
                pendingJoin = nil
                start(board)
            } else {
                pendingJoin = board
                micDenied = true
            }
        }
    }

    /// No microphone: join anyway, muted (you can still listen).
    func joinWithoutMicrophone() {
        micDenied = false
        guard let board = pendingJoin else { return }
        pendingJoin = nil
        if !muted { setMuted(true, sound: false) }
        start(board)
    }

    /// A microphone question closed: forget the channel it was for, unless
    /// another question has taken over.
    func micPromptClosed() {
        DispatchQueue.main.async { [self] in
            if !micExplain && !micDenied { pendingJoin = nil }
        }
    }

    func openSettings() {
        micDenied = false
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
    }

    private func start(_ board: Board) {
        // In a call on another device: joining here moves it (the server
        // hangs that one up), as on the desktop.
        let moving = !inCall && channels.keys.contains { isOnOtherDevice($0) }
        if inCall { leave() }
        if micTesting { // the test's engine carries on as the call's
            micTesting = false
            engine.testing = false
        }
        if AVAudioApplication.shared.recordPermission != .granted, !muted { setMuted(true, sound: false) }
        engine.muted = muted || deafened
        engine.deafened = deafened
        boardID = board.id
        boardName = board.name
        // Calls are joined on the server on screen.
        callDomain = chat?.connectedDomain
        callServerName = chat?.serverName(callDomain) ?? ""
        callMe = chat?.username ?? ""
        away = nil
        connection = "connecting"
        speaking = []
        lastSpeaker = nil
        encryption = CallEncryption()
        joinedAt = Date()
        withAnimation(.spring(response: 0.42, dampingFraction: 0.88)) { presented = true }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        logPlayback(board.id)
        let core = self.core, id = board.id, others = othersJSON(board.id)
        let m = muted || deafened, d = deafened
        Task {
            // The sound first (off the main thread: activating the audio
            // session can take a moment), then the call itself.
            do {
                try await engine.start()
            } catch {
                guard self.boardID == id else { return }
                self.chat?.notice = "Couldn’t start the call’s sound: \(error.localizedDescription)"
                self.endLocal(sound: false)
                return
            }
            guard self.boardID == id else { return } // left (or switched) meanwhile
            engine.play("join")
            if moving { self.chat?.notice = "Moved your call to this iPhone" }
            do {
                try await background {
                    core.c.setVoiceMuted(m)
                    core.c.setVoiceDeafened(d)
                    try core.c.joinVoice(id, others: others)
                }
            } catch {
                guard self.boardID == id else { return }
                self.chat?.notice = "Couldn’t join \(board.name): \(error.localizedDescription)"
                self.endLocal(sound: false)
            }
        }
    }

    /// Every 5 s in a call, how playback's going, beside Go's arrival lines
    /// ("voice: name — … packets, … lost, longest gap …"): a voice that
    /// runs dry while its packets arrive fine is a problem on the phone; one
    /// whose packets come late or get lost is the network.
    @ObservationIgnored private var playbackLog: Task<Void, Never>?

    private func logPlayback(_ board: String) {
        let engine = self.engine
        playbackLog?.cancel() // one at a time (leaving and rejoining quickly left two)
        playbackLog = Task { [weak self] in
            while true {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled, let self, self.boardID == board else { return }
                let line = engine.playbackStats()
                    .map { "\($0.key): ran dry \($0.dry)×, cushion \($0.cushionMs) ms, queued \($0.queuedMs) ms" }
                    .joined(separator: " | ")
                if !line.isEmpty { print("audio: \(line)\(self.watching != nil ? " (watching a stream)" : "")") }
            }
        }
    }

    /// Hangs up.
    func leave() {
        guard inCall else { return }
        let core = self.core
        Task.detached { core.c.leaveVoice() }
        endLocal(sound: true)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    /// The call's over here (left, moved, removed, or the server went).
    func endLocal(sound: Bool = true) {
        guard inCall else { return }
        reconnectTask?.cancel()
        if sound { engine.play("leave") }
        engine.stop(after: sound ? 1.2 : 0) // the leave sound is just under a second
        inputLevel = -100
        inputOpen = false
        boardID = nil
        callDomain = nil
        callServerName = ""
        callMe = ""
        away = nil
        connection = ""
        speaking = []
        lastSpeaker = nil
        encryption = CallEncryption()
        joinedAt = nil
        withAnimation(.easeOut(duration: 0.3)) { presented = false }
        if let user = watching { stopWatching(user, tellServer: false) }
    }

    /// Off the server on screen (left it, kicked, signed out). A call on
    /// it ends; a call on another server carries on.
    func serverGone() {
        if away == nil { endLocal(sound: inCall) }
        clearView()
    }

    /// After opening a server: if the call was meant to stay up on its own
    /// connection but core couldn't keep it (its server's connection was
    /// already down, say), it's over — say so rather than show a dead call.
    func syncWithCore() {
        guard inCall, away != nil, !core.c.callIsAway() else { return }
        endLocal(sound: true)
        chat?.notice = "Your call ended when you switched servers"
    }

    /// Opening another server. A call on the one on screen stays up (core
    /// keeps its connection): its voice state moves to `away` until the
    /// call's server sends its own.
    func leavingView() {
        if inCall, away == nil { away = viewSnapshot }
        clearView()
    }

    /// The connection to the server came back: the server took us out of
    /// the call when it went, so join it again.
    func serverReconnected() {
        // A call on another server has its own connection (core gets it back).
        guard let b = boardID, away == nil else { return }
        reconnectTask?.cancel() // a rebuild started before the server connection went: this replaces it
        connection = "reconnecting"
        let core = self.core, others = othersJSON(b), m = muted || deafened, d = deafened
        Task {
            do {
                // All of it off the main thread: each sends on the server
                // connection, which can take seconds on a network that's
                // just changed — the app froze while it waited.
                try await background {
                    core.c.setVoiceMuted(m)
                    core.c.setVoiceDeafened(d)
                    try core.c.joinVoice(b, others: others)
                }
                if let user = self.watching { self.streamVideo.reset(); self.sendWatch(user, true) }
            } catch {
                self.chat?.notice = "Couldn’t rejoin the call: \(error.localizedDescription)"
            }
        }
    }

    private func othersJSON(_ board: String) -> String {
        let others = (callChannels[board] ?? []).filter { $0 != me }
        return (try? String(data: JSONEncoder().encode(others), encoding: .utf8)) ?? "[]"
    }

    // MARK: - Mute and deafen

    func toggleMute() {
        // Unmuting while deafened undeafens too (as Discord does).
        if deafened && muted {
            setDeafened(false)
            return
        }
        setMuted(!muted, sound: true)
    }

    func toggleDeafen() {
        setDeafened(!deafened)
    }

    private func setMuted(_ on: Bool, sound: Bool) {
        if !on, AVAudioApplication.shared.recordPermission != .granted {
            micDenied = true
            return
        }
        muted = on
        UserDefaults.standard.set(on, forKey: "voiceMuted")
        engine.muted = on || deafened
        if on { setSpeaking(me, false) }
        let core = self.core
        Task.detached { core.c.setVoiceMuted(on) }
        if sound { engine.play(on ? "mute" : "unmute") }
        UISelectionFeedbackGenerator().selectionChanged()
    }

    /// Deafening mutes too, and undeafening unmutes (the desktop's toggle)
    /// — unless there's no microphone to unmute.
    private func setDeafened(_ on: Bool) {
        let mic = AVAudioApplication.shared.recordPermission == .granted
        deafened = on
        muted = on || !mic
        UserDefaults.standard.set(deafened, forKey: "voiceDeafened")
        UserDefaults.standard.set(muted, forKey: "voiceMuted")
        engine.deafened = deafened
        engine.muted = muted
        if muted { setSpeaking(me, false) }
        let core = self.core, m = muted, d = deafened
        Task.detached {
            core.c.setVoiceMuted(m)
            core.c.setVoiceDeafened(d)
        }
        engine.play(on ? "deafen" : "undeafen")
        UISelectionFeedbackGenerator().selectionChanged()
    }

    private func setSpeaking(_ user: String, _ on: Bool) {
        guard !user.isEmpty else { return }
        if on {
            speaking.insert(user)
            lastSpeaker = user
        } else {
            speaking.remove(user)
        }
    }

    // MARK: - Events from Go

    private struct StateEvent: Decodable {
        var channels: [String: [String]]?
        var reconnecting: [String: [String]]?
        var muteStates: [String: PeerMute]?
        var serverMuted: [String]?
        var serverDeafened: [String]?
        var screenOn: [String]?
        /// Which server, and whether it's the call's while another's on screen.
        var domain: String?
        var away: Bool?
        /// Which name is you on that server, by public key (newer servers).
        var me: String?
        enum CodingKeys: String, CodingKey {
            case channels, reconnecting, domain, away, me
            case screenOn = "screen_on"
            case muteStates = "mute_states"
            case serverMuted = "server_muted"
            case serverDeafened = "server_deafened"
        }
    }

    private struct SpeakingEvent: Decodable {
        var boardID: String
        var username: String
        var speaking: Bool
        var away: Bool?
        enum CodingKeys: String, CodingKey { case username, speaking, away; case boardID = "board_id" }
    }

    private struct MuteEvent: Decodable {
        var username: String
        var muted: Bool
        var deafened: Bool
        var away: Bool?
    }

    private struct SnapshotEvent: Decodable {
        struct Entry: Decodable { var username: String; var muted: Bool; var deafened: Bool }
        var statuses: [Entry]
        var away: Bool?
    }

    private func same(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b else { return false }
        return a.lowercased() == b.lowercased()
    }

    /// true if it was a call event.
    func handle(kind: String, payload: String) -> Bool {
        switch kind {
        case "voice_state":
            guard let s = StateEvent.decode(payload) else { return true }
            let fresh = VoiceSnapshot(channels: s.channels ?? [:], reconnecting: s.reconnecting ?? [:],
                                      muteStates: s.muteStates ?? [:], serverMuted: Set(s.serverMuted ?? []),
                                      serverDeafened: Set(s.serverDeafened ?? []), screenOn: Set(s.screenOn ?? []))
            // Whose state is it? The call's server's while it's off screen
            // ("away"), else the server on screen's — which is the call's
            // too when the call's on it, or it's just come back on screen.
            let isAway = s.away ?? false
            if !isAway, away != nil, same(s.domain, callDomain) { away = nil } // the call's server, on screen again
            let callSide = inCall && (isAway || away == nil)
            // You in the call, by key (the server says which name is yours).
            if callSide, let m = s.me, !m.isEmpty { callMe = m }
            let before = boardID.map { Set(callChannels[$0] ?? []) } ?? []
            // For the sounds: who's there counting people reconnecting (a
            // phone changing networks isn't leaving and joining), and who
            // was sharing.
            let wasHere = boardID.map { before.union(callReconnecting[$0] ?? []) } ?? []
            let wasSharing = callScreenOn
            if isAway {
                guard inCall else { return true }
                var a = fresh
                if let m = s.muteStates { a.muteStates = (away?.muteStates ?? [:]).merging(m) { _, new in new } }
                away = a
            } else {
                channels = fresh.channels
                reconnecting = fresh.reconnecting
                if let m = s.muteStates { muteStates.merge(m) { _, new in new } }
                serverMuted = fresh.serverMuted
                serverDeafened = fresh.serverDeafened
                if fresh.screenOn != screenOn { print("screen: sharing now: \(fresh.screenOn.sorted()) (was \(screenOn.sorted()))") }
                screenOn = fresh.screenOn
            }
            guard callSide else { return true }
            // The share you're watching ended (or they left).
            if let w = watching, !callScreenOn.contains(w) || !(callChannels[boardID ?? ""] ?? []).contains(w) {
                stopWatching(w, tellServer: false)
                chat?.notice = "\(chat?.displayName(w) ?? w) stopped sharing their screen"
            }
            if let b = boardID {
                let now = Set(callChannels[b] ?? [])
                for gone in before.subtracting(now) where gone != me {
                    engine.forget(gone)
                    speaking.remove(gone)
                }
                callSounds(board: b, wasHere: wasHere, wasSharing: wasSharing)
            }
        case "voice_speaking":
            guard let e = SpeakingEvent.decode(payload), e.boardID == boardID, e.username != me,
                  (e.away ?? false) == (away != nil) else { return true }
            setSpeaking(e.username, e.speaking)
        case "voice_mute_state":
            guard let e = MuteEvent.decode(payload) else { return true }
            let m = PeerMute(muted: e.muted, deafened: e.deafened)
            if e.away ?? false { away?.muteStates[e.username] = m } else { muteStates[e.username] = m }
        case "voice_status_snapshot":
            guard let e = SnapshotEvent.decode(payload) else { return true }
            for st in e.statuses {
                let m = PeerMute(muted: st.muted, deafened: st.deafened)
                if e.away ?? false { away?.muteStates[st.username] = m } else { muteStates[st.username] = m }
            }
        case "voice_connection":
            guard inCall, let d = [String: String].decode(payload), let state = d["state"] else { return true }
            connection = state
            if state == "failed" { reconnectSoon() }
        case "voice_e2ee":
            if let e = CallEncryption.decode(payload) { encryption = e }
        case "voice_removed":
            let why = [String: String].decode(payload)?["message"] ?? ""
            endLocal()
            chat?.notice = why.isEmpty ? "You were taken out of the call" : why
        case "voice_moved":
            endLocal()
            chat?.notice = "Your call moved to your other device"
        case "voice_move":
            guard let d = [String: String].decode(payload), let id = d["board_id"],
                  let board = chat?.rooms.flatMap(\.boards).first(where: { $0.id == id }) else { return true }
            endLocal(sound: false)
            start(board)
            if let by = d["by"], !by.isEmpty { chat?.notice = "\(chat?.displayName(by) ?? by) moved you to \(board.name)" }
        case "voice_move_away":
            // Moved to another channel on the call's server while you're
            // looking at another one: core's already joined it there.
            guard inCall, let d = [String: String].decode(payload), let id = d["board_id"] else { return true }
            boardID = id
            boardName = d["board_name"] ?? boardName
            connection = "connecting"
            speaking = []
            lastSpeaker = nil
            if let w = watching { stopWatching(w, tellServer: false) }
            let by = d["by"] ?? ""
            chat?.notice = "\(by.isEmpty ? "A moderator" : by) moved you to \(boardName)\(callServerName.isEmpty ? "" : " on " + callServerName)"
        case "voice_restart":
            // The network changed under the call and its sound was going
            // out the old way (core/netwatch.go): rebuild it now rather than
            // waiting ~10 s for the connection to be declared failed.
            if inCall { reconnectSoon(after: 0) }
        case "voice_error":
            chat?.notice = [String: String].decode(payload)?["message"]
        default:
            return false
        }
        return true
    }

    /// Sounds for what others do in your call, as the desktop plays them:
    /// someone joining or leaving, and someone starting or stopping a screen
    /// share (the desktop's stream sounds — it happens in the background,
    /// so you hear that it started). Only once the server has you in the
    /// call: joining yourself has its own sound, and everyone already there
    /// isn't "joining". People reconnecting still count as there.
    private func callSounds(board: String, wasHere: Set<String>, wasSharing: Set<String>) {
        guard wasHere.contains(me) else { return }
        let here = Set(callChannels[board] ?? []).union(callReconnecting[board] ?? [])
        guard here.contains(me) else { return } // you're the one leaving
        let joined = here.subtracting(wasHere).subtracting([me])
        let left = wasHere.subtracting(here).subtracting([me])
        let started = callScreenOn.subtracting(wasSharing).intersection(here).subtracting([me])
        let stopped = wasSharing.subtracting(callScreenOn).intersection(wasHere).subtracting([me])
        if !joined.isEmpty { engine.play("join") } else if !left.isEmpty { engine.play("leave") }
        if !started.isEmpty { engine.play("webcam_start") } else if !stopped.isEmpty { engine.play("webcam_stop") }
    }

    /// The call's connection failed (the network changed, say): rebuild it
    /// in place after a moment, as the desktop does. The server takes the
    /// fresh offer as a refresh: you stay in the call the whole time, and
    /// nobody else's keys change.
    private func reconnectSoon(after seconds: Double = 1) {
        reconnectTask?.cancel()
        guard let b = boardID else { return }
        connection = "reconnecting"
        let core = self.core
        reconnectTask = Task {
            if seconds > 0 { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
            // No network at all: nothing to rebuild with yet.
            if let net = self.chat?.network { await net.waitUntilOnline() }
            guard !Task.isCancelled, self.boardID == b else { return }
            let others = self.othersJSON(b)
            _ = try? await background { try core.c.reconnectVoice(others) }
            if let user = self.watching { self.streamVideo.reset(); self.sendWatch(user, true) }
        }
    }
}
