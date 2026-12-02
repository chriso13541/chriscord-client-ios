package chriscord

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/gorilla/websocket"
	"github.com/pion/webrtc/v3"
	"github.com/pion/webrtc/v3/pkg/media"
)

// A pretend server's call side, enough to check the phone's: it answers
// the offer, swaps ICE candidates, sends "bob"'s voice on a track called
// audio-bob, and keeps what the phone sends.
type fakeVoiceServer struct {
	t     *testing.T
	pc    *webrtc.PeerConnection
	bob   *webrtc.TrackLocalStaticSample
	mu    sync.Mutex
	conn  *websocket.Conn
	wmu   sync.Mutex
	heard [][]byte // the phone's packets, still sealed
	asked []string // voice_watch / voice_keyframe messages, as "type:target"
	ready chan struct{}
}

func (s *fakeVoiceServer) send(v interface{}) {
	s.wmu.Lock()
	defer s.wmu.Unlock()
	_ = s.conn.WriteJSON(v)
}

func (s *fakeVoiceServer) serve(w http.ResponseWriter, r *http.Request) {
	conn, err := (&websocket.Upgrader{}).Upgrade(w, r, nil)
	if err != nil {
		return
	}
	s.conn = conn
	for {
		var m map[string]interface{}
		if err := conn.ReadJSON(&m); err != nil {
			return
		}
		switch m["type"] {
		case "voice_watch", "voice_keyframe":
			s.mu.Lock()
			s.asked = append(s.asked, m["type"].(string)+":"+m["target"].(string))
			s.mu.Unlock()
		case "voice_offer":
			s.answer(m["sdp"].(string))
		case "voice_renegotiate_answer":
			if err := s.pc.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeAnswer, SDP: m["sdp"].(string)}); err != nil {
				s.t.Error(err)
			}
		case "voice_ice":
			c := webrtc.ICECandidateInit{Candidate: m["candidate"].(string)}
			if mid, ok := m["sdp_mid"].(string); ok {
				c.SDPMid = &mid
			}
			if idx, ok := m["sdp_mline_index"].(float64); ok {
				i := uint16(idx)
				c.SDPMLineIndex = &i
			}
			_ = s.pc.AddICECandidate(c)
		}
	}
}

func (s *fakeVoiceServer) answer(sdp string) {
	pc, err := webrtc.NewPeerConnection(webrtc.Configuration{})
	if err != nil {
		s.t.Error(err)
		return
	}
	s.pc = pc
	pc.OnTrack(func(tr *webrtc.TrackRemote, _ *webrtc.RTPReceiver) {
		for {
			p, _, err := tr.ReadRTP()
			if err != nil {
				return
			}
			s.mu.Lock()
			s.heard = append(s.heard, p.Payload)
			s.mu.Unlock()
		}
	})
	pc.OnICECandidate(func(c *webrtc.ICECandidate) {
		if c == nil {
			return
		}
		j := c.ToJSON()
		s.send(map[string]interface{}{"type": "voice_ice", "board_id": "voice1",
			"candidate": j.Candidate, "sdp_mid": j.SDPMid, "sdp_mline_index": j.SDPMLineIndex})
	})
	pc.OnConnectionStateChange(func(st webrtc.PeerConnectionState) {
		if st == webrtc.PeerConnectionStateConnected {
			close(s.ready)
		}
	})
	if err := pc.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeOffer, SDP: sdp}); err != nil {
		s.t.Error(err)
		return
	}
	// Bob's voice goes on one of the phone's receive-only sections.
	s.bob, _ = webrtc.NewTrackLocalStaticSample(webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeOpus, ClockRate: 48000, Channels: 2}, "audio-bob", "bob")
	if _, err := pc.AddTrack(s.bob); err != nil {
		s.t.Error(err)
		return
	}
	ans, _ := pc.CreateAnswer(nil)
	_ = pc.SetLocalDescription(ans)
	s.send(map[string]interface{}{"type": "voice_answer", "board_id": "voice1", "sdp": ans.SDP})
}

type streamSinkFunc struct {
	frame func(user string, frame []byte, key bool, capMs float64)
	audio func(user string, opus []byte, lost int, capMs float64)
}

func (f streamSinkFunc) OnStreamFrame(u string, b []byte, k bool, c float64) { f.frame(u, b, k, c) }
func (f streamSinkFunc) OnStreamAudio(u string, b []byte, l int, c float64)  { f.audio(u, b, l, c) }

type sinkFunc func(user string, opus []byte, lost int)

func (f sinkFunc) OnVoiceAudio(user string, opus []byte, lost int) { f(user, opus, lost) }

// The phone's whole call path against a pretend server: offer, answer and
// ICE both ways, its sealed voice reaching the server, and bob's sealed
// voice reaching the sink opened.
func TestVoiceLoopback(t *testing.T) {
	srv := &fakeVoiceServer{t: t, ready: make(chan struct{})}
	hs := httptest.NewServer(http.HandlerFunc(srv.serve))
	defer hs.Close()

	c := NewClient(t.TempDir())
	_, priv, _ := ed25519.GenerateKey(rand.Reader)
	id, _ := newIdentity(priv)
	conn, _, err := websocket.DefaultDialer.Dial("ws"+strings.TrimPrefix(hs.URL, "http")+"/ws", nil)
	if err != nil {
		t.Fatal(err)
	}
	c.mu.Lock()
	c.id, c.username, c.domain, c.ws = id, "alice", hs.URL, conn
	c.mu.Unlock()
	go c.reader(conn, nil)
	defer c.Disconnect()

	var got sync.Map
	c.SetVoiceSink(sinkFunc(func(user string, opus []byte, lost int) { got.Store(user+":"+string(opus), true) }))

	if err := c.JoinVoice("voice1", `["bob"]`); err != nil {
		t.Fatal(err)
	}
	// Bob's key, as if it came through the key exchange.
	bobKey := make([]byte, 32)
	rand.Read(bobKey)
	bobAEAD, _ := newFrameAEAD(bobKey)
	c.callKeys.mu.Lock()
	c.callKeys.peers["bob"] = &e2eePeer{keys: []*peerKey{{kid: 7, aead: bobAEAD}}}
	c.callKeys.mu.Unlock()

	select {
	case <-srv.ready:
	case <-time.After(15 * time.Second):
		t.Fatal("the call never connected")
	}

	c.callKeys.mu.Lock()
	mine := c.callKeys.cur
	c.callKeys.mu.Unlock()
	deadline := time.Now().Add(10 * time.Second)
	for i := uint32(0); time.Now().Before(deadline); i++ {
		c.SendVoiceFrame([]byte("alice-opus"))
		_ = srv.bob.WriteSample(media.Sample{Data: sealFrameWith(bobAEAD, 7, i, kindAudio, []byte("bob-opus")), Duration: 20 * time.Millisecond})
		time.Sleep(20 * time.Millisecond)
		srv.mu.Lock()
		n := len(srv.heard)
		srv.mu.Unlock()
		_, heardBob := got.Load("bob:bob-opus")
		if n > 3 && heardBob {
			break
		}
	}
	if _, ok := got.Load("bob:bob-opus"); !ok {
		t.Fatal("bob's voice never reached the sink")
	}
	srv.mu.Lock()
	defer srv.mu.Unlock()
	if len(srv.heard) == 0 {
		t.Fatal("the server never heard the phone")
	}
	sealed, kid, _, err := frameHeader(kindAudio, srv.heard[0])
	if err != nil || kid != byte(mine.kid) {
		t.Fatalf("the phone's packet isn't sealed: %v", err)
	}
	plain, err := openSealed(mine.aead, kindAudio, sealed)
	if err != nil || string(plain) != "alice-opus" {
		t.Fatalf("the phone's packet didn't open: %q %v", plain, err)
	}

	srv.mu.Unlock()

	// Someone else joins: the server renegotiates the same connection with
	// their voice added, and nothing already flowing is disturbed.
	carol, _ := webrtc.NewTrackLocalStaticSample(webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeOpus, ClockRate: 48000, Channels: 2}, "audio-carol", "carol")
	if _, err := srv.pc.AddTrack(carol); err != nil {
		t.Fatal(err)
	}
	offer, _ := srv.pc.CreateOffer(nil)
	_ = srv.pc.SetLocalDescription(offer)
	srv.send(map[string]interface{}{"type": "voice_renegotiate", "board_id": "voice1", "sdp": offer.SDP})
	carolAEAD, _ := newFrameAEAD(bobKey) // any key will do
	c.callKeys.mu.Lock()
	c.callKeys.peers["carol"] = &e2eePeer{keys: []*peerKey{{kid: 2, aead: carolAEAD}}}
	c.callKeys.mu.Unlock()
	deadline = time.Now().Add(10 * time.Second)
	for i := uint32(0); time.Now().Before(deadline); i++ {
		_ = carol.WriteSample(media.Sample{Data: sealFrameWith(carolAEAD, 2, i, kindAudio, []byte("carol-opus")), Duration: 20 * time.Millisecond})
		_ = srv.bob.WriteSample(media.Sample{Data: sealFrameWith(bobAEAD, 7, 1000+i, kindAudio, []byte("bob-again")), Duration: 20 * time.Millisecond})
		time.Sleep(20 * time.Millisecond)
		_, a := got.Load("carol:carol-opus")
		_, b := got.Load("bob:bob-again")
		if a && b {
			break
		}
	}
	if _, ok := got.Load("carol:carol-opus"); !ok {
		t.Fatal("carol, added by renegotiating, was never heard")
	}
	if _, ok := got.Load("bob:bob-again"); !ok {
		t.Fatal("bob stopped being heard after the renegotiation")
	}

	// Bob shares his screen and the phone watches: the server adds the
	// picture and its sound, the phone gets whole, opened frames with their
	// capture times.
	var frames, sounds sync.Map
	c.SetStreamSink(streamSinkFunc{
		frame: func(u string, b []byte, key bool, capMs float64) {
			frames.Store(u+":"+string(b), [2]float64{map[bool]float64{true: 1}[key], capMs})
		},
		audio: func(u string, b []byte, lost int, capMs float64) { sounds.Store(u+":"+string(b), capMs) },
	})
	if err := c.WatchScreen("bob", true, 720, 30); err != nil {
		t.Fatal(err)
	}
	screen, _ := webrtc.NewTrackLocalStaticSample(webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeH264, ClockRate: 90000,
		SDPFmtpLine: "level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f"}, "screen-bob", "bob-screen")
	screenSound, _ := webrtc.NewTrackLocalStaticSample(webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeOpus, ClockRate: 48000, Channels: 2}, "screenaudio-bob", "bob-screen")
	// On sections of their own (as a server adds them for a viewer).
	for _, tr := range []webrtc.TrackLocal{screen, screenSound} {
		if _, err := srv.pc.AddTransceiverFromTrack(tr, webrtc.RTPTransceiverInit{Direction: webrtc.RTPTransceiverDirectionSendonly}); err != nil {
			t.Fatal(err)
		}
	}
	offer, _ = srv.pc.CreateOffer(nil)
	_ = srv.pc.SetLocalDescription(offer)
	srv.send(map[string]interface{}{"type": "voice_renegotiate", "board_id": "voice1", "sdp": offer.SDP})
	// A keyframe as an encoder makes one: SPS, PPS, then an IDR slice
	// (big enough to need several packets).
	idr := append([]byte{0, 0, 0, 1, 0x67, 0x42, 0xe0, 0x1f, 0, 0, 0, 1, 0x68, 0xce, 0x3c, 0x80, 0, 0, 0, 1, 0x65}, make([]byte, 5000)...)
	for i := range idr[21:] {
		idr[21+i] = byte(i%250 + 1)
	}
	deadline = time.Now().Add(10 * time.Second)
	for i := uint32(0); time.Now().Before(deadline); i++ {
		_ = screen.WriteSample(media.Sample{Data: sealFrameWith(bobAEAD, 7, 5000+i, kindH264, idr), Duration: 33 * time.Millisecond})
		_ = screenSound.WriteSample(media.Sample{Data: sealFrameWith(bobAEAD, 7, 9000+i, kindAudio, []byte("bob-screen-sound")), Duration: 20 * time.Millisecond})
		time.Sleep(30 * time.Millisecond)
		_, a := frames.Load("bob:" + string(idr))
		_, b := sounds.Load("bob:bob-screen-sound")
		if a && b {
			break
		}
	}
	got1, ok := frames.Load("bob:" + string(idr))
	if !ok {
		t.Fatal("bob's screen never reached the phone whole")
	}
	if got1.([2]float64)[0] != 1 {
		t.Fatal("bob's keyframe wasn't seen as one")
	}
	if _, ok := sounds.Load("bob:bob-screen-sound"); !ok {
		t.Fatal("bob's screen's sound never reached the phone")
	}
	srv.mu.Lock()
	if !strings.Contains(strings.Join(srv.asked, ","), "voice_watch:bob") || !strings.Contains(strings.Join(srv.asked, ","), "voice_keyframe:bob") {
		t.Fatalf("the server wasn't asked to forward bob's screen (and for a keyframe): %v", srv.asked)
	}

	// Leaving says so to the server.
	c.LeaveVoice()
	if c.VoiceBoard() != "" {
		t.Fatal("still in the call after leaving")
	}
	b, _ := json.Marshal(c.callKeys.snapshot())
	if strings.Contains(string(b), `"active":true`) {
		t.Fatal("the call's keys outlived the call")
	}
}
