package chriscord

// voice.go — voice calls: the WebRTC connection to the server and the call
// signalling, the same as the desktop's voice.go. The sound itself is
// Swift's job (VoiceEngine.swift): it records the microphone, encodes
// Opus and hands each 20 ms packet to SendVoiceFrame; and it gets
// everyone else's Opus packets through VoiceSink, decodes and plays them.
// In between, this file seals and opens every packet (voice_crypto.go)
// and moves them over WebRTC (pion, pure Go).
//
// What the server expects, as from the desktop:
//   - join_voice first (so it knows we're in the channel), then the offer:
//     our send track, one receive-only audio section per person already in
//     the call (always at least one), then the camera's and the screen
//     share's send-only sections (never used here, but the server maps
//     sections by position, so the shape matches the desktop's).
//   - ICE candidates both ways, held until each side is ready for them.
//   - The server renegotiates the same connection when people join.
//
// Each other person's voice arrives as a track called "audio-<username>".

import (
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/pion/ice/v2"
	"github.com/pion/interceptor"
	"github.com/pion/transport/v2"
	"github.com/pion/transport/v2/stdnet"
	"github.com/pion/webrtc/v3"
	"github.com/pion/webrtc/v3/pkg/media"
)

const (
	voiceSampleRate = 48000
	voiceFrameMs    = 20
)

// VoiceSink receives everyone else's voices. Swift implements it.
// OnVoiceAudio is called on a background goroutine (one per person),
// with one decrypted Opus packet; lost is how many packets just before
// it went missing (to fill in with Opus' loss concealment).
type VoiceSink interface {
	OnVoiceAudio(username string, opus []byte, lost int)
}

type voiceSession struct {
	c        *Client
	board    string
	pc       *webrtc.PeerConnection
	local    *webrtc.TrackLocalStaticSample
	stopped  chan struct{}
	stopOnce sync.Once
	// The microphone's packets on their way out (sendLoop). The audio
	// thread only ever drops a packet in here: it must never wait on the
	// network, or on pion — when the network changed under a call, a
	// write that blocked stalled iOS's audio, which can freeze the app.
	out chan []byte

	// Trickle ICE: candidates are held until the other side is ready for
	// them (see the desktop's voice.go for the whole story).
	iceMu      sync.Mutex
	offerSent  bool
	pendingOut []webrtc.ICECandidateInit
	remoteSet  bool
	pendingIn  []webrtc.ICECandidateInit
}

func (s *voiceSession) close() {
	s.stopOnce.Do(func() {
		close(s.stopped)
		if pc := s.pc; pc != nil {
			// In the background: closing a connection whose network has
			// gone can take a while (or, in pion, occasionally hang), and
			// whoever's hanging up — the app reconnecting, the main thread
			// leaving a server — mustn't wait on it.
			go func() { _ = pc.Close() }()
		}
	})
}

// sendLoop seals and sends the microphone's packets, off the audio thread.
func (s *voiceSession) sendLoop() {
	for {
		select {
		case <-s.stopped:
			return
		case opus := <-s.out:
			sealed := s.c.callKeys.seal(kindAudio, opus)
			if sealed == nil {
				continue
			}
			_ = s.local.WriteSample(media.Sample{Data: sealed, Duration: voiceFrameMs * time.Millisecond})
		}
	}
}

// voiceMsg is the voice-related parts of a server message.
type voiceMsg struct {
	Channels       map[string][]string        `json:"channels"`
	Reconnecting   map[string][]string        `json:"reconnecting"`
	MuteStates     map[string]json.RawMessage `json:"mute_states"`
	ServerMuted    []string                   `json:"server_muted"`
	ServerDeafened []string                   `json:"server_deafened"`
	VideoOn        []string                   `json:"video_on"`
	ScreenOn       []string                   `json:"screen_on"`
	SDP            string                     `json:"sdp"`
	Candidate      string                     `json:"candidate"`
	SDPMid         string                     `json:"sdp_mid"`
	SDPMLineIndex  *uint16                    `json:"sdp_mline_index"`
	Muted          bool                       `json:"muted"`
	Deafened       bool                       `json:"deafened"`
	Statuses       json.RawMessage            `json:"statuses"`
	By             string                     `json:"by"`
	Keys           map[string]string          `json:"keys"` // voice_state: each person in a call's public key
}

// handleVoice takes the server's voice messages (reader). true if it was one.
// l is the link when the message came over it (the call's server while
// another one's on screen — calllink.go), else nil.
func (c *Client) handleVoice(kind string, m *serverMsg, raw []byte, l *callLink) bool {
	switch kind {
	case "voice_state", "voice_answer", "voice_ice", "voice_renegotiate", "voice_e2ee",
		"voice_speaking", "voice_mute_state", "voice_status_snapshot",
		"voice_removed", "voice_move", "voice_moved", "roster_changed":
	default:
		return false
	}
	away := l != nil
	// The server on screen while the call's on the link: its voice
	// messages are only for showing who's in its channels. Its call
	// signalling is about calls this phone isn't in (one of yours on
	// another device, say), and must never reach this call.
	onCall := away || !c.hasLink()
	domain := c.Domain()
	if away {
		domain = l.domain
	}
	var v voiceMsg
	_ = json.Unmarshal(raw, &v)
	switch kind {
	case "voice_state":
		if len(v.ScreenOn) > 0 {
			log.Printf("voice: state — sharing their screen: %v", v.ScreenOn)
		}
		if onCall {
			c.callKeys.updateRoster(v.Channels)
		}
		c.emit("voice_state", map[string]interface{}{
			"channels": orEmpty(v.Channels), "reconnecting": orEmpty(v.Reconnecting),
			"mute_states": v.MuteStates, "server_muted": v.ServerMuted, "server_deafened": v.ServerDeafened,
			"video_on": v.VideoOn, "screen_on": v.ScreenOn,
			"domain": domain, "away": away,
			// Which name is you there, by key: a name's only unique on one
			// server, and a server keeps the name a key first joined with.
			"keys": v.Keys, "me": c.meIn(v.Keys),
		})
	case "voice_e2ee":
		if onCall {
			c.callKeys.handleMessage(raw)
		}
	case "voice_answer":
		if onCall {
			c.voiceAnswer(v.SDP)
		}
	case "voice_ice":
		if onCall {
			c.voiceICE(v.Candidate, v.SDPMid, v.SDPMLineIndex)
		}
	case "voice_renegotiate":
		if onCall {
			go c.voiceRenegotiate(v.SDP) // pion work: off the reader
		}
	case "voice_speaking":
		c.emit("voice_speaking", map[string]interface{}{"board_id": m.BoardID, "username": m.Username, "speaking": speakingOf(raw),
			"domain": domain, "away": away})
	case "voice_mute_state":
		c.emit("voice_mute_state", map[string]interface{}{"board_id": m.BoardID, "username": m.Username, "muted": v.Muted, "deafened": v.Deafened,
			"domain": domain, "away": away})
	case "voice_status_snapshot":
		st := v.Statuses
		if len(st) == 0 {
			st = json.RawMessage("[]")
		}
		c.emit("voice_status_snapshot", map[string]interface{}{"board_id": m.BoardID, "statuses": st,
			"domain": domain, "away": away})
	case "voice_removed":
		if !onCall {
			break
		}
		if away {
			// (dispatchLink handles a move: the phone can't show that
			// server's channels from here.)
			why := m.Message
			if why == "" {
				why = "You were taken out of the call on " + c.serverLabel(l.domain) + "."
			}
			c.endAwayCall(why)
			break
		}
		// No longer allowed in the call (a role or channel change).
		c.stopVoice()
		c.callKeys.end()
		c.emit("voice_removed", map[string]string{"message": m.Message})
	case "voice_move":
		if !onCall {
			break
		}
		// A moderator moved us: the app joins the other channel.
		c.stopVoice()
		c.callKeys.end()
		c.emit("voice_move", map[string]string{"board_id": m.BoardID, "by": v.By})
	case "voice_moved":
		if !onCall {
			break
		}
		// This account joined the call from another device: hang up here.
		c.stopVoice()
		c.callKeys.end()
		if away {
			c.closeLink(false)
		}
		c.emit("voice_moved", map[string]string{"board_id": m.BoardID})
	case "roster_changed":
		if away {
			l.roster.changed() // the call's server's member list
		} else {
			c.roster.changed()
		}
	}
	return true
}

// meIn: which name in a voice_state's keys (username → public key) is this
// account ("" if none, or the server's too old to send keys).
func (c *Client) meIn(keys map[string]string) string {
	c.mu.Lock()
	id := c.id
	c.mu.Unlock()
	if id == nil {
		return ""
	}
	for u, k := range keys {
		if strings.EqualFold(k, id.idHex) {
			return u
		}
	}
	return ""
}

func speakingOf(raw []byte) bool {
	var s struct {
		Speaking bool `json:"speaking"`
	}
	_ = json.Unmarshal(raw, &s)
	return s.Speaking
}

func orEmpty(m map[string][]string) map[string][]string {
	if m == nil {
		return map[string][]string{}
	}
	return m
}

// ── What Swift calls ──────────────────────────────────────────────────────

// SetVoiceSink sets where everyone else's voices go.
func (c *Client) SetVoiceSink(s VoiceSink) {
	c.mu.Lock()
	c.voiceSink = s
	c.mu.Unlock()
}

// SetVoiceMuted says whether this phone's microphone is off (Swift stops
// calling SendVoiceFrame while it is; this tells everyone, for the icon).
// Outside a call it's how you'll join the next one.
func (c *Client) SetVoiceMuted(muted bool) {
	c.voiceMuted.Store(muted)
	c.sendMuteState()
}

// SetVoiceDeafened says whether you're deafened (Swift stops playing).
func (c *Client) SetVoiceDeafened(deafened bool) {
	c.voiceDeafened.Store(deafened)
	c.sendMuteState()
}

func (c *Client) sendMuteState() {
	board := c.VoiceBoard()
	if board == "" {
		return
	}
	_ = c.writeVoiceJSON(map[string]interface{}{"type": "voice_mute_state", "board_id": board,
		"muted": c.voiceMuted.Load(), "deafened": c.voiceDeafened.Load()})
}

// SetSpeaking tells everyone whether you're talking (the green ring).
func (c *Client) SetSpeaking(speaking bool) {
	board := c.VoiceBoard()
	if board == "" {
		return
	}
	go func() {
		_ = c.writeVoiceJSON(map[string]interface{}{"type": "speaking", "board_id": board, "speaking": speaking})
	}()
}

// VoiceBoard is the voice channel this phone is in ("" if none).
func (c *Client) VoiceBoard() string {
	c.voiceMu.Lock()
	defer c.voiceMu.Unlock()
	if c.voice == nil {
		return ""
	}
	return c.voice.board
}

// VoiceEncryption is the call's encryption state, as JSON: active, the
// call code, each other person's status, and why nobody can hear you
// ("no_keys") when this phone can't hand out its key.
func (c *Client) VoiceEncryption() string {
	b, _ := json.Marshal(c.callKeys.snapshot())
	return string(b)
}

// JoinVoice joins a voice channel and connects the call. others is who's
// already in it (JSON [username], without you). Returns once the offer is
// sent; "voice_connection" events say when it's actually connected.
func (c *Client) JoinVoice(boardID, others string) error {
	if !c.IsConnected() {
		return errors.New("not connected")
	}
	// A call on another server (the link) ends first: one call at a time,
	// and calls are joined on the server on screen (calllink.go).
	if c.hasLink() {
		c.stopVoice()
		c.callKeys.end()
		c.closeLink(true)
	}
	// join_voice first: it's what puts us in the server's list for the
	// channel, which the renegotiation for everyone else reads.
	if err := c.writeJSON(map[string]interface{}{"type": "join_voice", "board_id": boardID,
		"muted": c.voiceMuted.Load(), "deafened": c.voiceDeafened.Load()}); err != nil {
		return fmt.Errorf("joining: %w", err)
	}
	if err := c.startVoice(boardID, parseOthers(others), "join"); err != nil {
		return err
	}
	go c.publishPresence() // "in a call" now, not at the next minute's status
	return nil
}

// ReconnectVoice rebuilds the call's connection in place (after it
// failed, or the app reconnected to the server). Same channel; the server
// treats the fresh offer as a refresh.
func (c *Client) ReconnectVoice(others string) error {
	board := c.VoiceBoard()
	if board == "" {
		return errors.New("not in a call")
	}
	return c.startVoice(board, parseOthers(others), "reconnect")
}

// LeaveVoice hangs up. A call on another server closes its connection
// too (calllink.go): nothing else needs it.
func (c *Client) LeaveVoice() {
	c.stopVoice()
	c.callKeys.end()
	if c.hasLink() {
		c.closeLink(true)
		return
	}
	_ = c.writeJSON(map[string]string{"type": "leave_voice"})
	go c.publishPresence() // back to the phone icon now, not in a minute
}

// SendVoiceFrame sends one 20 ms Opus packet from the microphone (sealed
// end to end first). Called from the audio thread: it only queues the
// packet (sendLoop does the rest), and never waits — if the queue's full
// (the connection's stuck), the packet's dropped, as the network would.
func (c *Client) SendVoiceFrame(opus []byte) {
	c.voiceMu.Lock()
	s := c.voice
	c.voiceMu.Unlock()
	if s == nil || len(opus) == 0 {
		return
	}
	b := append([]byte(nil), opus...)
	select {
	case s.out <- b:
	default:
	}
}

func parseOthers(s string) []string {
	var out []string
	_ = json.Unmarshal([]byte(s), &out)
	return out
}

// ── The connection ────────────────────────────────────────────────────────

func newVoicePeerConnection() (*webrtc.PeerConnection, error) {
	m := &webrtc.MediaEngine{}
	if err := m.RegisterDefaultCodecs(); err != nil {
		return nil, err
	}
	reg := &interceptor.Registry{}
	if err := webrtc.RegisterDefaultInterceptors(m, reg); err != nil {
		return nil, err
	}
	var se webrtc.SettingEngine
	// Reported "failed" after ~10 s instead of 30, so the app rebuilds it.
	se.SetICETimeouts(4*time.Second, 6*time.Second, 2*time.Second)
	// No multicast DNS: iOS needs a special entitlement for multicast, and
	// the server gives real addresses anyway.
	se.SetICEMulticastDNSMode(ice.MulticastDNSModeDisabled)
	// Big receive buffers on the call's sockets: a screen share's keyframe
	// arrives as hundreds of packets at once, and iOS's default buffer is
	// small enough that the burst overflowed it — taking everyone's voice
	// packets with it (choppy voices while watching a stream).
	if n, err := stdnet.NewNet(); err == nil {
		se.SetNet(bigBufferNet{n})
	}
	api := webrtc.NewAPI(webrtc.WithMediaEngine(m), webrtc.WithInterceptorRegistry(reg), webrtc.WithSettingEngine(se))
	return api.NewPeerConnection(webrtc.Configuration{
		ICEServers: []webrtc.ICEServer{{URLs: []string{"stun:stun.l.google.com:19302"}}},
	})
}

// bigBufferNet is the normal network, but every UDP socket it opens gets
// as big a receive buffer as the system allows (up to 8 MB).
type bigBufferNet struct{ *stdnet.Net }

func (n bigBufferNet) ListenUDP(network string, laddr *net.UDPAddr) (transport.UDPConn, error) {
	c, err := n.Net.ListenUDP(network, laddr)
	if err != nil {
		return c, err
	}
	if u, ok := c.(interface{ SetReadBuffer(int) error }); ok {
		for _, size := range []int{8 << 20, 4 << 20, 2 << 20, 1 << 20} {
			if u.SetReadBuffer(size) == nil {
				break
			}
		}
	}
	return c, err
}

func (c *Client) startVoice(board string, others []string, reason string) error {
	log.Printf("voice: starting (%s) in %s, others %v", reason, board, others)
	c.stopVoice()

	local, err := webrtc.NewTrackLocalStaticSample(
		webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeOpus, ClockRate: voiceSampleRate, Channels: 1},
		"audio", "chriscord-mic")
	if err != nil {
		return fmt.Errorf("local track: %w", err)
	}
	pc, err := newVoicePeerConnection()
	if err != nil {
		return fmt.Errorf("peer connection: %w", err)
	}
	if _, err := pc.AddTrack(local); err != nil {
		pc.Close()
		return fmt.Errorf("add local track: %w", err)
	}
	// One receive-only section per person already there, always at least
	// one (a single-section offer never fires OnTrack on the server's side).
	n := len(others)
	if n < 1 {
		n = 1
	}
	for i := 0; i < n; i++ {
		if _, err := pc.AddTransceiverFromKind(webrtc.RTPCodecTypeAudio, webrtc.RTPTransceiverInit{
			Direction: webrtc.RTPTransceiverDirectionRecvonly,
		}); err != nil {
			log.Printf("voice: placeholder %d: %v", i, err)
		}
	}
	// The camera's and the screen share's send-only sections, after every
	// audio one, like the desktop's (the phone never sends on them yet).
	if cam, err := webrtc.NewTrackLocalStaticSample(webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeVP8, ClockRate: 90000}, "video", "chriscord-video"); err == nil {
		_, _ = pc.AddTransceiverFromTrack(cam, webrtc.RTPTransceiverInit{Direction: webrtc.RTPTransceiverDirectionSendonly})
	}
	if scr, err := webrtc.NewTrackLocalStaticRTP(webrtc.RTPCodecCapability{
		MimeType: webrtc.MimeTypeH264, ClockRate: 90000,
		SDPFmtpLine: "level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f",
	}, "screen", "chriscord-screen"); err == nil {
		_, _ = pc.AddTransceiverFromTrack(scr, webrtc.RTPTransceiverInit{Direction: webrtc.RTPTransceiverDirectionSendonly})
	}

	s := &voiceSession{c: c, board: board, pc: pc, local: local, stopped: make(chan struct{}), out: make(chan []byte, 25)}
	go s.sendLoop()

	pc.OnICECandidate(func(cand *webrtc.ICECandidate) {
		if cand == nil {
			return
		}
		init := cand.ToJSON()
		s.iceMu.Lock()
		if !s.offerSent {
			s.pendingOut = append(s.pendingOut, init)
			s.iceMu.Unlock()
			return
		}
		s.iceMu.Unlock()
		c.sendVoiceCandidate(board, init)
	})
	pc.OnConnectionStateChange(func(st webrtc.PeerConnectionState) {
		log.Printf("voice: connection %s", st)
		if st == webrtc.PeerConnectionStateConnected && c.currentVoice() == s {
			go c.callKeys.rehello()
		}
		if c.currentVoice() == s {
			c.emit("voice_connection", map[string]string{"state": st.String()})
		}
	})
	pc.OnTrack(func(track *webrtc.TrackRemote, _ *webrtc.RTPReceiver) {
		id := track.ID()
		switch {
		case track.Kind() == webrtc.RTPCodecTypeAudio && strings.HasPrefix(id, "audio-"):
			s.readVoice(track, strings.TrimPrefix(id, "audio-"))
		case track.Kind() == webrtc.RTPCodecTypeAudio && strings.HasPrefix(id, "screenaudio-"):
			s.readScreenAudio(track, strings.TrimPrefix(id, "screenaudio-"))
		case track.Kind() == webrtc.RTPCodecTypeVideo && strings.HasPrefix(id, "screen-"):
			s.readScreen(track, strings.TrimPrefix(id, "screen-")) // screenwatch.go
		default:
			// Cameras: not shown on the phone yet. Read and dropped so
			// nothing backs up.
			s.drain(track)
		}
	})

	offer, err := pc.CreateOffer(nil)
	if err != nil {
		pc.Close()
		return fmt.Errorf("create offer: %w", err)
	}
	if err := pc.SetLocalDescription(offer); err != nil {
		pc.Close()
		return fmt.Errorf("set local description: %w", err)
	}
	c.voiceMu.Lock()
	c.voice = s
	c.voiceMu.Unlock()

	if others == nil {
		others = []string{}
	}
	if err := c.writeVoiceJSON(map[string]interface{}{
		"type": "voice_offer", "board_id": board, "sdp": offer.SDP, "expected_others": others,
	}); err != nil {
		c.stopVoice()
		return err
	}
	// Hello to everyone in the call, for the keys — after join_voice and
	// the offer, so the server has us in the channel.
	c.callKeys.begin(board)

	s.iceMu.Lock()
	s.offerSent = true
	held := s.pendingOut
	s.pendingOut = nil
	s.iceMu.Unlock()
	for _, cand := range held {
		c.sendVoiceCandidate(board, cand)
	}
	c.emit("voice_connection", map[string]string{"state": "connecting"})
	return nil
}

// voicePathGone says whether the call's connection can't survive a network
// change by itself: it isn't connected, or the address it's sending from
// (Wi-Fi's, say) isn't the phone's any more. ICE would notice in about 10 s
// (SetICETimeouts); this lets the app rebuild the connection at once.
// A path that's still there is left alone — rebuilding costs a short gap.
func (c *Client) voicePathGone() bool {
	s := c.currentVoice()
	if s == nil {
		return false
	}
	if s.pc.ConnectionState() != webrtc.PeerConnectionStateConnected {
		return true
	}
	var local *webrtc.ICECandidate
	for _, tr := range s.pc.GetTransceivers() {
		snd := tr.Sender()
		if snd == nil || snd.Transport() == nil {
			continue
		}
		if p, err := snd.Transport().ICETransport().GetSelectedCandidatePair(); err == nil && p != nil && p.Local != nil {
			local = p.Local
			break
		}
	}
	if local == nil {
		return true
	}
	addr := local.Address
	if local.Typ != webrtc.ICECandidateTypeHost && local.RelatedAddress != "" {
		addr = local.RelatedAddress // a reflexive candidate: the address it went out from
	}
	return !haveLocalAddress(addr)
}

// haveLocalAddress: whether one of the phone's interfaces has this
// address. Anything it can't tell about counts as yes (left to ICE).
func haveLocalAddress(s string) bool {
	want := net.ParseIP(s)
	if want == nil || want.IsUnspecified() {
		return true
	}
	addrs, err := net.InterfaceAddrs()
	if err != nil {
		return true
	}
	for _, a := range addrs {
		if n, ok := a.(*net.IPNet); ok && n.IP.Equal(want) {
			return true
		}
	}
	return false
}

func (c *Client) currentVoice() *voiceSession {
	c.voiceMu.Lock()
	defer c.voiceMu.Unlock()
	return c.voice
}

func (c *Client) stopVoice() {
	c.voiceMu.Lock()
	s := c.voice
	c.voice = nil
	c.voiceMu.Unlock()
	if s != nil {
		s.close()
	}
}

func (c *Client) sendVoiceCandidate(board string, init webrtc.ICECandidateInit) {
	_ = c.writeVoiceJSON(map[string]interface{}{
		"type": "voice_ice", "board_id": board,
		"candidate": init.Candidate, "sdp_mid": init.SDPMid, "sdp_mline_index": init.SDPMLineIndex,
	})
}

func (c *Client) voiceAnswer(sdp string) {
	s := c.currentVoice()
	if s == nil {
		return
	}
	if err := s.pc.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeAnswer, SDP: sdp}); err != nil {
		c.emit("voice_error", map[string]string{"message": "the server's answer didn't apply: " + err.Error()})
		return
	}
	s.iceMu.Lock()
	s.remoteSet = true
	held := s.pendingIn
	s.pendingIn = nil
	s.iceMu.Unlock()
	for _, cand := range held {
		c.addVoiceCandidate(s, cand)
	}
}

func (c *Client) voiceICE(candidate, sdpMid string, sdpMLineIndex *uint16) {
	s := c.currentVoice()
	if s == nil {
		return
	}
	init := webrtc.ICECandidateInit{Candidate: candidate}
	if sdpMid != "" {
		init.SDPMid = &sdpMid
	}
	if sdpMLineIndex != nil {
		init.SDPMLineIndex = sdpMLineIndex
	}
	s.iceMu.Lock()
	if !s.remoteSet {
		s.pendingIn = append(s.pendingIn, init)
		s.iceMu.Unlock()
		return
	}
	s.iceMu.Unlock()
	c.addVoiceCandidate(s, init)
}

// addVoiceCandidate adds one of the server's candidates, plus a copy at the
// address this phone reaches the server at (its LAN address is no use from
// outside the LAN — over mobile data, say).
func (c *Client) addVoiceCandidate(s *voiceSession, init webrtc.ICECandidateInit) {
	if err := s.pc.AddICECandidate(init); err != nil {
		log.Printf("voice: server candidate %q: %v", init.Candidate, err)
	}
	go func() {
		cp := c.serverAddressCopy(init.Candidate)
		if cp == "" || c.currentVoice() != s {
			return
		}
		ci := init
		ci.Candidate = cp
		if err := s.pc.AddICECandidate(ci); err == nil {
			log.Printf("voice: also trying the server at %s", strings.Fields(cp)[4])
		}
	}()
}

// serverAddressCopy: the candidate with its private host address swapped
// for the public IPv4 address the server's domain resolves to ("" if that
// doesn't apply). The desktop's, unchanged.
func (c *Client) serverAddressCopy(candidate string) string {
	parts := strings.Fields(candidate)
	if len(parts) < 8 || parts[6] != "typ" || parts[7] != "host" || !strings.EqualFold(parts[2], "udp") {
		return ""
	}
	lanIP := net.ParseIP(parts[4])
	if lanIP == nil || lanIP.To4() == nil || !lanIP.IsPrivate() {
		return ""
	}
	u, err := url.Parse(normaliseHTTP(c.voiceDomain())) // the call's server
	if err != nil || u.Hostname() == "" {
		return ""
	}
	var serverIP net.IP
	if ip := net.ParseIP(u.Hostname()); ip != nil {
		serverIP = ip.To4()
	} else if ips, err := net.LookupIP(u.Hostname()); err == nil {
		for _, ip := range ips {
			if v4 := ip.To4(); v4 != nil {
				serverIP = v4
				break
			}
		}
	}
	if serverIP == nil || serverIP.IsPrivate() || serverIP.IsLoopback() || serverIP.Equal(lanIP) {
		return ""
	}
	priority, err := strconv.ParseUint(parts[3], 10, 32)
	if err != nil {
		return ""
	}
	parts[0] += "d"
	if priority > 2 {
		parts[3] = strconv.FormatUint(priority-2, 10)
	}
	parts[4] = serverIP.String()
	return strings.Join(parts, " ")
}

// voiceRenegotiate answers the server's offer for the same connection
// (someone joined): nothing already flowing is touched.
func (c *Client) voiceRenegotiate(sdp string) {
	s := c.currentVoice()
	if s == nil {
		return
	}
	if err := s.pc.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeOffer, SDP: sdp}); err != nil {
		log.Printf("voice: renegotiate: %v", err)
		return
	}
	answer, err := s.pc.CreateAnswer(nil)
	if err != nil {
		log.Printf("voice: renegotiate answer: %v", err)
		return
	}
	if err := s.pc.SetLocalDescription(answer); err != nil {
		log.Printf("voice: renegotiate set local: %v", err)
		return
	}
	_ = c.writeVoiceJSON(map[string]string{"type": "voice_renegotiate_answer", "board_id": s.board, "sdp": answer.SDP})
}

// readVoice reads one person's voice: drops late and duplicate packets,
// counts lost ones, opens each packet and hands it to Swift.
func (s *voiceSession) readVoice(track *webrtc.TrackRemote, user string) {
	log.Printf("voice: hearing %s", user)
	var have bool
	var last uint16
	st := newArrivalStats("voice", user)
	for {
		select {
		case <-s.stopped:
			return
		default:
		}
		pkt, _, err := track.ReadRTP()
		if err != nil {
			return
		}
		lost, late := 0, false
		if have {
			d := int16(pkt.SequenceNumber - last)
			switch {
			case d <= 0 && d > -100:
				late = true // late, or a duplicate
			case d <= 0 || d > 100:
				// far off: they started a new stream (reconnected)
			default:
				lost = int(d) - 1
			}
		}
		st.add(len(pkt.Payload), lost, late)
		if late {
			continue
		}
		have, last = true, pkt.SequenceNumber
		payload, ok := s.c.callKeys.open(user, kindAudio, pkt.Payload)
		if !ok {
			continue
		}
		s.c.mu.Lock()
		sink := s.c.voiceSink
		s.c.mu.Unlock()
		if sink != nil {
			sink.OnVoiceAudio(user, payload, lost)
		}
	}
}

// arrivalStats: how one person's packets are arriving, logged every 5 s —
// to tell a network that's losing packets or delivering them unevenly (a
// busy Wi-Fi with a stream coming in) from trouble on the phone itself.
//
//	voice: alice — 250 packets in 5 s, 0 lost, 0 late, longest gap 180 ms
type arrivalStats struct {
	kind, user            string
	since, prev           time.Time
	pkts, lost, late, sum int
	gap                   time.Duration
}

func newArrivalStats(kind, user string) *arrivalStats {
	return &arrivalStats{kind: kind, user: user, since: time.Now()}
}

func (a *arrivalStats) add(bytes, lost int, late bool) {
	now := time.Now()
	if !a.prev.IsZero() && now.Sub(a.prev) > a.gap {
		a.gap = now.Sub(a.prev)
	}
	a.prev = now
	a.pkts++
	a.sum += bytes
	a.lost += lost
	if late {
		a.late++
	}
	if d := now.Sub(a.since); d >= 5*time.Second {
		log.Printf("%s: %s — %d packets in 5 s (%.1f Mbit/s), %d lost, %d late, longest gap %d ms",
			a.kind, a.user, a.pkts, float64(a.sum)*8/d.Seconds()/1e6, a.lost, a.late, a.gap.Milliseconds())
		*a = arrivalStats{kind: a.kind, user: a.user, since: now, prev: now}
	}
}

func (s *voiceSession) drain(track *webrtc.TrackRemote) {
	buf := make([]byte, 1600)
	for {
		select {
		case <-s.stopped:
			return
		default:
		}
		if _, _, err := track.Read(buf); err != nil {
			return
		}
	}
}

// ── Moderating someone in a call (the desktop's moderation.go) ────────────
// The server checks your permissions and that you outrank them.

// ServerMuteMember server-mutes (or unmutes) someone: nobody hears them
// until it's lifted. Needs Mute Members.
func (c *Client) ServerMuteMember(user string, muted bool) error {
	return c.writeJSON(map[string]interface{}{"type": "voice_server_mute", "target": user, "muted": muted})
}

// ServerDeafenMember server-deafens (or undeafens) someone: they hear no
// one until it's lifted. Needs Deafen Members.
func (c *Client) ServerDeafenMember(user string, deafened bool) error {
	return c.writeJSON(map[string]interface{}{"type": "voice_server_deafen", "target": user, "deafened": deafened})
}

// MoveMember moves someone in a call to another voice channel, or
// disconnects them from voice (boardID ""). Needs Move Members.
func (c *Client) MoveMember(user, boardID string) error {
	return c.writeJSON(map[string]interface{}{"type": "voice_move", "target": user, "board_id": boardID})
}
