// Package chriscord is the chriscord client core for iOS, built into an
// .xcframework with gomobile. Swift talks to it through *Client; anything
// list-shaped crosses the boundary as a JSON string (gomobile can't pass
// slices of structs), and live updates arrive through EventHandler.
package chriscord

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/gorilla/websocket"
)

// EventHandler receives live updates. Swift implements it; OnEvent is called
// on a background goroutine, so hop to the main actor before touching UI.
//
// kinds (payload is JSON):
//
//	history       {"board_id", "messages":[Message]}
//	message       Message
//	edit          {"id","board_id","content","e2ee"}
//	delete        {"id","board_id"}
//	typing        {"username","typing"}
//	users         {"online","all","statuses","owner","nicknames","global_nicknames","bots","activities"}
//	keys          {"board_id"}          keys arrived; history will be resent
//	denied        {"message"}
//	kicked        {"banned","reason"}
//	rooms         {}                    channel list changed: reload Rooms()
//	pfp_updated   {"username"}          their picture changed: refetch it
//	reaction      {"id","board_id","emoji","username","on"}
//	pin           {"id","board_id","pinned"}
//	roles         {}                    roles/permissions changed: reload Roles()
//	server_updated {}                   name/theme/banner changed: reload ServerInfo()
//	emojis / stickers {}                the server's custom ones changed: reload them
//	cloud_approval {"email","expires_in"} or {}  (during CloudSignIn)
//	plugin        a plugin's answer, notice or update (plugins.go)
//	disconnected  {}
type EventHandler interface {
	OnEvent(kind string, payload string)
}

// Client is one signed-in account, connected to at most one server at a time.
type Client struct {
	dataDir string

	mu       sync.Mutex
	writeMu  sync.Mutex
	connMu   sync.Mutex // one Connect / Resume at a time (the app may start one while another's waiting on the network)
	id       *identity
	handler  EventHandler
	ws       *websocket.Conn
	domain   string
	token    string
	username string
	current  string // board on screen

	e2      *e2eState
	files   fileRegistry
	stream  streamServer
	uploads pendingUploads
	search  searchState
	pres    presenceState

	cloudServer    string
	approvalCancel chan struct{}

	// The server connection's last sign of life (unix ns), and whether a
	// network-change check is running (netwatch.go).
	wsSeen  atomic.Int64
	probing atomic.Bool

	// Encrypted chunks of attachments already fetched (chunkcache.go), and
	// channels' message history (historycache.go).
	chunks chunkCache
	hist   historyCache

	// Calls (voice.go): the connection, its encryption (voice_crypto.go)
	// and the signed member list that decides who gets our call keys
	// (roster_client.go).
	voiceMu       sync.Mutex
	voice         *voiceSession
	voiceSink     VoiceSink
	streamSink    StreamSink
	voiceMuted    atomic.Bool
	voiceDeafened atomic.Bool
	callKeys      *callCrypto
	roster        *rosterClient
	lanes         *laneClient // plugins (plugins.go)
}

// API requests: short, with a transport that gives up on dead connections
// and is cleared when the network changes (netwatch.go).
var httpClient = &http.Client{Timeout: 20 * time.Second, Transport: apiTransport}

var wsDialer = &websocket.Dialer{
	Proxy:            http.ProxyFromEnvironment,
	HandshakeTimeout: 10 * time.Second,
	NetDialContext:   (&net.Dialer{Timeout: 8 * time.Second, KeepAlive: 15 * time.Second}).DialContext,
}

// NewClient makes a client that keeps its files in dataDir (the app's
// Application Support folder).
func NewClient(dataDir string) *Client {
	os.MkdirAll(dataDir, 0700)
	c := &Client{dataDir: dataDir}
	c.e2 = newE2E(c)
	c.callKeys = newCallCrypto(c)
	c.roster = newRosterClient(c)
	c.lanes = newLaneClient(c)
	c.roster.onChange = func() {
		c.callKeys.rosterChanged() // who may hear this phone's calls
		c.e2.changed()             // who gets channel keys: share with newcomers
	}
	return c
}

// SetHandler sets where live updates go.
func (c *Client) SetHandler(h EventHandler) {
	c.mu.Lock()
	c.handler = h
	c.mu.Unlock()
}

func (c *Client) emit(kind string, v interface{}) {
	c.mu.Lock()
	h := c.handler
	c.mu.Unlock()
	if h == nil {
		return
	}
	b, _ := json.Marshal(v)
	h.OnEvent(kind, string(b))
}

// ── Saved servers ─────────────────────────────────────────────────────────

// SavedServer matches the desktop client's chriscord_servers.json entries, so
// the list inside an exported account key drops straight in.
type SavedServer struct {
	Domain       string `json:"domain"`
	ServerKey    string `json:"server_key"`
	DisplayName  string `json:"display_name"`
	LastUsername string `json:"last_username"`
	CustomName   string `json:"custom_name,omitempty"`
}

func (c *Client) serversPath() string { return filepath.Join(c.dataDir, "servers.json") }

func (c *Client) loadServers() []SavedServer {
	var out []SavedServer
	if b, err := os.ReadFile(c.serversPath()); err == nil {
		_ = json.Unmarshal(b, &out)
	}
	if out == nil {
		out = []SavedServer{}
	}
	return out
}

func (c *Client) saveServers(s []SavedServer) {
	b, _ := json.MarshalIndent(s, "", "  ")
	os.WriteFile(c.serversPath(), b, 0600)
}

func serverKeyOf(d string) string {
	d = strings.ToLower(strings.TrimRight(strings.TrimSpace(d), "/"))
	return strings.TrimPrefix(strings.TrimPrefix(d, "https://"), "http://")
}

func (c *Client) mergeServers(bundled []SavedServer) {
	cur := c.loadServers()
	have := map[string]bool{}
	for _, s := range cur {
		have[serverKeyOf(s.Domain)] = true
	}
	for _, s := range bundled {
		if !have[serverKeyOf(s.Domain)] {
			cur = append(cur, s)
			have[serverKeyOf(s.Domain)] = true
		}
	}
	c.saveServers(cur)
}

func (c *Client) upsertServer(s SavedServer) {
	cur := c.loadServers()
	for i := range cur {
		if serverKeyOf(cur[i].Domain) == serverKeyOf(s.Domain) {
			if s.CustomName == "" {
				s.CustomName = cur[i].CustomName
			}
			if s.ServerKey == "" {
				s.ServerKey = cur[i].ServerKey
			}
			cur[i] = s
			c.saveServers(cur)
			return
		}
	}
	c.saveServers(append(cur, s))
}

// Servers is the saved server list, as JSON ([SavedServer]).
func (c *Client) Servers() string {
	b, _ := json.Marshal(c.loadServers())
	return string(b)
}

// RemoveServer drops a server from the saved list.
func (c *Client) RemoveServer(domain string) {
	cur := c.loadServers()
	out := cur[:0]
	for _, s := range cur {
		if serverKeyOf(s.Domain) != serverKeyOf(domain) {
			out = append(out, s)
		}
	}
	c.saveServers(out)
}

// ── HTTP helpers ──────────────────────────────────────────────────────────

func normaliseHTTP(domain string) string {
	d := strings.TrimRight(domain, "/")
	if !strings.HasPrefix(d, "http://") && !strings.HasPrefix(d, "https://") {
		return "http://" + d
	}
	return d
}

func httpToWS(u string) string {
	u = strings.Replace(u, "https://", "wss://", 1)
	return strings.Replace(u, "http://", "ws://", 1)
}

type httpError struct {
	code int
	msg  string
}

func (e *httpError) Error() string { return e.msg }

func doReq(ctx context.Context, method, full, token string, body, out interface{}) error {
	var rd io.Reader
	if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			return err
		}
		rd = bytes.NewReader(b)
	}
	req, err := http.NewRequestWithContext(ctx, method, full, rd)
	if err != nil {
		return err
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if token != "" {
		req.Header.Set("X-Session-Token", token)
	}
	resp, err := httpClient.Do(req)
	if err != nil {
		return fmt.Errorf("network error: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode >= 400 {
		var e map[string]string
		json.NewDecoder(resp.Body).Decode(&e)
		if m, ok := e["error"]; ok {
			return &httpError{resp.StatusCode, m}
		}
		return &httpError{resp.StatusCode, fmt.Sprintf("HTTP %d", resp.StatusCode)}
	}
	if out != nil {
		return json.NewDecoder(resp.Body).Decode(out)
	}
	return nil
}

// call makes an authenticated request to the connected server.
func (c *Client) call(method, path string, body, out interface{}) error {
	return c.callCtx(context.Background(), method, path, body, out)
}

func (c *Client) callCtx(ctx context.Context, method, path string, body, out interface{}) error {
	c.mu.Lock()
	domain, token := c.domain, c.token
	c.mu.Unlock()
	if domain == "" {
		return errors.New("not connected")
	}
	return doReq(ctx, method, normaliseHTTP(domain)+path, token, body, out)
}

// ── Finding and joining servers ───────────────────────────────────────────

// ResolveServerAddress turns "myserver.com" or "192.168.1.10:7070" into a
// full base URL, trying https first and then http (as the desktop does).
func (c *Client) ResolveServerAddress(input string) (string, error) {
	addr := strings.TrimRight(strings.TrimSpace(input), "/")
	if addr == "" {
		return "", errors.New("enter the server's address")
	}
	lower := strings.ToLower(addr)
	if strings.HasPrefix(lower, "https://") || strings.HasPrefix(lower, "http://") {
		return addr, nil
	}
	cl := &http.Client{Timeout: 4 * time.Second}
	var last error
	for _, scheme := range []string{"https://", "http://"} {
		resp, err := cl.Get(scheme + addr + "/api/info")
		if err != nil {
			last = err
			continue
		}
		resp.Body.Close()
		if resp.StatusCode == http.StatusOK {
			return scheme + addr, nil
		}
		last = fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	return "", fmt.Errorf("couldn't reach a chriscord server at %s (%v)", addr, last)
}

// ServerInfo is GET /api/info as JSON (name, requires_key, description…).
func (c *Client) ServerInfo(domain string) (string, error) {
	var raw json.RawMessage
	err := doReq(context.Background(), "GET", normaliseHTTP(domain)+"/api/info", "", nil, &raw)
	return string(raw), err
}

var inviteRe = regexp.MustCompile(`^(?i)(https?://[^/\s]+)/invite/([A-Za-z0-9]{6,32})/?(?:#k=([A-Za-z0-9_-]{43}))?$`)

// ParseInvite splits an invite link into its server and code, as JSON
// {"base","code","signed"}; "" if it isn't one.
func ParseInvite(link string) string {
	m := inviteRe.FindStringSubmatch(strings.TrimSpace(link))
	if m == nil {
		return ""
	}
	b, _ := json.Marshal(map[string]interface{}{"base": m[1], "code": m[2], "signed": m[3] != ""})
	return string(b)
}

// Connect joins (or rejoins) a server with the unlocked account. serverKey
// is only needed the first time, on servers that require one.
func (c *Client) Connect(domain, serverKey string) error {
	return c.connect(domain, serverKey, "")
}

// JoinInvite joins through an invite link (https://host/invite/CODE).
func (c *Client) JoinInvite(link string) error {
	m := inviteRe.FindStringSubmatch(strings.TrimSpace(link))
	if m == nil {
		return errors.New("that isn't a chriscord invite link")
	}
	return c.connect(m[1], "", m[2])
}

func registeredAs(msg string) string {
	const prefix = "This key is registered as '"
	i := strings.Index(msg, prefix)
	if i < 0 {
		return ""
	}
	rest := msg[i+len(prefix):]
	j := strings.Index(rest, "'. ")
	if j < 0 {
		j = strings.LastIndex(rest, "'")
	}
	if j <= 0 {
		return ""
	}
	return rest[:j]
}

func (c *Client) connect(domain, serverKey, invite string) error {
	c.connMu.Lock()
	defer c.connMu.Unlock()
	return c.connectLocked(domain, serverKey, invite)
}

func (c *Client) connectLocked(domain, serverKey, invite string) error {
	c.mu.Lock()
	id := c.id
	c.mu.Unlock()
	if id == nil {
		return errors.New("unlock your account first")
	}
	c.mu.Lock()
	prev := c.domain
	c.mu.Unlock()
	c.Disconnect()

	if !strings.Contains(domain, "://") {
		resolved, err := c.ResolveServerAddress(domain)
		if err != nil {
			return err
		}
		domain = resolved
	}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	base := normaliseHTTP(domain)

	username := c.StoredUsername()
	for _, s := range c.loadServers() {
		if serverKeyOf(s.Domain) == serverKeyOf(domain) {
			if serverKey == "" {
				serverKey = s.ServerKey
			}
			if s.LastUsername != "" {
				username = s.LastUsername
			}
		}
	}

	var join struct {
		Token             string `json:"token"`
		Username          string `json:"username"`
		Fingerprint       string `json:"fingerprint"`
		EncryptedPresence bool   `json:"encrypted_presence"`
	}
	for attempt := 0; ; attempt++ {
		var ch struct {
			Nonce string `json:"nonce"`
		}
		if err := doReq(ctx, "POST", base+"/api/challenge", "", map[string]string{"public_key": id.idHex}, &ch); err != nil {
			return fmt.Errorf("challenge failed: %w", err)
		}
		nonce, err := hex.DecodeString(ch.Nonce)
		if err != nil {
			return errors.New("server sent a malformed nonce")
		}
		body := map[string]interface{}{
			"username":   username,
			"public_key": id.idHex,
			"nonce":      ch.Nonce,
			"signature":  hex.EncodeToString(ed25519.Sign(id.idPriv, nonce)),
		}
		if serverKey != "" {
			body["server_key"] = serverKey
		}
		if invite != "" {
			body["invite"] = invite
		}
		err = doReq(ctx, "POST", base+"/api/join", "", body, &join)
		if err == nil {
			break
		}
		if r := registeredAs(err.Error()); attempt == 0 && r != "" && r != username {
			username = r
			continue
		}
		return err
	}

	display := domain
	var info struct {
		Name string `json:"name"`
	}
	if doReq(ctx, "GET", base+"/api/info", "", nil, &info) == nil && info.Name != "" {
		display = info.Name
	}
	c.upsertServer(SavedServer{Domain: domain, ServerKey: serverKey, DisplayName: display, LastUsername: join.Username})

	wsURL := httpToWS(base) + "/ws?token=" + url.QueryEscape(join.Token) + "&status=online"
	conn, _, err := wsDialer.DialContext(ctx, wsURL, nil)
	if err != nil {
		return fmt.Errorf("websocket failed: %w", err)
	}
	c.attach(id, prev, domain, join.Token, join.Username, conn, nil)
	return nil
}

// attach makes conn the server connection and starts everything that runs
// on it. first is a message already read from it (Resume), or nil.
func (c *Client) attach(id *identity, prev, domain, token, username string, conn *websocket.Conn, first []byte) {
	c.mu.Lock()
	c.domain, c.token, c.username, c.ws, c.current = domain, token, username, conn, ""
	c.mu.Unlock()
	c.e2.reset(domain + "|" + id.idHex) // the same server and account keeps its keys
	c.hist.begin(domain, id)
	if serverKeyOf(prev) != serverKeyOf(domain) {
		c.callKeys.forget() // a different server: its calls are nothing to do with this one
	}
	c.roster.begin(domain, id.idHex)
	c.presenceReset()
	go c.e2.ensurePublished()
	go c.reader(conn, first)
	go c.lanes.begin(domain)
	go c.sendProfileInfo()
}

// Resume gets back onto the server after the connection dropped (the
// network changed, or the app was in the background). If it's the server
// this client was last on, it reopens the connection with the session it
// already has — one round trip instead of the challenge, the join and the
// server info, which on mobile data with a weak signal is the difference
// between a second and several. A session the server doesn't know any more
// (or a different server) gets the full sign-in, as Connect.
func (c *Client) Resume(domain string) error {
	c.connMu.Lock()
	defer c.connMu.Unlock()
	c.mu.Lock()
	id, cur, token, username := c.id, c.domain, c.token, c.username
	c.mu.Unlock()
	if id == nil {
		return errors.New("unlock your account first")
	}
	if token == "" || cur == "" || serverKeyOf(cur) != serverKeyOf(domain) {
		return c.connectLocked(domain, "", "")
	}
	c.Disconnect()

	ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
	defer cancel()
	wsURL := httpToWS(normaliseHTTP(cur)) + "/ws?token=" + url.QueryEscape(token) + "&status=online"
	conn, _, err := wsDialer.DialContext(ctx, wsURL, nil)
	if err != nil {
		// Couldn't reach it at all: signing in from scratch wouldn't either.
		return fmt.Errorf("websocket failed: %w", err)
	}
	// The server always sends the member list first. A session it doesn't
	// know gets the socket closed without a word instead (it upgrades
	// before it checks the token), which is how that's told apart.
	_ = conn.SetReadDeadline(time.Now().Add(8 * time.Second))
	_, first, err := conn.ReadMessage()
	if err != nil {
		conn.Close()
		log.Printf("resume: the server didn't take the old session (%v) — signing in again", err)
		return c.connectLocked(domain, "", "")
	}
	log.Printf("resume: back on %s with the same session", cur)
	c.attach(id, cur, cur, token, username, conn, first)
	return nil
}

// Disconnect closes the connection (keeps the account unlocked). A call
// goes with it: the server takes us out of it when the socket closes.
func (c *Client) Disconnect() {
	c.stopVoice()
	c.mu.Lock()
	conn := c.ws
	c.ws = nil
	c.mu.Unlock()
	if conn != nil {
		conn.Close()
	}
}

// IsConnected reports whether the websocket is up.
func (c *Client) IsConnected() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.ws != nil
}

// Username is the name this account has on the connected server.
func (c *Client) Username() string {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.username
}

// Domain is the connected server's address.
func (c *Client) Domain() string {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.domain
}

// ── Rooms, channels, messages ─────────────────────────────────────────────

type board struct {
	ID        string `json:"id"`
	RoomID    string `json:"room_id"`
	Name      string `json:"name"`
	IsPrivate bool   `json:"is_private"`
}

type room struct {
	ID        string  `json:"id"`
	Name      string  `json:"name"`
	IsPrivate bool    `json:"is_private"`
	RoomType  string  `json:"room_type"`
	Boards    []board `json:"boards"`
}

// Rooms returns every room (category) with its channels, as JSON.
func (c *Client) Rooms() (string, error) {
	var rooms []room
	if err := c.call("GET", "/api/rooms", nil, &rooms); err != nil {
		return "", err
	}
	for i := range rooms {
		var bs []board
		if err := c.call("GET", "/api/rooms/"+url.PathEscape(rooms[i].ID)+"/boards", nil, &bs); err != nil {
			return "", err
		}
		if bs == nil {
			bs = []board{}
		}
		rooms[i].Boards = bs
	}
	if rooms == nil {
		rooms = []room{}
	}
	b, _ := json.Marshal(rooms)
	return string(b), nil
}

// Subscribe opens a channel: the server answers with its latest 50 messages
// (a "history" event) and then sends new ones live.
//
// If the channel's history is kept on the phone (historycache.go), its
// newest page comes first as a "history" event with "cached": true, so
// the channel shows at once; the server's follows and replaces it.
func (c *Client) Subscribe(boardID string) error {
	c.mu.Lock()
	c.current = boardID
	c.mu.Unlock()
	if msgs, atStart, ok := c.hist.latest(boardID); ok {
		c.emit("history", map[string]interface{}{"board_id": boardID, "messages": c.e2.openAll(msgs),
			"cached": true, "at_start": atStart})
	}
	return c.writeJSON(map[string]string{"type": "subscribe", "board_id": boardID})
}

// OlderMessages loads the page of older messages before beforeID (JSON
// [Message], oldest first).
func (c *Client) OlderMessages(boardID, beforeID string) (string, error) {
	var msgs []wireMessage
	if err := c.call("GET", "/api/boards/"+url.PathEscape(boardID)+"/messages?before="+url.QueryEscape(beforeID), nil, &msgs); err != nil {
		return "", err
	}
	b, _ := json.Marshal(c.e2.openAll(msgs))
	return string(b), nil
}

// Send posts a message (encrypted end to end). replyTo may be "".
func (c *Client) Send(boardID, text, replyTo string) error {
	text = strings.TrimSpace(text)
	if text == "" {
		return nil
	}
	sealed, err := c.e2.seal(boardID, text)
	if err != nil {
		return err
	}
	msg := map[string]interface{}{"type": "message", "board_id": boardID, "content": sealed, "attachments": []interface{}{}}
	if replyTo != "" {
		msg["reply_to"] = replyTo
	}
	return c.writeJSON(msg)
}

// SendTyping tells the channel you're typing (or stopped).
func (c *Client) SendTyping(typing bool) {
	_ = c.writeJSON(map[string]interface{}{"type": "typing", "typing": typing})
}

// Avatar downloads someone's profile picture (nil if they have none).
func (c *Client) Avatar(username string) ([]byte, error) {
	c.mu.Lock()
	domain, token := c.domain, c.token
	c.mu.Unlock()
	if domain == "" {
		return nil, errors.New("not connected")
	}
	req, _ := http.NewRequest("GET", normaliseHTTP(domain)+"/api/pfp/"+url.PathEscape(username), nil)
	req.Header.Set("X-Session-Token", token)
	resp, err := httpClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusNotFound {
		return nil, nil
	}
	if resp.StatusCode >= 400 {
		return nil, fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	return io.ReadAll(io.LimitReader(resp.Body, 16<<20))
}

func (c *Client) writeJSON(v interface{}) error {
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	c.mu.Lock()
	conn := c.ws
	c.mu.Unlock()
	if conn == nil {
		return errors.New("not connected")
	}
	b, _ := json.Marshal(v)
	conn.SetWriteDeadline(time.Now().Add(10 * time.Second))
	return conn.WriteMessage(websocket.TextMessage, b)
}

// ── The websocket ─────────────────────────────────────────────────────────

const (
	wsPingEvery = 5 * time.Second
	wsDeadAfter = 15 * time.Second
)

type serverMsg struct {
	Type     string          `json:"type"`
	BoardID  string          `json:"board_id"`
	Data     json.RawMessage `json:"data"`
	Messages []wireMessage   `json:"messages"`
	Online   []string        `json:"online"`
	All      []string        `json:"all"`
	// On "users": everyone's status, the owner, names, bots, what they're playing.
	Presence        map[string]string          `json:"presence"`
	Owner           string                     `json:"owner"`
	Nicknames       map[string]string          `json:"nicknames"`
	GlobalNicknames map[string]string          `json:"global_nicknames"`
	Bots            map[string]json.RawMessage `json:"bots"`
	Activities      map[string]json.RawMessage `json:"activities"`
	// Encrypted statuses (presence.go): on "users" everyone's, per device;
	// on "presence" one device's new one.
	PresenceBlobs   map[string]string            `json:"presence_blobs"`
	PresenceDevices map[string]map[string]string `json:"presence_devices"`
	Blob            string                       `json:"blob"`
	Conn            uint64                       `json:"conn"`
	ID              string                       `json:"id"`
	Content         string                       `json:"content"`
	Username        string                       `json:"username"`
	Typing          bool                         `json:"typing"`
	Message         string                       `json:"message"`
	Banned          bool                         `json:"banned"`
	Reason          string                       `json:"reason"`
	Emoji           string                       `json:"emoji"`
	On              bool                         `json:"on"`
	Pinned          bool                         `json:"pinned"`
}

func (c *Client) reader(conn *websocket.Conn, first []byte) {
	alive := func() {
		_ = conn.SetReadDeadline(time.Now().Add(wsDeadAfter))
		c.wsSeen.Store(time.Now().UnixNano())
	}
	alive()
	conn.SetPongHandler(func(string) error { alive(); return nil })
	conn.SetPingHandler(func(d string) error {
		alive()
		return conn.WriteControl(websocket.PongMessage, []byte(d), time.Now().Add(5*time.Second))
	})
	done := make(chan struct{})
	go func() {
		t := time.NewTicker(wsPingEvery)
		defer t.Stop()
		for {
			select {
			case <-done:
				return
			case <-t.C:
				c.writeMu.Lock()
				err := conn.WriteControl(websocket.PingMessage, nil, time.Now().Add(5*time.Second))
				c.writeMu.Unlock()
				if err != nil {
					return
				}
			}
		}
	}()
	defer func() {
		close(done)
		c.mu.Lock()
		mine := c.ws == conn
		if mine {
			c.ws = nil
		}
		c.mu.Unlock()
		conn.Close()
		if mine { // not when Disconnect or a new Connect closed it on purpose
			c.stopVoice() // the server has taken us out of any call
			c.emit("disconnected", struct{}{})
		}
	}()

	if first != nil {
		c.dispatch(first)
	}
	for {
		_, raw, err := conn.ReadMessage()
		if err != nil {
			return
		}
		alive()
		c.dispatch(raw)
	}
}

// dispatch handles one message from the server.
func (c *Client) dispatch(raw []byte) {
	var m serverMsg
	if err := json.Unmarshal(raw, &m); err != nil {
		// Some shapes don't fit serverMsg; a call's key exchange must
		// still get through.
		var head struct {
			Type string `json:"type"`
		}
		if json.Unmarshal(raw, &head) == nil && head.Type == "voice_e2ee" {
			c.callKeys.handleMessage(raw)
		} else if head.Type != "" {
			c.pluginEvent(head.Type, raw)
		}
		return
	}
	if c.handleVoice(m.Type, &m, raw) {
		return
	}
	if c.pluginEvent(m.Type, raw) {
		return
	}
	switch m.Type {
	case "history":
		// joined: it carries on from history kept on the phone, which is
		// still good above it.
		joined := c.hist.storeLatest(m.BoardID, m.Messages)
		c.emit("history", map[string]interface{}{"board_id": m.BoardID, "messages": c.e2.openAll(m.Messages),
			"joined": joined, "at_start": len(m.Messages) < historyPage})
	case "message":
		var w wireMessage
		if json.Unmarshal(m.Data, &w) == nil {
			c.hist.live(w)
			c.emit("message", c.e2.open(w))
		}
	case "message_edit":
		c.hist.edited(m.BoardID, m.ID, m.Content)
		text, state := c.e2.openEdit(m.ID, m.BoardID, m.Content)
		c.emit("edit", map[string]string{"id": m.ID, "board_id": m.BoardID, "content": text, "e2ee": state})
	case "message_delete":
		c.hist.deleted(m.BoardID, m.ID)
		c.emit("delete", map[string]string{"id": m.ID, "board_id": m.BoardID})
	case "typing":
		c.emit("typing", map[string]interface{}{"username": m.Username, "typing": m.Typing})
	case "users":
		c.presenceUsers(m) // opens everyone's encrypted status first (presence.go)
	case "presence":
		c.presenceBlob(m.Username, m.Conn, m.Blob)
	case "presence_gone":
		c.presenceGone(m.Username, m.Conn)
	case "e2ee_changed":
		c.e2.changed()
		go c.lanes.keysChanged() // a plugin that just started may have published its key
	case "roles_updated":
		c.e2.changed()
		c.emit("roles", struct{}{})
	case "message_reaction":
		c.hist.reacted(m.BoardID, m.ID, m.Emoji, m.Username, m.On)
		c.emit("reaction", map[string]interface{}{"id": m.ID, "board_id": m.BoardID, "emoji": m.Emoji, "username": m.Username, "on": m.On})
	case "message_pin":
		c.hist.pinned(m.BoardID, m.ID, m.Pinned)
		c.emit("pin", map[string]interface{}{"id": m.ID, "board_id": m.BoardID, "pinned": m.Pinned})
	case "server_updated":
		c.emit("server_updated", struct{}{})
	case "emojis_updated":
		c.emit("emojis", struct{}{})
	case "stickers_updated":
		c.emit("stickers", struct{}{})
	case "rooms_updated":
		c.e2.changed()
		c.emit("rooms", struct{}{})
	case "history_changed":
		// (Messages imported into it, say.) What's kept may have holes now.
		if m.BoardID != "" {
			c.hist.forget(m.BoardID)
		} else {
			c.hist.forgetAll() // every channel
		}
		c.resubscribe()
	case "action_denied":
		c.emit("denied", map[string]string{"message": m.Message})
	case "pfp_request":
		c.uploadPfp()
	case "profile_request":
		c.uploadProfile()
	case "pfp_updated", "profile_updated":
		c.emit("pfp_updated", map[string]string{"username": m.Username})
	case "kicked":
		c.emit("kicked", map[string]interface{}{"banned": m.Banned, "reason": m.Reason})
	}
}

func (c *Client) currentBoard() string {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.current
}

func (c *Client) resubscribe() {
	if b := c.currentBoard(); b != "" {
		_ = c.Subscribe(b)
	}
}

func init() {
	log.SetPrefix("chriscord-core: ")
}
