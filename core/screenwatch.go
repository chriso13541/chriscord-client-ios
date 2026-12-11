package chriscord

// screenwatch.go — watching someone's screen share in a call (the phone
// doesn't share its own yet). The desktop's video.go and avsync.go, the
// receiving half:
//
//   - Asking to watch (voice_watch) makes the server forward that share's
//     picture ("screen-<user>", H.264) and its sound ("screenaudio-<user>",
//     stereo Opus) to this phone, on sections it adds by renegotiating.
//   - The picture's packets are put back into whole frames (videoframes.go),
//     opened (end-to-end encrypted, voice_crypto.go) and handed to Swift as
//     Annex B access units, from a keyframe: one is asked for when the
//     picture starts and whenever a frame was lost.
//   - Both come with the moment they were captured, on the sharer's clock
//     (their RTP timestamps), so Swift can hold the sound back to match the
//     picture, as the desktop does.

import (
	"errors"
	"log"
	"strings"
	"sync"
	"time"

	"github.com/pion/rtp"
	"github.com/pion/rtp/codecs"
	"github.com/pion/webrtc/v3"
)

// StreamSink receives the screen shares this phone is watching. Swift
// implements it. Called on background goroutines (one per stream).
type StreamSink interface {
	// One whole H.264 frame (Annex B) from user's screen. key: a decoder can
	// start from it. capMs: when it was captured, on the sharer's clock (ms).
	OnStreamFrame(user string, frame []byte, key bool, capMs float64)
	// One stereo Opus packet of user's screen's sound; lost packets just
	// before it went missing; capMs as above.
	OnStreamAudio(user string, opus []byte, lost int, capMs float64)
}

// SetStreamSink sets where watched screen shares go.
func (c *Client) SetStreamSink(s StreamSink) {
	c.mu.Lock()
	c.streamSink = s
	c.mu.Unlock()
}

func (c *Client) currentStreamSink() StreamSink {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.streamSink
}

// WatchScreen starts (or stops) watching user's screen share. height and
// fps are the most this phone wants (0, 0: as it's shared); the server
// asks the sharer for a smaller version when someone wants one.
func (c *Client) WatchScreen(user string, watch bool, height, fps int) error {
	board := c.VoiceBoard()
	if board == "" {
		return errors.New("not in a call")
	}
	msg := map[string]interface{}{"type": "voice_watch", "board_id": board, "target": user, "watch": watch}
	if watch && height > 0 && fps > 0 {
		msg["height"], msg["fps"] = height, fps
	}
	if err := c.writeVoiceJSON(msg); err != nil {
		return err
	}
	if watch {
		go c.RequestScreenKeyframe(user) // the picture can only start from one
	}
	return nil
}

// RequestScreenKeyframe asks user's screen share for a fresh keyframe (the
// picture broke, or is just starting).
func (c *Client) RequestScreenKeyframe(user string) error {
	board := c.VoiceBoard()
	if board == "" {
		return errors.New("not in a call")
	}
	return c.writeVoiceJSON(map[string]interface{}{"type": "voice_keyframe", "board_id": board, "target": user, "kind": "screen"})
}

// readScreen puts someone's screen share back into frames and hands them
// to Swift (the desktop's handleRemoteVideo, for screens).
func (s *voiceSession) readScreen(track *webrtc.TrackRemote, user string) {
	if !strings.EqualFold(track.Codec().MimeType, webrtc.MimeTypeH264) {
		log.Printf("screen: %s's share is %s, which the phone can't show", user, track.Codec().MimeType)
		s.drain(track)
		return
	}
	log.Printf("screen: receiving %s's share", user)
	askKey := func() { go s.c.RequestScreenKeyframe(user) }
	askKey()

	packets := make(chan *rtp.Packet, 512)
	go func() {
		defer close(packets)
		st := newArrivalStats("screen", user)
		var have bool
		var last uint16
		for {
			p, _, err := track.ReadRTP()
			if err != nil {
				return
			}
			lost := 0
			if d := int16(p.SequenceNumber - last); have && d > 1 && d < 1000 {
				lost = int(d) - 1
			}
			if d := int16(p.SequenceNumber - last); !have || d > 0 {
				have, last = true, p.SequenceNumber
			}
			st.add(len(p.Payload), lost, false)
			select {
			case packets <- p:
			case <-s.stopped:
				return
			}
		}
	}()
	asm := newFrameAssembler(func() rtp.Depacketizer { return &codecs.H264Packet{} })
	var unwrap tsUnwrap
	var once sync.Once
	waitKey := true
	keyAsked := time.Now()
	timer := time.NewTimer(time.Hour)
	defer timer.Stop()
	for {
		var tick <-chan time.Time
		now := time.Now()
		wait := asm.wait(now)
		if asm.stuck(now) > 0 && (wait == 0 || wait > 200*time.Millisecond) {
			wait = 200 * time.Millisecond
		}
		if wait > 0 {
			if !timer.Stop() {
				select {
				case <-timer.C:
				default:
				}
			}
			timer.Reset(wait)
			tick = timer.C
		}
		select {
		case <-s.stopped:
			return
		case p, ok := <-packets:
			if !ok {
				return
			}
			asm.push(p, time.Now())
		more:
			for {
				select {
				case p, ok := <-packets:
					if !ok {
						break more
					}
					asm.push(p, time.Now())
				default:
					break more
				}
			}
		case <-tick:
		}
		now = time.Now()
		// A frame that never finished on a still screen: ask for a fresh one.
		if asm.stuck(now) > 500*time.Millisecond && time.Since(keyAsked) > time.Second {
			keyAsked, waitKey = now, true
			askKey()
		}
		for {
			data, ts, dropped, ok := asm.pop(now)
			if !ok {
				break
			}
			if dropped {
				if !waitKey || time.Since(keyAsked) > time.Second {
					keyAsked = time.Now()
					askKey()
				}
				waitKey = true
			}
			if len(data) == 0 {
				continue
			}
			frame, ok := s.c.callKeys.open(user, kindH264, data)
			if !ok || len(frame) == 0 {
				continue
			}
			key := h264HasKeyframe(frame)
			if waitKey {
				if !key {
					if time.Since(keyAsked) > time.Second {
						keyAsked = time.Now()
						askKey()
					}
					continue
				}
				waitKey = false
			}
			once.Do(func() { log.Printf("screen: first frame from %s", user) })
			if sink := s.c.currentStreamSink(); sink != nil {
				sink.OnStreamFrame(user, frame, key, unwrap.ms(ts, 90000))
			}
		}
	}
}

// readScreenAudio: a screen share's sound (stereo Opus, stamped on the
// sharer's clock).
func (s *voiceSession) readScreenAudio(track *webrtc.TrackRemote, user string) {
	var have bool
	var last uint16
	var unwrap tsUnwrap
	st := newArrivalStats("screen sound", user)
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
		lost := 0
		if have {
			d := int16(pkt.SequenceNumber - last)
			switch {
			case d <= 0 && d > -100:
				st.add(len(pkt.Payload), 0, true)
				continue
			case d <= 0 || d > 100:
			default:
				lost = int(d) - 1
			}
		}
		st.add(len(pkt.Payload), lost, false)
		have, last = true, pkt.SequenceNumber
		capMs := unwrap.ms(pkt.Timestamp, 48000)
		payload, ok := s.c.callKeys.open(user, kindAudio, pkt.Payload)
		if !ok {
			continue
		}
		if sink := s.c.currentStreamSink(); sink != nil {
			sink.OnStreamAudio(user, payload, lost, capMs)
		}
	}
}

// tsUnwrap turns wrapping 32-bit RTP timestamps into milliseconds that keep
// counting up (the desktop's, avsync.go).
type tsUnwrap struct {
	have   bool
	last   uint32
	cycles int64
}

func (u *tsUnwrap) ms(ts uint32, clockRate float64) float64 {
	if u.have {
		if ts < u.last && u.last-ts > 1<<31 {
			u.cycles++
		} else if ts > u.last && ts-u.last > 1<<31 && u.cycles > 0 {
			u.cycles--
		}
	}
	u.have, u.last = true, ts
	return float64(u.cycles<<32+int64(ts)) * 1000 / clockRate
}
