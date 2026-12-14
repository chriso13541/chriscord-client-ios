package chriscord

// calllink.go — staying in a call on one server while looking at another.
//
// The app has at most two server connections:
//
//   - ws: the server on screen (Connect, Resume, LeaveServer), and
//   - link: the server your call is on, only while that's a different one.
//
// A call is always joined on the server on screen. Opening another server
// then doesn't close that connection: it becomes the link and carries the
// call (its signalling, its key exchange and its signed member list) while
// ws goes to the new server. Opening the call's server again takes the link
// back as ws, with no new sign-in, and hanging up closes the link. So the
// app has nothing open, one server, or one server plus the call's — never
// more than two. Opening a third server while away from the call just
// replaces ws.
//
// While there's a link, the server on screen's voice messages are only for
// showing who's in its voice channels: its call signalling (answers, ICE,
// key exchange, moves) is about calls this phone isn't in, so it's dropped.
// Voice events for Swift say which connection they came from ("away": true
// for the link) and which server ("domain").

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/url"
	"strings"
	"sync/atomic"
	"time"

	"github.com/gorilla/websocket"
)

// callLink is the call's server while the app shows another one.
type callLink struct {
	domain   string
	token    string
	username string
	ws       *websocket.Conn
	// The call's server's signed member list: who may be given the call's
	// keys. A copy of the one the app had when it moved away, kept up to
	// date over the link.
	roster *rosterClient
	// The link's last sign of life (unix ns), for the network-change check.
	seen atomic.Int64

	// What the server said while it was off screen, played again when it's
	// back on screen (takeBackLink): its member list and the statuses that
	// changed after it, and who's in which call. Guarded by Client.mu.
	users      []byte
	presence   [][]byte
	voiceState []byte
}

// Most status changes kept while away (the member list after them is resent).
const maxKeptPresence = 500

// shownState is the same three things for the server on screen, kept as
// its messages arrive (noteShown). A server sends its member list and
// voice channels when the connection opens, then only what changes — so a
// link that started empty and heard nothing while away (nobody came or
// went) had nothing to show on the way back: an empty member list and
// empty voice channels, your own call included. Guarded by Client.mu.
type shownState struct {
	users      []byte
	presence   [][]byte
	voiceState []byte
}

// messageType: a server message's "type", without decoding the rest.
func messageType(raw []byte) string {
	var head struct {
		Type string `json:"type"`
	}
	if json.Unmarshal(raw, &head) != nil {
		return ""
	}
	return head.Type
}

// noteShown keeps a message from the server on screen if it's one to show
// again later (see shownState).
func (c *Client) noteShown(raw []byte) {
	t := messageType(raw)
	if t != "users" && t != "presence" && t != "presence_gone" && t != "voice_state" {
		return
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	keep(&c.shown, t, raw)
}

// keep records one message in s (the caller holds Client.mu).
func keep(s *shownState, t string, raw []byte) {
	switch t {
	case "users":
		s.users, s.presence = raw, nil // the full list: what came before it is in it
	case "presence", "presence_gone":
		if len(s.presence) < maxKeptPresence {
			s.presence = append(s.presence, raw)
		}
	case "voice_state":
		s.voiceState = raw
	}
}

// How long to keep trying to get the link back after it drops.
var linkRetryWaits = []time.Duration{500 * time.Millisecond, time.Second, 2 * time.Second, 4 * time.Second, 8 * time.Second}

// ── Where the call is ─────────────────────────────────────────────────────

// hasLink: the call is on the link (a different server than the one on screen).
func (c *Client) hasLink() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.link != nil
}

// linkFor: the link, if conn is its connection.
func (c *Client) linkFor(conn *websocket.Conn) *callLink {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.link != nil && c.link.ws == conn {
		return c.link
	}
	return nil
}

// sameServer: a and b are the same server, however they're written.
func sameServer(a, b string) bool {
	return a != "" && b != "" && serverKeyOf(a) == serverKeyOf(b)
}

// callRoster: the signed member list that decides who gets the call's keys
// — the call's server's, wherever the app is looking.
func (c *Client) callRoster() *rosterClient {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.link != nil {
		return c.link.roster
	}
	return c.roster
}

// voiceDomain: the server the call's connection goes to.
func (c *Client) voiceDomain() string {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.link != nil {
		return c.link.domain
	}
	return c.domain
}

// linkAuth: the link's address and session, if rc is its member list (its
// fetches go to the call's server, not the one on screen).
func (c *Client) linkAuth(rc *rosterClient) (domain, token string, ok bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.link != nil && c.link.roster == rc {
		return c.link.domain, c.link.token, true
	}
	return "", "", false
}

// CallDomain is the server this phone's call is on ("" if it isn't in one).
func (c *Client) CallDomain() string {
	if c.currentVoice() == nil {
		return ""
	}
	return c.voiceDomain()
}

// CallIsAway reports whether the call is on another server than the one
// on screen (its connection is the link).
func (c *Client) CallIsAway() bool { return c.hasLink() }

// writeVoiceJSON sends one of the call's messages: over the link while
// there is one, else to the server on screen.
func (c *Client) writeVoiceJSON(v interface{}) error {
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	c.mu.Lock()
	conn := c.ws
	if c.link != nil {
		conn = c.link.ws
	}
	c.mu.Unlock()
	if conn == nil {
		return errors.New("not connected")
	}
	b, _ := json.Marshal(v)
	conn.SetWriteDeadline(time.Now().Add(10 * time.Second))
	return conn.WriteMessage(websocket.TextMessage, b)
}

// ── Moving away and back ──────────────────────────────────────────────────

// detachCall keeps the connection to the server on screen open as the link,
// when this phone's call is on it and the app's about to open target (a
// different server). True if it did: ws is then empty, ready for target.
func (c *Client) detachCall(target string) bool {
	if c.currentVoice() == nil {
		return false
	}
	c.mu.Lock()
	ok := c.ws != nil && c.link == nil && !sameServer(c.domain, target)
	c.mu.Unlock()
	if !ok {
		return false
	}
	// The member list first, so there's no moment where the call's keys
	// would be checked against an empty one.
	rc := newRosterClient(c)
	rc.onChange = func() { c.callKeys.rosterChanged() }
	rc.copyFrom(c.roster)

	c.mu.Lock()
	if c.ws == nil || c.link != nil { // changed meanwhile
		c.mu.Unlock()
		return false
	}
	l := &callLink{domain: c.domain, token: c.token, username: c.username, ws: c.ws, roster: rc,
		// What it's shown so far: the link adds to it while away.
		users: c.shown.users, presence: c.shown.presence, voiceState: c.shown.voiceState}
	c.shown = shownState{} // the next server's own, from its first message
	l.seen.Store(c.wsSeen.Load())
	c.link = l
	// Nothing on screen until the next server's connected: requests made
	// meanwhile fail ("not connected") rather than go to the call's server.
	c.ws = nil
	c.domain, c.token, c.username, c.current = "", "", "", ""
	c.mu.Unlock()
	log.Printf("call: staying in the call on %s while another server's opened", l.domain)
	return true
}

// takeBackLink makes the link the connection to the server on screen again
// (the app opened the call's server). Whatever's on screen now is closed
// first. True if there was a link for domain.
func (c *Client) takeBackLink(id *identity, domain string) bool {
	c.mu.Lock()
	l := c.link
	c.mu.Unlock()
	if l == nil || !sameServer(l.domain, domain) {
		return false
	}
	c.closeMain(false) // the other server: there's no call on it

	c.mu.Lock()
	if c.link != l {
		c.mu.Unlock()
		return false
	}
	c.link = nil
	c.domain, c.token, c.username, c.ws, c.current = l.domain, l.token, l.username, l.ws, ""
	users, presence, voiceState := l.users, l.presence, l.voiceState
	// On screen again: what it's said is what's shown (and kept, for the
	// next time the app moves away with the call).
	c.shown = shownState{users: users, presence: presence, voiceState: voiceState}
	c.mu.Unlock()
	c.wsSeen.Store(l.seen.Load())
	log.Printf("call: back on %s, the call's server — using the call's connection", l.domain)
	c.emit("switched", map[string]string{"domain": l.domain}) // Swift clears the other server's members first

	// What attach does for a new connection, except the reader (it's been
	// running all along) and the call's keys (it's the same call).
	c.roster.copyFrom(l.roster)
	c.e2.reset(l.domain + "|" + id.idHex)
	c.hist.begin(l.domain, id)
	c.presenceReset()
	go c.e2.ensurePublished()
	go c.lanes.begin(l.domain)
	go c.sendProfileInfo()
	go c.roster.refresh() // anything that changed since the copy

	// What it said while it was off screen, so the members, their statuses
	// and the voice channels show at once.
	if users != nil {
		c.dispatch(users)
	}
	for _, p := range presence {
		c.dispatch(p)
	}
	if voiceState != nil {
		c.dispatch(voiceState)
	}
	return true
}

// closeMain closes the connection to the server on screen. A call on it
// ends with it (hangUp: telling the server first, so nobody sees us as
// "reconnecting"); a call on the link carries on.
func (c *Client) closeMain(hangUp bool) {
	away := c.hasLink()
	inCall := !away && c.currentVoice() != nil
	if !away {
		c.stopVoice()
	}
	c.mu.Lock()
	conn := c.ws
	c.ws = nil
	c.mu.Unlock()
	if conn == nil {
		return
	}
	if hangUp && inCall {
		c.callKeys.end()
		b, _ := json.Marshal(map[string]string{"type": "leave_voice"})
		c.writeMu.Lock()
		conn.SetWriteDeadline(time.Now().Add(time.Second))
		_ = conn.WriteMessage(websocket.TextMessage, b)
		c.writeMu.Unlock()
	}
	conn.Close()
}

// closeLink ends the link (the call's over, or the app's signing out).
// leave tells the server we hung up, so it takes us out straight away.
func (c *Client) closeLink(leave bool) {
	c.mu.Lock()
	l := c.link
	c.link = nil // first: its reader ending now isn't a dropped connection
	c.mu.Unlock()
	if l == nil {
		return
	}
	c.writeMu.Lock()
	if leave {
		b, _ := json.Marshal(map[string]string{"type": "leave_voice"})
		l.ws.SetWriteDeadline(time.Now().Add(time.Second))
		_ = l.ws.WriteMessage(websocket.TextMessage, b)
	}
	_ = l.ws.WriteControl(websocket.CloseMessage,
		websocket.FormatCloseMessage(websocket.CloseNormalClosure, "bye"), time.Now().Add(time.Second))
	c.writeMu.Unlock()
	l.ws.Close()
	log.Printf("call: closed the call's connection to %s", l.domain)
}

// endAwayCall: the call on the link is over from the server's side (taken
// out, moved, kicked, or the connection couldn't be got back). Swift hears
// it as voice_removed, with why.
func (c *Client) endAwayCall(why string) {
	c.stopVoice()
	c.callKeys.end()
	c.closeLink(false)
	c.emit("voice_removed", map[string]string{"message": why})
}

// LeaveServer closes the connection to the server on screen and keeps the
// account unlocked. A call on it ends; a call on another server carries on.
func (c *Client) LeaveServer() {
	c.closeMain(true)
}

// ── The link's messages ───────────────────────────────────────────────────

// dispatchLink handles one message from the call's server while it's off
// screen: the call's own messages, and what to show again when it's back.
func (c *Client) dispatchLink(l *callLink, raw []byte) {
	t := messageType(raw)
	if t == "" {
		return
	}
	switch t {
	case "users", "presence", "presence_gone":
		c.mu.Lock()
		kept := shownState{users: l.users, presence: l.presence}
		keep(&kept, t, raw)
		l.users, l.presence = kept.users, kept.presence
		c.mu.Unlock()
		return
	case "kicked":
		c.endAwayCall("You were removed from " + c.serverLabel(l.domain) + ", so you left its call.")
		return
	case "server_updated":
		// Its look changed while you're on another server: only its icon
		// shows meanwhile (on the rail).
		c.linkNotices.note(l.domain, "server", nil, func([]string) {
			c.emit("server_icon", map[string]string{"domain": l.domain})
		})
		return
	case "voice_move":
		// A moderator moved us to another channel there: follow it over
		// the link, as the app would with that server on screen.
		var v struct {
			BoardID string `json:"board_id"`
			By      string `json:"by"`
		}
		_ = json.Unmarshal(raw, &v)
		go c.followMoveAway(l, v.BoardID, v.By)
		return
	case "voice_state":
		c.mu.Lock()
		l.voiceState = raw
		c.mu.Unlock()
	}
	var m serverMsg
	if err := json.Unmarshal(raw, &m); err != nil {
		if t == "voice_e2ee" {
			c.callKeys.handleMessage(raw)
		}
		return
	}
	c.handleVoice(t, &m, raw, l)
}

// serverLabel: a server as people know it (its saved name, else its address).
func (c *Client) serverLabel(domain string) string {
	for _, s := range c.loadServers() {
		if sameServer(s.Domain, domain) {
			if s.CustomName != "" {
				return s.CustomName
			}
			if s.DisplayName != "" {
				return s.DisplayName
			}
		}
	}
	return strings.TrimPrefix(strings.TrimPrefix(strings.TrimRight(domain, "/"), "https://"), "http://")
}

// linkDropped: the link's connection ended without the app closing it (the
// network went, the server restarted). The server keeps the call for us for
// a little while: reopen the connection with the same session and rejoin
// the call, else hang up.
func (c *Client) linkDropped(l *callLink) {
	board := c.VoiceBoard()
	if board == "" {
		c.closeLink(false)
		return
	}
	log.Printf("call: the connection to %s (the call's server) dropped — getting it back", l.domain)
	for _, wait := range linkRetryWaits {
		select {
		case <-time.After(wait):
		case <-networkWoke(): // the network's back (or changed): try now
		}
		// Hanging up closes the link (closeLink), so it's only still l
		// while the call's still wanted. (The call's connection itself
		// may be gone by now: a rebuild over the dead socket fails.)
		c.mu.Lock()
		still := c.link == l
		c.mu.Unlock()
		if !still {
			return
		}
		conn, first, err := c.redialLink(l)
		if err != nil {
			log.Printf("call: %s: %v", l.domain, err)
			continue
		}
		c.mu.Lock()
		if c.link != l {
			c.mu.Unlock()
			conn.Close()
			return
		}
		l.ws = conn
		l.seen.Store(time.Now().UnixNano())
		c.mu.Unlock()
		go c.reader(conn, first)
		if err := c.rejoinOnLink(l, board); err != nil {
			log.Printf("call: rejoining on %s: %v", l.domain, err)
			c.endAwayCall("Couldn’t rejoin the call on " + c.serverLabel(l.domain) + ".")
			return
		}
		log.Printf("call: back in the call on %s", l.domain)
		return
	}
	c.endAwayCall("Lost the connection to " + c.serverLabel(l.domain) + ", so you left its call.")
}

// redialLink opens the link's connection again with its session (as Resume
// does for the server on screen).
func (c *Client) redialLink(l *callLink) (*websocket.Conn, []byte, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
	defer cancel()
	wsURL := httpToWS(normaliseHTTP(l.domain)) + "/ws?token=" + url.QueryEscape(l.token) + "&status=online"
	conn, _, err := wsDialer.DialContext(ctx, wsURL, nil)
	if err != nil {
		return nil, nil, fmt.Errorf("websocket failed: %w", err)
	}
	// The server sends the member list first; a session it doesn't know
	// gets the socket closed without a word.
	_ = conn.SetReadDeadline(time.Now().Add(8 * time.Second))
	_, first, err := conn.ReadMessage()
	if err != nil {
		conn.Close()
		return nil, nil, errors.New("the server didn't take the session back")
	}
	return conn, first, nil
}

// followMoveAway: moved to another voice channel on the call's server while
// it's off screen. The server has already taken us out of the old one: join
// the new one over the link, and tell Swift where we are now
// ("voice_move_away": board_id, board_name, by).
func (c *Client) followMoveAway(l *callLink, board, by string) {
	c.stopVoice()
	c.callKeys.end()
	if board == "" { // "moved" to nowhere: disconnected from voice
		c.closeLink(false)
		c.emit("voice_removed", map[string]string{"message": "You were disconnected from the call on " + c.serverLabel(l.domain) + "."})
		return
	}
	if err := c.rejoinOnLink(l, board); err != nil {
		log.Printf("call: following a move on %s: %v", l.domain, err)
		c.endAwayCall("You were moved to another voice channel on " + c.serverLabel(l.domain) + ", but couldn't join it.")
		return
	}
	c.emit("voice_move_away", map[string]string{"board_id": board, "board_name": c.linkBoardName(l, board), "by": by})
}

// linkBoardName: a channel's name on the call's server (its id if it can't
// be found).
func (c *Client) linkBoardName(l *callLink, boardID string) string {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	base := normaliseHTTP(l.domain)
	var rooms []room
	if err := doReq(ctx, "GET", base+"/api/rooms", l.token, nil, &rooms); err != nil {
		return boardID
	}
	for _, r := range rooms {
		var bs []board
		if doReq(ctx, "GET", base+"/api/rooms/"+url.PathEscape(r.ID)+"/boards", l.token, nil, &bs) != nil {
			continue
		}
		for _, b := range bs {
			if b.ID == boardID {
				return b.Name
			}
		}
	}
	return boardID
}

// rejoinOnLink puts this phone back in board's call over the link's new
// connection, with a fresh call connection (the old one went with the
// socket). Everyone already there is in the last voice_state it sent.
func (c *Client) rejoinOnLink(l *callLink, board string) error {
	if err := c.writeVoiceJSON(map[string]interface{}{"type": "join_voice", "board_id": board,
		"muted": c.voiceMuted.Load(), "deafened": c.voiceDeafened.Load()}); err != nil {
		return err
	}
	var others []string
	c.mu.Lock()
	vs := l.voiceState
	me := l.username
	c.mu.Unlock()
	if vs != nil {
		var v struct {
			Channels map[string][]string `json:"channels"`
		}
		if json.Unmarshal(vs, &v) == nil {
			for _, u := range v.Channels[board] {
				if u != me {
					others = append(others, u)
				}
			}
		}
	}
	return c.startVoice(board, others, "reconnect")
}
