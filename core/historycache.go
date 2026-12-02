package chriscord

// historycache.go — channels' message history, kept on the phone.
//
// Scrolling up used to mean a round trip to the server for every 50
// messages, each only asked for once you'd reached the top — on mobile data
// a pause of a second or more, with nothing to show more was coming. Now:
//
//   - Every page the server sends (the latest on opening a channel, older
//     ones scrolling up, the stretch around a search result) is kept here,
//     as it came from the server: message text still end-to-end encrypted.
//     Pages join up into runs — stretches known to be complete, with
//     nothing missing between their messages — so a page can be answered
//     from the phone only where that's certain.
//   - Opening a channel shows what's kept straight away, then the server's
//     latest replaces it (and joins on to it).
//   - Scrolling up reads older pages from here when they're kept, and
//     fetches the next page or two ahead in the background (SetHistoryPolicy
//     says how many: the app asks for fewer on mobile data, none in Low Data
//     Mode), so the next page is usually here before you get to it.
//   - While connected, new messages, edits, deletions, reactions and pins
//     are applied to what's kept, so it stays current. Pages kept a while
//     (the app says how long: minutes on Wi-Fi, a day on mobile data) are
//     checked with the server again when you scroll to them, and the screen
//     updated if anything changed ("history_refresh").
//
// The files are sealed with a key made from the account (XChaCha20-Poly1305),
// so who wrote what and when isn't readable from the phone's storage either,
// and one account's history can't be read with another. They live in Caches,
// which iOS may empty when it's short of space; that only means fetching
// again.

import (
	"crypto/cipher"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"sync"
	"time"

	"golang.org/x/crypto/chacha20poly1305"
)

const (
	historyPage      = 50   // the server's page size (HISTORY_PAGE in its messages.rs)
	historyBoardMax  = 6000 // messages kept per channel; the oldest go first
	defaultHistoryMB = 100
	historyLoadedMax = 12 // channels held in memory at once
)

var historyMagic = []byte("CCH1")

// histMsg is a message as the server sent it, and when the server last
// confirmed it (unix seconds).
type histMsg struct {
	wireMessage
	Checked int64 `json:"_c,omitempty"`
}

// histRun is a stretch of a channel with nothing missing from it, oldest
// first. AtStart: it begins at the channel's first message.
type histRun struct {
	Msgs    []histMsg `json:"m"`
	AtStart bool      `json:"s,omitempty"`
}

func (r *histRun) first() string { return r.Msgs[0].ID }
func (r *histRun) last() string  { return r.Msgs[len(r.Msgs)-1].ID }

// index: where id is in the run (-1 if it isn't).
func (r *histRun) index(id string) int {
	i := sort.Search(len(r.Msgs), func(i int) bool { return r.Msgs[i].ID >= id })
	if i < len(r.Msgs) && r.Msgs[i].ID == id {
		return i
	}
	return -1
}

type histBoard struct {
	Runs []*histRun `json:"r"` // in order, never overlapping

	// The run new messages go on the end of: only while it's known to end
	// at the newest message, i.e. its latest page came in on this
	// connection (liveEpoch) and nothing's been missed since.
	liveLast  string
	liveEpoch int64
	used      time.Time
}

// locate finds the run holding id.
func (b *histBoard) locate(id string) (*histRun, int) {
	for _, r := range b.Runs {
		if id < r.first() || id > r.last() {
			continue
		}
		if i := r.index(id); i >= 0 {
			return r, i
		}
	}
	return nil, -1
}

func (b *histBoard) count() int {
	n := 0
	for _, r := range b.Runs {
		n += len(r.Msgs)
	}
	return n
}

type historyCache struct {
	mu         sync.Mutex
	root       string // "": nothing kept
	enabled    bool
	limit      int64
	prefetch   int           // pages to fetch ahead when scrolling up
	revalidate time.Duration // check kept pages again after this (0: never)
	written    int64         // bytes written since the last tidy

	scope  string // this account on this server: its folder
	aead   cipher.AEAD
	boards map[string]*histBoard
	dirty  map[string]bool
	epoch  int64 // bumped on every new server connection
	flushT *time.Timer

	busy     map[string]bool      // boards with a prefetch running
	checking map[string]time.Time // pages checked again this session (board|before)
}

// ── What Swift calls ──────────────────────────────────────────────────────

// SetHistoryCacheDir sets where message history is kept (a folder in
// Caches). Until it's called nothing is kept.
func (c *Client) SetHistoryCacheDir(dir string) {
	if dir != "" {
		_ = os.MkdirAll(dir, 0700)
	}
	h := &c.hist
	h.mu.Lock()
	h.root = dir
	if h.limit == 0 {
		h.enabled, h.limit, h.prefetch, h.revalidate = true, defaultHistoryMB<<20, 1, 10*time.Minute
	}
	h.mu.Unlock()
}

// SetHistoryPolicy is how history is kept, from the app's settings and the
// network it's on: whether at all, how much space it may take (MB), how
// many pages to fetch ahead when scrolling up, and after how long a kept
// page is checked with the server again when it's shown (seconds; 0 for
// never). Called again whenever the settings or the network change.
func (c *Client) SetHistoryPolicy(enabled bool, limitMB, prefetchPages, revalidateSecs int) {
	h := &c.hist
	h.mu.Lock()
	h.enabled = enabled
	if limitMB <= 0 {
		limitMB = defaultHistoryMB
	}
	h.limit = int64(limitMB) << 20
	h.prefetch = max(0, min(prefetchPages, 5))
	h.revalidate = time.Duration(max(0, revalidateSecs)) * time.Second
	if !enabled {
		h.boards, h.dirty = map[string]*histBoard{}, map[string]bool{}
	}
	h.mu.Unlock()
	go h.tidy()
}

// ClearHistoryCache forgets all kept history (every account and server).
func (c *Client) ClearHistoryCache() {
	h := &c.hist
	h.mu.Lock()
	root := h.root
	h.boards, h.dirty = map[string]*histBoard{}, map[string]bool{}
	h.mu.Unlock()
	if root == "" {
		return
	}
	entries, _ := os.ReadDir(root)
	for _, e := range entries {
		_ = os.RemoveAll(filepath.Join(root, e.Name()))
	}
}

// FlushCaches writes kept history that's waiting to be written (the app's
// going into the background). Blocks briefly.
func (c *Client) FlushCaches() {
	c.hist.flush()
}

// CacheUsage is how much space history and attachments take, as JSON
// {"history": bytes, "media": bytes}.
func (c *Client) CacheUsage() string {
	c.hist.mu.Lock()
	hroot := c.hist.root
	c.hist.mu.Unlock()
	c.chunks.mu.Lock()
	mroot := c.chunks.dir
	c.chunks.mu.Unlock()
	b, _ := json.Marshal(map[string]int64{"history": dirSize(hroot), "media": dirSize(mroot)})
	return string(b)
}

// AttachmentCached: whether all of an attachment is on the phone already
// (so opening it costs no data).
func (c *Client) AttachmentCached(id string) bool {
	e, ok := c.files.get(id)
	if !ok || e.aead == nil || e.size < 0 {
		return false
	}
	key := c.cacheKey(e.url)
	for i := int64(0); i < fileChunks(e.size); i++ {
		if !c.chunks.has(key, i) {
			return false
		}
	}
	return true
}

// OlderPage is the page of messages before beforeID, as JSON
// {"messages":[Message], "at_start":bool, "cached":bool}: from the phone
// when it's kept here, else from the server. Either way the next pages are
// fetched ahead in the background (SetHistoryPolicy).
func (c *Client) OlderPage(boardID, beforeID string) (string, error) {
	if msgs, atStart, stale, ok := c.hist.before(boardID, beforeID); ok {
		if stale {
			go c.recheckOlder(boardID, beforeID)
		}
		if len(msgs) > 0 {
			go c.prefetchOlder(boardID, msgs[0].ID, atStart)
		}
		return olderJSON(c.e2.openAll(msgs), atStart, true), nil
	}
	msgs, err := c.fetchOlder(boardID, beforeID)
	if err != nil {
		return "", err
	}
	atStart := len(msgs) < historyPage
	c.hist.storeOlder(boardID, msgs, atStart, beforeID)
	if len(msgs) > 0 {
		go c.prefetchOlder(boardID, msgs[0].ID, atStart)
	}
	return olderJSON(c.e2.openAll(msgs), atStart, false), nil
}

func olderJSON(msgs []message, atStart, cached bool) string {
	b, _ := json.Marshal(map[string]interface{}{"messages": msgs, "at_start": atStart, "cached": cached})
	return string(b)
}

func (c *Client) fetchOlder(boardID, beforeID string) ([]wireMessage, error) {
	var msgs []wireMessage
	err := c.call("GET", "/api/boards/"+url.PathEscape(boardID)+"/messages?before="+url.QueryEscape(beforeID), nil, &msgs)
	return msgs, err
}

// prefetchOlder makes sure the pages before from are kept, as many as the
// policy says, fetching the ones that aren't.
func (c *Client) prefetchOlder(boardID, from string, atStart bool) {
	h := &c.hist
	h.mu.Lock()
	n := h.prefetch
	if !h.enabled || h.root == "" || n <= 0 || atStart || h.busy[boardID] {
		h.mu.Unlock()
		return
	}
	if h.busy == nil {
		h.busy = map[string]bool{}
	}
	h.busy[boardID] = true
	h.mu.Unlock()
	defer func() {
		h.mu.Lock()
		delete(h.busy, boardID)
		h.mu.Unlock()
	}()
	for i := 0; i < n; i++ {
		if msgs, start, _, ok := h.before(boardID, from); ok {
			if start || len(msgs) == 0 {
				return
			}
			from = msgs[0].ID
			continue
		}
		page, err := c.fetchOlder(boardID, from)
		if err != nil {
			return
		}
		start := len(page) < historyPage
		h.storeOlder(boardID, page, start, from)
		if start {
			return
		}
		from = page[0].ID
	}
}

// recheckOlder asks the server for a kept page again, keeps its answer,
// and tells the app ("history_refresh") so edits, deletions and reactions
// made while this phone wasn't watching show.
func (c *Client) recheckOlder(boardID, beforeID string) {
	page, err := c.fetchOlder(boardID, beforeID)
	if err != nil {
		return
	}
	atStart := len(page) < historyPage
	c.hist.storeOlder(boardID, page, atStart, beforeID)
	c.emit("history_refresh", map[string]interface{}{
		"board_id": boardID, "before": beforeID, "at_start": atStart, "messages": c.e2.openAll(page),
	})
}

// ── Keeping ───────────────────────────────────────────────────────────────

// begin: a new server connection (attach). The live tails from the last
// one can't be trusted any more; a different account or server has its
// own history.
func (h *historyCache) begin(domain string, id *identity) {
	sum := sha256.Sum256([]byte(serverKeyOf(domain) + "|" + id.idHex))
	scope := hex.EncodeToString(sum[:12])
	key := sha256.Sum256(append([]byte("chriscord history cache key v1|"), id.idPriv.Seed()...))
	h.mu.Lock()
	defer h.mu.Unlock()
	h.epoch++
	if h.scope == scope {
		return
	}
	h.flushLocked()
	h.scope = scope
	h.aead, _ = chacha20poly1305.NewX(key[:])
	h.boards, h.dirty = map[string]*histBoard{}, map[string]bool{}
	h.checking = map[string]time.Time{}
}

func (h *historyCache) on() bool { return h.enabled && h.root != "" && h.scope != "" && h.aead != nil }

// latest: the newest kept page of a channel, to show while the server's
// is on its way.
func (h *historyCache) latest(boardID string) ([]wireMessage, bool, bool) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if !h.on() {
		return nil, false, false
	}
	b := h.boardLocked(boardID)
	if len(b.Runs) == 0 {
		return nil, false, false
	}
	r := b.Runs[len(b.Runs)-1]
	from := max(0, len(r.Msgs)-historyPage)
	return wires(r.Msgs[from:]), r.AtStart && from == 0, true
}

// before: the page before beforeID, if it's all kept. stale: some of it
// hasn't been checked with the server for longer than the policy allows.
func (h *historyCache) before(boardID, beforeID string) (msgs []wireMessage, atStart, stale, ok bool) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if !h.on() {
		return nil, false, false, false
	}
	b := h.boardLocked(boardID)
	r, i := b.locate(beforeID)
	if r == nil {
		return nil, false, false, false
	}
	var page []histMsg
	switch {
	case i >= historyPage:
		page = r.Msgs[i-historyPage : i]
		atStart = r.AtStart && i == historyPage
	case r.AtStart:
		page = r.Msgs[:i]
		atStart = true
	default:
		return nil, false, false, false // only part of it: the server has the rest
	}
	if h.revalidate > 0 && len(page) > 0 {
		k := boardID + "|" + beforeID
		if time.Since(h.checking[k]) > h.revalidate {
			oldest := time.Now().Add(-h.revalidate).Unix()
			for _, m := range page {
				if m.Checked < oldest {
					stale = true
					h.checking[k] = time.Now()
					break
				}
			}
		}
	}
	return wires(page), atStart, stale, true
}

// storeLatest keeps a channel's latest page (from subscribing): everything
// from its first message on is as the server says. joined: it carried on
// from history already kept, so that's still good to show above it.
func (h *historyCache) storeLatest(boardID string, page []wireMessage) (joined bool) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if !h.on() {
		return false
	}
	b := h.boardLocked(boardID)
	if len(page) == 0 {
		// Nothing there (or nothing you may read): nothing to keep.
		b.Runs, b.liveLast = nil, ""
		h.markLocked(boardID)
		return false
	}
	lo := minID(page)
	for _, r := range b.Runs {
		if r.last() >= lo && r.first() < lo {
			joined = true
		}
	}
	r := h.mergeLocked(b, page, len(page) < historyPage, lo, "~", "")
	if r != nil {
		b.liveLast, b.liveEpoch = r.last(), h.epoch
	}
	h.trimLocked(b)
	h.markLocked(boardID)
	return joined
}

// storeOlder keeps the page the server sent from before beforeID: between
// its first message (or the channel's start) and beforeID it's the truth.
func (h *historyCache) storeOlder(boardID string, page []wireMessage, atStart bool, beforeID string) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if !h.on() {
		return
	}
	b := h.boardLocked(boardID)
	lo := ""
	if !atStart {
		if len(page) == 0 {
			return
		}
		lo = minID(page)
	}
	h.mergeLocked(b, page, atStart, lo, beforeID, beforeID)
	h.trimLocked(b)
	h.markLocked(boardID)
}

// storeAround keeps the stretch around a message (a search result).
func (h *historyCache) storeAround(boardID string, page []wireMessage) {
	if len(page) == 0 {
		return
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	if !h.on() {
		return
	}
	b := h.boardLocked(boardID)
	hi := ""
	for _, w := range page {
		if w.ID > hi {
			hi = w.ID
		}
	}
	h.mergeLocked(b, page, false, minID(page), hi+"\x00", "")
	h.trimLocked(b)
	h.markLocked(boardID)
}

// mergeLocked adds a page the server sent. In [authLo, authHi) it's the
// truth: kept messages there that it doesn't have were deleted. Runs it
// overlaps (or that start at precedes, which it leads straight into) join
// it into one.
func (h *historyCache) mergeLocked(b *histBoard, page []wireMessage, atStart bool, authLo, authHi, precedes string) *histRun {
	now := time.Now().Unix()
	merged := &histRun{AtStart: atStart}
	seen := make(map[string]bool, len(page))
	for _, w := range page {
		if !seen[w.ID] {
			seen[w.ID] = true
			merged.Msgs = append(merged.Msgs, histMsg{w, now})
		}
	}
	var rest, touched []*histRun
	for _, r := range b.Runs {
		if (precedes != "" && r.first() == precedes) || (r.first() < authHi && r.last() >= authLo) {
			touched = append(touched, r)
		} else {
			rest = append(rest, r)
		}
	}
	for _, r := range touched {
		for _, m := range r.Msgs {
			if (m.ID >= authLo && m.ID < authHi) || seen[m.ID] {
				continue
			}
			seen[m.ID] = true
			merged.Msgs = append(merged.Msgs, m)
		}
	}
	if len(merged.Msgs) == 0 {
		b.Runs = rest
		return nil
	}
	sort.Slice(merged.Msgs, func(i, j int) bool { return merged.Msgs[i].ID < merged.Msgs[j].ID })
	for _, r := range touched {
		if r.AtStart && r.first() == merged.first() {
			merged.AtStart = true
		}
	}
	rest = append(rest, merged)
	sort.Slice(rest, func(i, j int) bool { return rest[i].first() < rest[j].first() })
	b.Runs = rest
	if b.liveLast != "" && merged.index(b.liveLast) >= 0 && merged.last() != b.liveLast {
		b.liveLast = "" // the live end isn't the end any more: unsure
	}
	return merged
}

// trimLocked keeps a channel under historyBoardMax, losing the oldest first.
func (h *historyCache) trimLocked(b *histBoard) {
	over := b.count() - historyBoardMax
	for over > 0 && len(b.Runs) > 0 {
		r := b.Runs[0]
		if len(r.Msgs) <= over && len(b.Runs) > 1 {
			b.Runs = b.Runs[1:]
			over -= len(r.Msgs)
			continue
		}
		cut := min(over, len(r.Msgs)-1)
		r.Msgs = append([]histMsg(nil), r.Msgs[cut:]...)
		r.AtStart = false
		over = 0
	}
}

// ── While connected: keeping it current ───────────────────────────────────

// live: a new message (any channel you can see). It goes on the end of its
// channel's kept history only if that's known to be up to the minute.
func (h *historyCache) live(w wireMessage) {
	h.mu.Lock()
	defer h.mu.Unlock()
	b := h.boards[w.BoardID]
	if !h.on() || b == nil || b.liveEpoch != h.epoch || b.liveLast == "" || w.ID == "" {
		return
	}
	r, i := b.locate(b.liveLast)
	if r == nil || i != len(r.Msgs)-1 {
		b.liveLast = ""
		return
	}
	now := time.Now().Unix()
	if w.ID <= b.liveLast {
		if j := r.index(w.ID); j >= 0 {
			r.Msgs[j] = histMsg{w, now}
			h.markLocked(w.BoardID)
		}
		return
	}
	r.Msgs = append(r.Msgs, histMsg{w, now})
	b.liveLast = w.ID
	h.trimLocked(b)
	h.markLocked(w.BoardID)
}

// change applies an edit, deletion, reaction or pin to a kept message.
// change returns false to delete it.
func (h *historyCache) change(boardID, id string, change func(*histMsg) bool) {
	h.mu.Lock()
	defer h.mu.Unlock()
	b := h.boards[boardID]
	if !h.on() || b == nil {
		return
	}
	r, i := b.locate(id)
	if r == nil {
		return
	}
	if change(&r.Msgs[i]) {
		h.markLocked(boardID)
		return
	}
	r.Msgs = append(r.Msgs[:i:i], r.Msgs[i+1:]...)
	if b.liveLast == id {
		b.liveLast = ""
		if i > 0 && i == len(r.Msgs) {
			b.liveLast = r.Msgs[i-1].ID
		}
	}
	if len(r.Msgs) == 0 {
		for k, x := range b.Runs {
			if x == r {
				b.Runs = append(b.Runs[:k:k], b.Runs[k+1:]...)
				break
			}
		}
	}
	h.markLocked(boardID)
}

func (h *historyCache) edited(boardID, id, content string) {
	h.change(boardID, id, func(m *histMsg) bool { m.Content, m.Edited = content, true; return true })
}

func (h *historyCache) deleted(boardID, id string) {
	h.change(boardID, id, func(*histMsg) bool { return false })
}

func (h *historyCache) pinned(boardID, id string, on bool) {
	h.change(boardID, id, func(m *histMsg) bool { m.Pinned = on; return true })
}

func (h *historyCache) reacted(boardID, id, emoji, user string, on bool) {
	h.change(boardID, id, func(m *histMsg) bool {
		m.Reactions = applyReaction(m.Reactions, emoji, user, on)
		return true
	})
}

// forget drops a channel's kept history (the server says it changed).
func (h *historyCache) forget(boardID string) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if !h.on() {
		return
	}
	b := h.boardLocked(boardID)
	b.Runs, b.liveLast = nil, ""
	h.markLocked(boardID)
}

// forgetAll drops every channel's kept history on this server.
func (h *historyCache) forgetAll() {
	h.mu.Lock()
	defer h.mu.Unlock()
	if !h.on() {
		return
	}
	if h.flushT != nil {
		h.flushT.Stop()
		h.flushT = nil
	}
	h.boards, h.dirty = map[string]*histBoard{}, map[string]bool{}
	_ = os.RemoveAll(filepath.Join(h.root, h.scope))
}

// applyReaction changes the server's reaction list ([{emoji, count, users,
// …}]) as a live reaction event says, keeping any other fields.
func applyReaction(raw json.RawMessage, emoji, user string, on bool) json.RawMessage {
	var list []map[string]interface{}
	_ = json.Unmarshal(raw, &list)
	idx := -1
	for i, r := range list {
		if e, _ := r["emoji"].(string); e == emoji {
			idx = i
			break
		}
	}
	users := func(r map[string]interface{}) []string {
		var out []string
		if us, ok := r["users"].([]interface{}); ok {
			for _, u := range us {
				if s, ok := u.(string); ok {
					out = append(out, s)
				}
			}
		}
		return out
	}
	count := func(r map[string]interface{}) int {
		n, _ := r["count"].(float64)
		return int(n)
	}
	switch {
	case on && idx < 0:
		list = append(list, map[string]interface{}{"emoji": emoji, "count": 1, "users": []string{user}})
	case on:
		us := users(list[idx])
		for _, u := range us {
			if u == user {
				return raw
			}
		}
		list[idx]["users"] = append(us, user)
		list[idx]["count"] = count(list[idx]) + 1
	case idx >= 0:
		us := users(list[idx])
		out := us[:0]
		found := false
		for _, u := range us {
			if u == user {
				found = true
				continue
			}
			out = append(out, u)
		}
		if !found {
			return raw
		}
		n := count(list[idx]) - 1
		if n <= 0 {
			list = append(list[:idx], list[idx+1:]...)
		} else {
			list[idx]["users"] = out
			list[idx]["count"] = n
		}
	default:
		return raw
	}
	if list == nil {
		list = []map[string]interface{}{}
	}
	b, _ := json.Marshal(list)
	return b
}

// ── Files ─────────────────────────────────────────────────────────────────

func (h *historyCache) path(boardID string) string {
	sum := sha256.Sum256([]byte(boardID))
	return filepath.Join(h.root, h.scope, hex.EncodeToString(sum[:16])+".hist")
}

// boardLocked is a channel's kept history, read from its file the first
// time. A file that won't open (another account's, damaged) counts as none.
func (h *historyCache) boardLocked(boardID string) *histBoard {
	if b := h.boards[boardID]; b != nil {
		b.used = time.Now()
		return b
	}
	b := &histBoard{used: time.Now()}
	if raw, err := os.ReadFile(h.path(boardID)); err == nil {
		if err := h.open(raw, boardID, b); err != nil {
			log.Printf("history cache: %s: %v (starting again)", boardID, err)
			b.Runs = nil
		}
		var ok []*histRun
		for _, r := range b.Runs {
			if r != nil && len(r.Msgs) > 0 {
				ok = append(ok, r)
			}
		}
		b.Runs = ok
	}
	if len(h.boards) >= historyLoadedMax {
		h.evictLocked()
	}
	h.boards[boardID] = b
	return b
}

// evictLocked lets go of the channel used least recently (written first).
func (h *historyCache) evictLocked() {
	var oldest string
	var at time.Time
	for id, b := range h.boards {
		if oldest == "" || b.used.Before(at) {
			oldest, at = id, b.used
		}
	}
	if oldest == "" {
		return
	}
	if h.dirty[oldest] {
		h.writeLocked(oldest)
	}
	delete(h.boards, oldest)
}

func (h *historyCache) markLocked(boardID string) {
	h.dirty[boardID] = true
	if h.flushT == nil {
		h.flushT = time.AfterFunc(3*time.Second, h.flush)
	}
}

func (h *historyCache) flush() {
	h.mu.Lock()
	h.flushLocked()
	due := h.written > 16<<20
	if due {
		h.written = 0
	}
	h.mu.Unlock()
	if due {
		h.tidy()
	}
}

func (h *historyCache) flushLocked() {
	if h.flushT != nil {
		h.flushT.Stop()
		h.flushT = nil
	}
	for id := range h.dirty {
		h.writeLocked(id)
	}
	h.dirty = map[string]bool{}
}

func (h *historyCache) writeLocked(boardID string) {
	delete(h.dirty, boardID)
	b := h.boards[boardID]
	if b == nil || !h.on() {
		return
	}
	p := h.path(boardID)
	if len(b.Runs) == 0 {
		os.Remove(p)
		return
	}
	plain, err := json.Marshal(b)
	if err != nil {
		return
	}
	nonce := make([]byte, chacha20poly1305.NonceSizeX)
	rand.Read(nonce)
	out := append(append(append([]byte{}, historyMagic...), nonce...), h.aead.Seal(nil, nonce, plain, []byte(boardID))...)
	_ = os.MkdirAll(filepath.Dir(p), 0700)
	f, err := os.CreateTemp(filepath.Dir(p), "part-*")
	if err != nil {
		return
	}
	_, werr := f.Write(out)
	cerr := f.Close()
	if werr != nil || cerr != nil || os.Rename(f.Name(), p) != nil {
		os.Remove(f.Name())
		return
	}
	h.written += int64(len(out))
}

func (h *historyCache) open(raw []byte, boardID string, b *histBoard) error {
	n := len(historyMagic) + chacha20poly1305.NonceSizeX
	if len(raw) < n || string(raw[:len(historyMagic)]) != string(historyMagic) {
		return errors.New("not a history file")
	}
	plain, err := h.aead.Open(nil, raw[len(historyMagic):n], raw[n:], []byte(boardID))
	if err != nil {
		return errors.New("didn't open (another account's?)")
	}
	if err := json.Unmarshal(plain, b); err != nil {
		return fmt.Errorf("unreadable: %w", err)
	}
	return nil
}

// tidy removes the channels used least recently, across every account and
// server, until everything fits in four fifths of the limit.
func (h *historyCache) tidy() {
	h.mu.Lock()
	root, limit := h.root, h.limit
	h.mu.Unlock()
	if root == "" || limit <= 0 {
		return
	}
	type item struct {
		path string
		size int64
		used time.Time
	}
	var items []item
	var total int64
	_ = filepath.WalkDir(root, func(p string, d os.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return nil
		}
		if info, err := d.Info(); err == nil {
			items = append(items, item{p, info.Size(), info.ModTime()})
			total += info.Size()
		}
		return nil
	})
	if total <= limit {
		return
	}
	sort.Slice(items, func(a, b int) bool { return items[a].used.Before(items[b].used) })
	keep := limit / 5 * 4
	for _, it := range items {
		if total <= keep {
			break
		}
		if os.Remove(it.path) == nil {
			total -= it.size
		}
	}
	// Channels in memory whose file just went are written again when next
	// changed; until then they're still served from memory.
}

// ── Little helpers ────────────────────────────────────────────────────────

func wires(ms []histMsg) []wireMessage {
	out := make([]wireMessage, len(ms))
	for i, m := range ms {
		out[i] = m.wireMessage
	}
	return out
}

func minID(page []wireMessage) string {
	lo := page[0].ID
	for _, w := range page[1:] {
		if w.ID < lo {
			lo = w.ID
		}
	}
	return lo
}

func dirSize(dir string) int64 {
	if dir == "" {
		return 0
	}
	var n int64
	_ = filepath.WalkDir(dir, func(_ string, d os.DirEntry, err error) error {
		if err == nil && !d.IsDir() {
			if info, err := d.Info(); err == nil {
				n += info.Size()
			}
		}
		return nil
	})
	return n
}
