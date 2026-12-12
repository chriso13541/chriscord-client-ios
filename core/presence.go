package chriscord

// presence.go — reading everyone's encrypted status, like the desktop's
// presence.go. Each device sends its status (online / away / invisible,
// the game it's playing, a custom status) sealed with the server-wide
// "@presence" key, so the server can't read it. The phone opens them,
// merges each person's devices into one, and shows the member list with
// them: away shown, invisible people left out, games and custom statuses
// added.
//
// The phone sends its own too (publishPresence): online, on a phone ("m"),
// and whether it's in a call — about once a minute while connected, so
// the server sees the same as from a desktop. Apps show someone who's only
// here on their phone with a phone instead of a dot.

import (
	"encoding/json"
	"math/rand"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode"
)

const (
	presenceKeyID = "@presence"
	// Someone who's just connected is held back this long, until their
	// status arrives, so an invisible person doesn't flash up as online.
	presenceNewGrace = 3 * time.Second
	// How often this phone sends its status, and the size every one is
	// padded to before sealing (the desktop's presence.go: all the same
	// size, whatever's in them).
	presenceEvery = 60 * time.Second
	presencePadTo = 2800
)

// presencePlain is what's inside a status blob (the desktop's presence.go).
type presencePlain struct {
	S string `json:"s"`           // "online" | "idle" | "invisible"
	G string `json:"g,omitempty"` // game
	T string `json:"t,omitempty"` // playing since (RFC 3339)
	C string `json:"c,omitempty"` // custom status text
	E string `json:"e,omitempty"` // custom status emoji
	K string `json:"k,omitempty"` // when the custom status was set
	V bool   `json:"v,omitempty"` // this device is in a call
	W string `json:"w,omitempty"` // the window it's sharing in the call
	M bool   `json:"m,omitempty"` // this device is a phone
	P string `json:"p,omitempty"` // padding
}

type devicePresence struct {
	status, game, since, custom, emoji, customAt, window string
	inCall, mobile                                       bool
}

type peerPresence struct {
	status, game, since, custom, emoji, window string
	mobile                                     bool // phone app open, not in a call
}

type presenceState struct {
	mu        sync.Mutex
	peers     map[string]map[string]devicePresence // user → device → opened status
	blobs     map[string]map[string]string         // user → device → latest blob
	firstSeen map[string]time.Time
	last      *serverMsg // the last "users" message, shown again with statuses
	encrypted bool       // this server sends encrypted statuses
	jobs      chan func()
	gen       int // bumped on reconnect, so old jobs know they're stale
}

// presenceReset: a new connection.
func (c *Client) presenceReset() {
	p := &c.pres
	p.mu.Lock()
	defer p.mu.Unlock()
	p.peers = map[string]map[string]devicePresence{}
	p.blobs = map[string]map[string]string{}
	p.firstSeen = map[string]time.Time{}
	p.last = nil
	p.encrypted = false
	p.gen++
	go c.presenceLoop(p.gen) // this phone's own status, for this connection
	if p.jobs == nil {
		p.jobs = make(chan func(), 256)
		go func(jobs chan func()) {
			for job := range jobs {
				job()
			}
		}(p.jobs)
	}
}

// presenceJob runs f off the websocket reader (opening a blob can fetch the
// key), one at a time.
func (c *Client) presenceJob(f func()) {
	c.pres.mu.Lock()
	jobs := c.pres.jobs
	c.pres.mu.Unlock()
	if jobs == nil {
		return
	}
	select {
	case jobs <- f:
	default: // backed up: the next regular status replaces it anyway
	}
}

// presenceUsers handles a "users" message.
func (c *Client) presenceUsers(m serverMsg) {
	if m.PresenceDevices == nil && m.PresenceBlobs == nil {
		// A server from before encrypted statuses: what it says, as it says it.
		c.pres.mu.Lock()
		c.pres.encrypted = false
		c.pres.mu.Unlock()
		c.emit("users", usersPayload(m, m.Online, m.Presence, m.Activities, nil))
		return
	}
	c.presenceJob(func() {
		now := time.Now()
		p := &c.pres
		p.mu.Lock()
		p.encrypted = true
		online := map[string]bool{}
		for _, u := range m.Online {
			online[u] = true
			if _, ok := p.firstSeen[u]; !ok {
				p.firstSeen[u] = now
			}
		}
		for u := range p.firstSeen {
			if !online[u] {
				delete(p.firstSeen, u)
				delete(p.peers, u)
				delete(p.blobs, u)
			}
		}
		mm := m
		p.last = &mm
		devices := m.PresenceDevices
		if devices == nil { // a server from before devices: one each
			devices = map[string]map[string]string{}
			for u, b := range m.PresenceBlobs {
				devices[u] = map[string]string{"": b}
			}
		}
		for u, have := range p.peers {
			for d := range have {
				if _, ok := devices[u][d]; !ok {
					delete(have, d)
					delete(p.blobs[u], d)
				}
			}
		}
		p.mu.Unlock()
		for u, ds := range devices {
			for d, blob := range ds {
				c.openPresence(u, d, blob)
			}
		}
		c.emitUsers()
	})
}

// presenceBlob: someone's new status, from one of their devices.
func (c *Client) presenceBlob(user string, conn uint64, blob string) {
	device := strconv.FormatUint(conn, 10)
	c.presenceJob(func() {
		if c.openPresence(user, device, blob) {
			c.emitUsers()
		}
	})
}

// presenceGone: one of someone's devices disconnected (they're still on another).
func (c *Client) presenceGone(user string, conn uint64) {
	device := strconv.FormatUint(conn, 10)
	c.presenceJob(func() {
		c.pres.mu.Lock()
		delete(c.pres.peers[user], device)
		delete(c.pres.blobs[user], device)
		c.pres.mu.Unlock()
		c.emitUsers()
	})
}

// presenceKeysArrived: keys moved; open any statuses still waiting on one.
func (c *Client) presenceKeysArrived() {
	c.presenceJob(func() {
		c.pres.mu.Lock()
		type w struct{ user, device, blob string }
		var waiting []w
		for u, ds := range c.pres.blobs {
			for d, b := range ds {
				if _, ok := c.pres.peers[u][d]; !ok {
					waiting = append(waiting, w{u, d, b})
				}
			}
		}
		c.pres.mu.Unlock()
		opened := false
		for _, x := range waiting {
			opened = c.openPresence(x.user, x.device, x.blob) || opened
		}
		if opened {
			c.emitUsers()
		}
	})
}

// openPresence opens one blob; false if it couldn't be (no key yet, or
// it isn't really theirs), leaving what was known.
func (c *Client) openPresence(user, device, blob string) bool {
	p := &c.pres
	p.mu.Lock()
	if p.blobs != nil {
		if p.blobs[user] == nil {
			p.blobs[user] = map[string]string{}
		}
		p.blobs[user][device] = blob
	}
	p.mu.Unlock()
	text, state, _ := c.e2.openContent(presenceKeyID, user, "", blob)
	if state != "ok" {
		return false
	}
	var pp presencePlain
	if json.Unmarshal([]byte(text), &pp) != nil {
		return false
	}
	switch pp.S {
	case "online", "idle", "invisible":
	default:
		pp.S = "online"
	}
	p.mu.Lock()
	if p.peers != nil {
		if p.peers[user] == nil {
			p.peers[user] = map[string]devicePresence{}
		}
		p.peers[user][device] = devicePresence{status: pp.S, game: cleanName(pp.G), since: pp.T,
			custom: cleanName(pp.C), emoji: cleanEmoji(pp.E), customAt: pp.K, inCall: pp.V, window: cleanName(pp.W), mobile: pp.M}
	}
	p.mu.Unlock()
	return true
}

// mergeDevices makes one status out of someone's devices (the desktop's
// rules): the game from the device playing one (preferring one in a call,
// then the one that started first); the newest custom status; invisible
// on any device hides them, else online if any device is, else away.
func mergeDevices(devs map[string]devicePresence) (peerPresence, bool) {
	if len(devs) == 0 {
		return peerPresence{}, false
	}
	var out peerPresence
	anyOnline, anyInvisible := false, false
	var best, newestCustom *devicePresence
	bestKey := ""
	score := func(d *devicePresence) int {
		n := 0
		if d.game != "" {
			n += 2
		}
		if d.inCall {
			n++
		}
		return n
	}
	for k := range devs {
		d := devs[k]
		switch d.status {
		case "invisible":
			anyInvisible = true
		case "online":
			anyOnline = true
		}
		if best == nil || score(&d) > score(best) ||
			(score(&d) == score(best) && (d.since < best.since || (d.since == best.since && k < bestKey))) {
			dd := d
			best, bestKey = &dd, k
		}
		if d.window != "" {
			out.window = d.window
		}
		if d.custom != "" || d.emoji != "" {
			if newestCustom == nil || d.customAt > newestCustom.customAt {
				dd := d
				newestCustom = &dd
			}
		}
	}
	switch {
	case anyInvisible:
		out.status = "invisible"
	case anyOnline:
		out.status = "online"
	default:
		out.status = "idle"
	}
	// Shown as a phone while their phone app is open (one of the devices
	// that makes their status is a phone), unless one of their devices is
	// in a call: then the dot, like anyone at a computer. A call on another
	// server doesn't count (that server's data stays there); the member
	// list also checks who's in this server's voice channels, which shows
	// a call the moment it starts.
	phone, call := false, false
	for _, d := range devs {
		if d.inCall {
			call = true
		}
		if d.mobile && d.status == out.status {
			phone = true
		}
	}
	out.mobile = phone && !call
	out.game, out.since = best.game, best.since
	if newestCustom != nil {
		out.custom, out.emoji = newestCustom.custom, newestCustom.emoji
	}
	return out, true
}

// emitUsers sends the member list with the opened statuses.
func (c *Client) emitUsers() {
	p := &c.pres
	p.mu.Lock()
	m := p.last
	if m == nil {
		p.mu.Unlock()
		return
	}
	gen := p.gen
	me := c.Username()
	var online []string
	statuses := map[string]string{}
	activities := map[string]json.RawMessage{}
	custom := map[string]map[string]string{}
	mobile := []string{}
	waiting := false
	for _, u := range m.Online {
		pp, known := mergeDevices(p.peers[u])
		if !known {
			if u != me && time.Since(p.firstSeen[u]) < presenceNewGrace {
				waiting = true
				continue
			}
			// No status from them (an app that doesn't send one, like this
			// phone, or one whose blob won't open): what the server says.
			online = append(online, u)
			if st, ok := m.Presence[u]; ok {
				statuses[u] = st
			}
			if act, ok := m.Activities[u]; ok {
				activities[u] = act
			}
			continue
		}
		if pp.status == "invisible" {
			continue
		}
		online = append(online, u)
		statuses[u] = pp.status
		if pp.mobile {
			mobile = append(mobile, u)
		}
		if pp.game != "" {
			b, _ := json.Marshal(map[string]string{"name": pp.game, "since": pp.since})
			activities[u] = b
		}
		if pp.custom != "" || pp.emoji != "" {
			custom[u] = map[string]string{"text": pp.custom, "emoji": pp.emoji}
		}
	}
	p.mu.Unlock()
	payload := usersPayload(*m, online, statuses, activities, custom)
	payload["mobile"] = mobile
	c.emit("users", payload)
	if waiting {
		time.AfterFunc(presenceNewGrace, func() {
			c.presenceJob(func() {
				c.pres.mu.Lock()
				same := c.pres.gen == gen
				c.pres.mu.Unlock()
				if same {
					c.emitUsers()
				}
			})
		})
	}
}

// usersPayload is the "users" event for the app.
func usersPayload(m serverMsg, online []string, statuses map[string]string,
	activities map[string]json.RawMessage, custom map[string]map[string]string) map[string]interface{} {
	bots := make([]string, 0, len(m.Bots))
	for u := range m.Bots {
		bots = append(bots, u)
	}
	if online == nil {
		online = []string{}
	}
	return map[string]interface{}{
		"online": online, "all": m.All, "statuses": statuses, "owner": m.Owner,
		"nicknames": m.Nicknames, "global_nicknames": m.GlobalNicknames, "bots": bots,
		"activities": activities, "custom": custom,
	}
}

// cleanName: a game, custom status or window title, made safe to show
// (no control characters, at most 128 characters).
func cleanName(s string) string {
	var b strings.Builder
	n := 0
	for _, r := range strings.TrimSpace(s) {
		if unicode.IsControl(r) {
			continue
		}
		if n == 128 {
			break
		}
		b.WriteRune(r)
		n++
	}
	return strings.TrimSpace(b.String())
}

// cleanEmoji: a custom status's emoji (one emoji, or c:<id> for a server's).
func cleanEmoji(e string) string {
	e = strings.TrimSpace(e)
	if len(e) > 64 {
		return ""
	}
	for _, r := range e {
		if unicode.IsControl(r) || unicode.IsSpace(r) {
			return ""
		}
	}
	return e
}

// ── This phone's own status ───────────────────────────────────────────────

// presenceLoop sends this phone's status for one connection (gen): soon
// after it opens, then about once a minute, until the next connection.
func (c *Client) presenceLoop(gen int) {
	stale := func() bool {
		c.pres.mu.Lock()
		defer c.pres.mu.Unlock()
		return c.pres.gen != gen
	}
	time.Sleep(2 * time.Second) // the member list (which says the server takes sealed statuses) comes first
	for !stale() {
		c.publishPresence()
		// A little random, so it doesn't line up with anyone else's.
		time.Sleep(presenceEvery + time.Duration(rand.Intn(5000))*time.Millisecond)
	}
}

// publishPresence sends this phone's status, sealed with the server-wide
// "@presence" key like the desktop's: online, on a phone, and whether it's
// in a call here (not a call on another server — calllink.go: that one
// hears nothing about it). Only to servers that take sealed statuses.
func (c *Client) publishPresence() {
	c.pres.mu.Lock()
	enc := c.pres.encrypted
	c.pres.mu.Unlock()
	if !enc || !c.IsConnected() {
		return
	}
	p := presencePlain{S: "online", M: true}
	if !c.hasLink() && c.VoiceBoard() != "" {
		p.V = true
	}
	data := presenceJSON(p)
	// Padded so the sealed message is always the same size (measured as
	// it'll be sealed: inside the message with your name).
	outer, _ := json.Marshal(textPlain{U: c.Username(), T: string(data)})
	if n := presencePadTo - len(outer); n > 0 {
		p.P = strings.Repeat(" ", n)
		data = presenceJSON(p)
	}
	blob, err := c.e2.sealPresence(string(data))
	if err != nil || blob == "" {
		return // no key yet: the next one tries again
	}
	_ = c.writeJSON(map[string]interface{}{"type": "presence", "blob": blob})
}

// presenceJSON: the status as JSON, without HTML escaping (so the size is
// predictable).
func presenceJSON(p presencePlain) []byte {
	var b strings.Builder
	enc := json.NewEncoder(&b)
	enc.SetEscapeHTML(false)
	_ = enc.Encode(p)
	return []byte(strings.TrimRight(b.String(), "\n"))
}
