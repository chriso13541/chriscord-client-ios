package chriscord

// Message history kept on the phone (historycache.go), against a pretend
// server that pages like the real one.

import (
	"crypto/ed25519"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// fakeBoard is a channel on a pretend server: messages m0000…, paged like
// the real one (50 before a cursor, oldest first).
type fakeBoard struct {
	mu      sync.Mutex
	msgs    []wireMessage
	gets    atomic.Int32
	befores []string
}

func newFakeBoard(n int) *fakeBoard {
	f := &fakeBoard{}
	for i := 0; i < n; i++ {
		f.msgs = append(f.msgs, wireMessage{ID: fmt.Sprintf("m%04d", i), BoardID: "b", Username: "u", Content: fmt.Sprintf("text %d", i)})
	}
	return f
}

func (f *fakeBoard) page(before string) []wireMessage {
	f.mu.Lock()
	defer f.mu.Unlock()
	var older []wireMessage
	for _, m := range f.msgs {
		if before == "" || m.ID < before {
			older = append(older, m)
		}
	}
	if len(older) > historyPage {
		older = older[len(older)-historyPage:]
	}
	return append([]wireMessage{}, older...)
}

func (f *fakeBoard) serve(w http.ResponseWriter, r *http.Request) {
	f.gets.Add(1)
	b := r.URL.Query().Get("before")
	f.mu.Lock()
	f.befores = append(f.befores, b)
	f.mu.Unlock()
	json.NewEncoder(w).Encode(f.page(b))
}

type kindRecorder struct {
	mu sync.Mutex
	k  []string
}

func (r *kindRecorder) OnEvent(kind, _ string) {
	r.mu.Lock()
	r.k = append(r.k, kind)
	r.mu.Unlock()
}

func (r *kindRecorder) kinds() []string {
	r.mu.Lock()
	defer r.mu.Unlock()
	return append([]string{}, r.k...)
}

func histClient(t *testing.T, root, srv string, seed byte) *Client {
	c := NewClient("")
	c.domain = srv
	c.SetHistoryCacheDir(root)
	c.SetHistoryPolicy(true, 50, 1, 600)
	s := make([]byte, 32)
	s[0] = seed
	priv := ed25519.NewKeyFromSeed(s)
	c.hist.begin(srv, &identity{idHex: fmt.Sprintf("id%d", seed), idPriv: priv})
	return c
}

type olderPage struct {
	Messages []message `json:"messages"`
	AtStart  bool      `json:"at_start"`
	Cached   bool      `json:"cached"`
}

func older(t *testing.T, c *Client, before string) olderPage {
	t.Helper()
	js, err := c.OlderPage("b", before)
	if err != nil {
		t.Fatal(err)
	}
	var p olderPage
	json.Unmarshal([]byte(js), &p)
	return p
}

func ids(ms []message) string {
	if len(ms) == 0 {
		return "[]"
	}
	return ms[0].ID + ".." + ms[len(ms)-1].ID
}

func waitIdle(c *Client) {
	for i := 0; i < 200; i++ {
		c.hist.mu.Lock()
		busy := len(c.hist.busy)
		c.hist.mu.Unlock()
		if busy == 0 {
			time.Sleep(20 * time.Millisecond)
			c.hist.mu.Lock()
			busy = len(c.hist.busy)
			c.hist.mu.Unlock()
			if busy == 0 {
				return
			}
		}
		time.Sleep(10 * time.Millisecond)
	}
}

// Scrolling up: the first older page comes from the server, the next one
// was fetched ahead and comes from the phone, and the channel's start is known.
func TestHistoryScrollUpPrefetches(t *testing.T) {
	f := newFakeBoard(180)
	srv := httptest.NewServer(http.HandlerFunc(f.serve))
	defer srv.Close()
	c := histClient(t, t.TempDir(), srv.URL, 1)
	if joined := c.hist.storeLatest("b", f.page("")); joined {
		t.Fatal("joined nothing")
	}
	p := older(t, c, "m0130")
	if p.Cached || ids(p.Messages) != "m0080..m0129" || p.AtStart {
		t.Fatalf("first: %+v %s", p.Cached, ids(p.Messages))
	}
	waitIdle(c)
	p = older(t, c, "m0080")
	if !p.Cached || ids(p.Messages) != "m0030..m0079" {
		t.Fatalf("second (prefetched): cached %v %s", p.Cached, ids(p.Messages))
	}
	waitIdle(c)
	p = older(t, c, "m0030")
	if !p.Cached || ids(p.Messages) != "m0000..m0029" || !p.AtStart {
		t.Fatalf("third: cached %v %s start %v", p.Cached, ids(p.Messages), p.AtStart)
	}
	p = older(t, c, "m0000")
	if !p.Cached || len(p.Messages) != 0 || !p.AtStart {
		t.Fatalf("before the first: %+v", p)
	}
	if n := f.gets.Load(); n != 3 {
		t.Fatalf("%d fetches, want 3 (one page, then two ahead)", n)
	}
}

// Kept history survives a restart, opens only with the same account, and
// is shown on opening the channel.
func TestHistoryPersistsPerAccount(t *testing.T) {
	f := newFakeBoard(120)
	srv := httptest.NewServer(http.HandlerFunc(f.serve))
	defer srv.Close()
	root := t.TempDir()
	c := histClient(t, root, srv.URL, 1)
	c.hist.storeLatest("b", f.page(""))
	older(t, c, "m0070")
	waitIdle(c)
	c.FlushCaches()

	c2 := histClient(t, root, srv.URL, 1)
	msgs, atStart, ok := c2.hist.latest("b")
	if !ok || len(msgs) != 50 || msgs[49].ID != "m0119" || atStart {
		t.Fatalf("latest after restart: ok %v %d", ok, len(msgs))
	}
	before := f.gets.Load()
	if p := older(t, c2, "m0070"); !p.Cached || ids(p.Messages) != "m0020..m0069" {
		t.Fatalf("older after restart: %v %s", p.Cached, ids(p.Messages))
	}
	if f.gets.Load() != before {
		t.Fatal("went to the server")
	}

	other := histClient(t, root, srv.URL, 2)
	if _, _, ok := other.hist.latest("b"); ok {
		t.Fatal("another account read it")
	}
}

// The server's latest page joins on to what's kept when they overlap; a
// gap (more new messages than a page) isn't papered over.
func TestHistoryJoinsAndGaps(t *testing.T) {
	f := newFakeBoard(100)
	srv := httptest.NewServer(http.HandlerFunc(f.serve))
	defer srv.Close()
	c := histClient(t, t.TempDir(), srv.URL, 1)
	c.hist.storeLatest("b", f.page(""))
	// 20 more messages while away: overlaps.
	f.mu.Lock()
	for i := 100; i < 120; i++ {
		f.msgs = append(f.msgs, wireMessage{ID: fmt.Sprintf("m%04d", i), BoardID: "b"})
	}
	f.mu.Unlock()
	if !c.hist.storeLatest("b", f.page("")) {
		t.Fatal("should join")
	}
	if r := c.hist.boards["b"].Runs; len(r) != 1 || r[0].first() != "m0050" || r[0].last() != "m0119" {
		t.Fatalf("joined run: %d runs", len(r))
	}
	// Only 20 kept before m0070 (not a page, not the start): fetched, and joined on.
	if p := older(t, c, "m0070"); p.Cached || ids(p.Messages) != "m0020..m0069" {
		t.Fatalf("partly kept: %v %s", p.Cached, ids(p.Messages))
	}
	waitIdle(c)
	if r := c.hist.boards["b"].Runs; len(r) != 1 || !r[0].AtStart {
		t.Fatalf("after fetching back to the start: %d runs", len(r))
	}
	// 200 more: a gap.
	f.mu.Lock()
	for i := 120; i < 320; i++ {
		f.msgs = append(f.msgs, wireMessage{ID: fmt.Sprintf("m%04d", i), BoardID: "b"})
	}
	f.mu.Unlock()
	if c.hist.storeLatest("b", f.page("")) {
		t.Fatal("a gap isn't joined")
	}
	if n := len(c.hist.boards["b"].Runs); n != 2 {
		t.Fatalf("%d runs, want 2", n)
	}
	// Scrolling up from the new page fetches (it isn't known what's between).
	if p := older(t, c, "m0270"); p.Cached {
		t.Fatal("served across a gap")
	}
}

// Deleted on the server while the phone wasn't looking: fetching that
// stretch again removes it.
func TestHistoryServerIsTheTruth(t *testing.T) {
	f := newFakeBoard(150)
	srv := httptest.NewServer(http.HandlerFunc(f.serve))
	defer srv.Close()
	c := histClient(t, t.TempDir(), srv.URL, 1)
	rec := &kindRecorder{}
	c.SetHandler(rec)
	c.hist.storeLatest("b", f.page(""))
	older(t, c, "m0100")
	waitIdle(c)
	f.mu.Lock()
	f.msgs = append(f.msgs[:60:60], f.msgs[61:]...) // m0060 deleted
	f.msgs[70].Content = "edited"                   // m0071
	f.mu.Unlock()
	c.recheckOlder("b", "m0100")
	r, i := c.hist.boards["b"].locate("m0060")
	if r != nil {
		t.Fatalf("deleted message still kept at %d", i)
	}
	r, i = c.hist.boards["b"].locate("m0071")
	if r == nil || r.Msgs[i].Content != "edited" {
		t.Fatal("edit not kept")
	}
	if !strings.Contains(strings.Join(rec.kinds(), ","), "history_refresh") {
		t.Fatal("no refresh event")
	}
}

// While connected, live messages, edits, deletions and reactions keep it current.
func TestHistoryLiveUpdates(t *testing.T) {
	f := newFakeBoard(60)
	srv := httptest.NewServer(http.HandlerFunc(f.serve))
	defer srv.Close()
	c := histClient(t, t.TempDir(), srv.URL, 1)
	c.hist.storeLatest("b", f.page(""))
	c.hist.live(wireMessage{ID: "m0060", BoardID: "b", Content: "new"})
	c.hist.live(wireMessage{ID: "m0061", BoardID: "b", Content: "newer"})
	msgs, _, _ := c.hist.latest("b")
	if msgs[len(msgs)-1].ID != "m0061" {
		t.Fatalf("live: last %s", msgs[len(msgs)-1].ID)
	}
	c.hist.edited("b", "m0060", "changed")
	c.hist.deleted("b", "m0061")
	c.hist.reacted("b", "m0055", "👍", "ann", true)
	c.hist.reacted("b", "m0055", "👍", "bob", true)
	c.hist.reacted("b", "m0055", "👍", "ann", false)
	c.hist.pinned("b", "m0050", true)
	b := c.hist.boards["b"]
	r, i := b.locate("m0060")
	if r.Msgs[i].Content != "changed" || !r.Msgs[i].Edited {
		t.Fatal("edit")
	}
	if r, _ := b.locate("m0061"); r != nil {
		t.Fatal("delete")
	}
	r, i = b.locate("m0055")
	if got := string(r.Msgs[i].Reactions); got != `[{"count":1,"emoji":"👍","users":["bob"]}]` {
		t.Fatalf("reactions %s", got)
	}
	r, i = b.locate("m0050")
	if !r.Msgs[i].Pinned {
		t.Fatal("pin")
	}
	// After a reconnect the live end isn't trusted until the next latest page.
	c.hist.begin(srv.URL, &identity{idHex: "id1", idPriv: ed25519.NewKeyFromSeed(append([]byte{1}, make([]byte, 31)...))})
	c.hist.live(wireMessage{ID: "m0099", BoardID: "b"})
	if r, _ := c.hist.boards["b"].locate("m0099"); r != nil {
		t.Fatal("appended across a reconnect")
	}
}

// Off: nothing kept, everything from the server.
func TestHistoryOff(t *testing.T) {
	f := newFakeBoard(120)
	srv := httptest.NewServer(http.HandlerFunc(f.serve))
	defer srv.Close()
	c := histClient(t, t.TempDir(), srv.URL, 1)
	c.SetHistoryPolicy(false, 50, 2, 0)
	c.hist.storeLatest("b", f.page(""))
	if p := older(t, c, "m0070"); p.Cached || ids(p.Messages) != "m0020..m0069" {
		t.Fatalf("%+v", p)
	}
	if p := older(t, c, "m0070"); p.Cached {
		t.Fatal("kept while off")
	}
}

func TestTrim(t *testing.T) {
	b := &histBoard{}
	var r histRun
	for i := 0; i < historyBoardMax+100; i++ {
		r.Msgs = append(r.Msgs, histMsg{wireMessage: wireMessage{ID: fmt.Sprintf("m%05d", i)}})
	}
	r.AtStart = true
	b.Runs = []*histRun{&r}
	(&historyCache{}).trimLocked(b)
	if b.count() != historyBoardMax || b.Runs[0].AtStart || b.Runs[0].first() != "m00100" {
		t.Fatal("trim")
	}
}
