package chriscord

// e2ee.go — reading and sending end-to-end encrypted messages.
//
// What this does, same as the desktop client:
//   - publishes this account's encryption keys (derived from the identity
//     seed, so they're the same keys the desktop already published),
//   - fetches each channel's sealed keys and opens the ones sealed for us,
//   - decrypts messages and checks the writer's signature,
//   - encrypts and signs outgoing messages with the channel's newest key.
//
// What it deliberately doesn't do yet (the desktop app does, and keeps doing
// it for everyone while it's open):
//   - start a new key generation for a channel (needs the signed member
//     list, roster.go on desktop, to know who may get it),
//   - share keys with newcomers (runPending),
//   - the signed member list itself, so bot/plugin messages aren't labelled.
// So the phone refuses to send rather than ever sending in the clear or
// minting keys without the roster check.

import (
	"crypto/ed25519"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

// errNeedsDesktop is returned by Send when the channel needs a new key that
// only the desktop app can make for now.
var errNeedsDesktop = errors.New("this channel needs a fresh encryption key, which the phone can't make yet — send one message from the desktop app, then try again")

type boardKeys struct {
	keys      map[int][]byte
	classical map[int]bool
	latest    int
	rotate    bool
	members   []member
}

type e2eState struct {
	c *Client

	mu        sync.Mutex
	scope     string
	published string
	boards    map[string]*boardKeys
	triedAt   map[string]time.Time
	locked    map[string]bool
	msgUser   map[string]string     // message id → author (for checking edits)
	msgBoard  map[string]string     // message id → board (for editing)
	msgFiles  map[string][]fileMeta // message id → its encrypted files (kept on edit)
	changeT   *time.Timer
}

func newE2E(c *Client) *e2eState {
	e := &e2eState{c: c}
	e.reset("")
	return e
}

func (e *e2eState) reset(scope string) {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.scope == scope && scope != "" {
		return // same server and account: keep the keys already opened
	}
	e.scope = scope
	e.boards = map[string]*boardKeys{}
	e.triedAt = map[string]time.Time{}
	e.locked = map[string]bool{}
	e.msgUser = map[string]string{}
	e.msgBoard = map[string]string{}
	e.msgFiles = map[string][]fileMeta{}
}

func (e *e2eState) messageInfo(id string) (board string, files []fileMeta) {
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.msgBoard[id], e.msgFiles[id]
}

func (e *e2eState) identity() *identity {
	e.c.mu.Lock()
	defer e.c.mu.Unlock()
	return e.c.id
}

// ensurePublished puts this account's encryption keys on the server. The
// server ignores keys it already has, so this is harmless on a server the
// desktop already joined — and needed on one first joined from the phone,
// or nobody could share channel keys with us.
func (e *e2eState) ensurePublished() {
	id := e.identity()
	if id == nil {
		return
	}
	e.mu.Lock()
	if e.published == e.scope {
		e.mu.Unlock()
		return
	}
	scope := e.scope
	e.mu.Unlock()
	ek := id.pqDK.EncapsulationKey().Bytes()
	err := e.c.call("PUT", "/api/e2ee/enc-key", map[string]string{
		"enc_key": hex.EncodeToString(id.encPub[:]),
		"sig":     hex.EncodeToString(ed25519.Sign(id.idPriv, encKeyMessage(id.encPub[:]))),
		"pq_key":  hex.EncodeToString(ek),
		"pq_sig":  hex.EncodeToString(ed25519.Sign(id.idPriv, encBundleMessage(id.encPub[:], ek))),
	}, nil)
	if err != nil {
		log.Printf("publishing encryption key: %v", err)
		return
	}
	e.mu.Lock()
	e.published = scope
	e.mu.Unlock()
}

type keysResp struct {
	Latest int  `json:"latest"`
	Rotate bool `json:"rotate"`
	Boxes  []struct {
		Generation int    `json:"generation"`
		Box        string `json:"box"`
		Sender     member `json:"sender"`
	} `json:"boxes"`
	Members []member `json:"members"`
}

func (e *e2eState) fetch(boardID string) (*boardKeys, error) {
	id := e.identity()
	if id == nil {
		return nil, errors.New("not signed in")
	}
	var r keysResp
	if err := e.c.call("GET", "/api/boards/"+url.PathEscape(boardID)+"/keys", nil, &r); err != nil {
		return nil, err
	}
	bk := &boardKeys{keys: map[int][]byte{}, classical: map[int]bool{}, latest: r.Latest, rotate: r.Rotate, members: r.Members}
	domain := e.c.Domain()
	for _, b := range r.Boxes {
		senderEnc, ok := memberEncKey(b.Sender)
		if !ok {
			continue
		}
		if b.Sender.Username != "" {
			e.pin(domain, b.Sender.Username, b.Sender.PublicKey)
		}
		key, classical, err := openBox(id, b.Sender.PublicKey, senderEnc, boardID, b.Generation, b.Box)
		if err != nil {
			log.Printf("key for %s gen %d didn't open: %v", boardID, b.Generation, err)
			continue
		}
		bk.keys[b.Generation] = key
		if classical {
			bk.classical[b.Generation] = true
		}
	}
	e.mu.Lock()
	if old := e.boards[boardID]; old != nil {
		for g, k := range old.keys {
			if bk.keys[g] == nil {
				bk.keys[g] = k
				bk.classical[g] = old.classical[g]
			}
		}
	}
	e.boards[boardID] = bk
	e.mu.Unlock()
	return bk, nil
}

func (e *e2eState) key(boardID string, gen int) []byte {
	e.mu.Lock()
	defer e.mu.Unlock()
	if bk := e.boards[boardID]; bk != nil {
		return bk.keys[gen]
	}
	return nil
}

func (e *e2eState) memberKey(boardID, user string) string {
	e.mu.Lock()
	defer e.mu.Unlock()
	if bk := e.boards[boardID]; bk != nil {
		for _, m := range bk.members {
			if m.Username == user {
				return strings.ToLower(m.PublicKey)
			}
		}
	}
	return ""
}

// ── Opening ───────────────────────────────────────────────────────────────

// openContent decrypts one message's content. state: "" plain, "ok",
// "locked" (no key yet), "error", "forged".
func (e *e2eState) openContent(boardID, author, importedFrom, content string) (string, string, *textPlain) {
	gen, blob, ok := parseText(content)
	if !ok {
		return content, "", nil
	}
	key := e.key(boardID, gen)
	if key == nil {
		e.mu.Lock()
		newer := e.boards[boardID] == nil || gen > e.boards[boardID].latest
		try := newer || time.Since(e.triedAt[boardID]) > 5*time.Second
		if try {
			e.triedAt[boardID] = time.Now()
		}
		e.mu.Unlock()
		if try {
			if _, err := e.fetch(boardID); err != nil {
				log.Printf("fetching keys for %s: %v", boardID, err)
			}
			key = e.key(boardID, gen)
		}
	}
	if key == nil {
		e.mu.Lock()
		e.locked[boardID] = true
		e.mu.Unlock()
		return textLockedMsg, "locked", nil
	}
	p, err := openText(key, boardID, gen, blob)
	if err != nil {
		return textBrokenMsg, "error", nil
	}
	if p.I != nil {
		if !strings.EqualFold(importedFrom, p.I.S+":"+p.I.ID) {
			return fmt.Sprintf("⚠ Imported as %s's, but not shown as theirs: %s", p.I.N, p.T), "forged", &p
		}
		return p.T, "ok", &p
	}
	if author != "" && p.U != author {
		return fmt.Sprintf("⚠ Written by %s, not %s: %s", p.U, author, p.T), "forged", &p
	}
	if p.S != "" && p.K != "" {
		if !msgSigCheck(p.K, p.S, msgSigMessage(boardID, gen, p.U, p.T, msgSigFiles(p.A), msgSigPreviewOf(p.L))) {
			return fmt.Sprintf("⚠ Claims to be from %s, but its signature doesn't check out: %s", p.U, p.T), "forged", &p
		}
		if known := e.memberKey(boardID, p.U); known != "" && known != strings.ToLower(p.K) {
			return fmt.Sprintf("⚠ Claims to be from %s, but it was signed by someone else's key: %s", p.U, p.T), "forged", &p
		}
	}
	return p.T, "ok", &p
}

// wireMessage is a message as the server sends it.
type wireMessage struct {
	ID           string          `json:"id"`
	BoardID      string          `json:"board_id"`
	Username     string          `json:"username"`
	Content      string          `json:"content"`
	Attachments  []wireAttach    `json:"attachments"`
	Edited       bool            `json:"edited"`
	CreatedAt    string          `json:"created_at"`
	Pinned       bool            `json:"pinned"`
	Reactions    json.RawMessage `json:"reactions"`
	ReplyTo      string          `json:"reply_to,omitempty"`
	Reply        *wireReply      `json:"reply,omitempty"`
	Kind         string          `json:"kind,omitempty"`
	ImportedFrom string          `json:"imported_from,omitempty"`
}

type wireAttach struct {
	URL  string `json:"url"`
	Name string `json:"name"`
	Mime string `json:"mime"`
}

type wireReply struct {
	ID           string `json:"id"`
	Username     string `json:"username"`
	Content      string `json:"content"`
	Attachments  int    `json:"attachments"`
	Deleted      bool   `json:"deleted"`
	ImportedFrom string `json:"imported_from,omitempty"`
}

// message is what Swift gets: decrypted, with attachments described.
type message struct {
	ID          string          `json:"id"`
	BoardID     string          `json:"board_id"`
	Username    string          `json:"username"`
	DisplayName string          `json:"display_name"` // imported author's original name, else username
	Content     string          `json:"content"`
	E2EE        string          `json:"e2ee"`
	CreatedAt   string          `json:"created_at"`
	Edited      bool            `json:"edited"`
	Pinned      bool            `json:"pinned"`
	Kind        string          `json:"kind"`
	Attachments []attachment    `json:"attachments"`
	Reactions   json.RawMessage `json:"reactions,omitempty"`
	Reply       *replyPreview   `json:"reply,omitempty"`
	LinkTitle   string          `json:"link_title,omitempty"`
}

type attachment struct {
	ID        string `json:"id"` // for SaveFile; "" if it can't be opened
	Name      string `json:"name"`
	Mime      string `json:"mime"`
	Size      int64  `json:"size"`
	Encrypted bool   `json:"encrypted"`
	Missing   bool   `json:"missing"`
}

type replyPreview struct {
	ID       string `json:"id"`
	Username string `json:"username"`
	Content  string `json:"content"`
	Deleted  bool   `json:"deleted"`
}

func (e *e2eState) open(w wireMessage) message {
	text, state, p := e.openContent(w.BoardID, w.Username, w.ImportedFrom, w.Content)
	if w.ID != "" {
		e.mu.Lock()
		e.msgUser[w.ID] = w.Username
		e.msgBoard[w.ID] = w.BoardID
		if p != nil {
			e.msgFiles[w.ID] = p.A
		}
		e.mu.Unlock()
	}
	m := message{
		ID: w.ID, BoardID: w.BoardID, Username: w.Username, DisplayName: w.Username,
		Content: text, E2EE: state, CreatedAt: w.CreatedAt, Edited: w.Edited, Pinned: w.Pinned,
		Kind: w.Kind, Reactions: w.Reactions, Attachments: []attachment{},
	}
	if p != nil && p.I != nil && p.I.N != "" {
		m.DisplayName = p.I.N
	}
	if p != nil && p.L != nil {
		m.LinkTitle = p.L.T
	}
	if p != nil && len(p.A) > 0 {
		for _, f := range p.A {
			m.Attachments = append(m.Attachments, attachment{ID: e.c.registerFile(f), Name: f.Name, Mime: f.Mime, Size: f.Size, Encrypted: true, Missing: f.Missing})
		}
	} else {
		for _, a := range w.Attachments {
			if strings.HasPrefix(a.Name, "attachment.e2ee") || a.Name == "encrypted" {
				continue // an encrypted blob whose details are in a message we couldn't open
			}
			m.Attachments = append(m.Attachments, attachment{ID: e.c.registerPlainFile(a.URL), Name: a.Name, Mime: a.Mime})
		}
	}
	if w.Reply != nil {
		rc, _, _ := e.openContent(w.BoardID, w.Reply.Username, w.Reply.ImportedFrom, w.Reply.Content)
		if r := []rune(rc); len(r) > 200 {
			rc = string(r[:200])
		}
		m.Reply = &replyPreview{ID: w.Reply.ID, Username: w.Reply.Username, Content: rc, Deleted: w.Reply.Deleted}
	}
	return m
}

func (e *e2eState) openAll(ws []wireMessage) []message {
	out := make([]message, 0, len(ws))
	for _, w := range ws {
		out = append(out, e.open(w))
	}
	return out
}

func (e *e2eState) openEdit(id, boardID, content string) (string, string) {
	e.mu.Lock()
	author := e.msgUser[id]
	e.mu.Unlock()
	text, state, _ := e.openContent(boardID, author, "", content)
	return text, state
}

// changed: keys moved on the server. Shortly after, retry channels that had
// locked messages; if the one on screen opens now, ask for its history again.
func (e *e2eState) changed() {
	e.mu.Lock()
	if e.changeT != nil {
		e.changeT.Stop()
	}
	e.changeT = time.AfterFunc(1500*time.Millisecond, e.retryLocked)
	e.mu.Unlock()
}

func (e *e2eState) retryLocked() {
	e.mu.Lock()
	var boards []string
	for b := range e.locked {
		boards = append(boards, b)
	}
	e.mu.Unlock()
	cur := e.c.currentBoard()
	for _, b := range boards {
		before := 0
		e.mu.Lock()
		if bk := e.boards[b]; bk != nil {
			before = len(bk.keys)
		}
		e.mu.Unlock()
		bk, err := e.fetch(b)
		if err != nil || len(bk.keys) == before {
			continue
		}
		e.mu.Lock()
		delete(e.locked, b)
		e.mu.Unlock()
		if b == presenceKeyID {
			e.c.presenceKeysArrived() // statuses that couldn't be opened yet
			continue
		}
		e.c.emit("keys", map[string]string{"board_id": b})
		if b == cur {
			e.c.resubscribe()
		}
	}
}

// ── Sending ───────────────────────────────────────────────────────────────

func (e *e2eState) seal(boardID, text string) (string, error) {
	return e.sealFiles(boardID, text, nil)
}

func (e *e2eState) sealFiles(boardID, text string, files []fileMeta) (string, error) {
	id := e.identity()
	if id == nil {
		return "", errors.New("not signed in")
	}
	e.ensurePublished()
	bk, err := e.fetch(boardID) // fresh: whether someone just lost access matters
	if err != nil {
		return "", fmt.Errorf("couldn't encrypt the message: %w", err)
	}
	key := e.key(boardID, bk.latest)
	if bk.latest == 0 || bk.rotate || key == nil || bk.classical[bk.latest] {
		return "", errNeedsDesktop
	}
	p := textPlain{U: e.c.Username(), T: text, A: files}
	signPlain(&p, boardID, bk.latest, id)
	return sealPlain(key, boardID, bk.latest, p)
}

// ── Identity pins (trust on first use, per server) ────────────────────────

var pinsMu sync.Mutex

func (e *e2eState) pin(domain, user, idHex string) {
	pinsMu.Lock()
	defer pinsMu.Unlock()
	path := filepath.Join(e.c.dataDir, "identity_pins.json")
	pins := map[string]map[string]string{}
	if b, err := os.ReadFile(path); err == nil {
		_ = json.Unmarshal(b, &pins)
	}
	if pins[domain] == nil {
		pins[domain] = map[string]string{}
	}
	idHex = strings.ToLower(idHex)
	old, seen := pins[domain][user]
	if seen && old == idHex {
		return
	}
	if seen {
		log.Printf("WARNING: %s's identity key on %s changed", user, domain)
		keyChanges.Store(domain+"\x00"+user, idHex) // shown on their profile card
		e.c.emit("identity_changed", map[string]string{"username": user})
	}
	pins[domain][user] = idHex
	if b, err := json.MarshalIndent(pins, "", "  "); err == nil {
		os.WriteFile(path, b, 0600)
	}
}
