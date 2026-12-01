package chriscord

// search.go — searching messages the server can't read, like the
// desktop's search.go: the server narrows things down by what it can still
// see (which channel, who sent it, whether it has attachments, when) and
// hands over pages of messages newest first (/api/search/scan); the phone
// decrypts them and matches the words. Same matching rules as the desktop:
// every word must appear and every "quoted phrase" in a row — whole words,
// ignoring case and accents.
//
// One search runs at a time. StartSearch sets it up; each SearchMore does
// a little (~0.7s, or until it has enough matches) and reports how far
// back it's got, so the app can show progress and ask for more as you
// scroll. (The desktop also keeps a local copy of the history to search
// first; the phone doesn't yet, so every search goes to the server.)

import (
	"context"
	"encoding/json"
	"errors"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode"

	"golang.org/x/text/unicode/norm"
)

const (
	searchPageSize = 500
	searchStepTime = 700 * time.Millisecond
)

type searchQuery struct {
	words   []string
	phrases [][]string
}

func (q searchQuery) empty() bool { return len(q.words) == 0 && len(q.phrases) == 0 }

// parseQuery: the desktop's — words, and "quoted phrases".
func parseQuery(text string) searchQuery {
	var q searchQuery
	rest := text
	for {
		rest = strings.TrimLeft(rest, " \t\r\n")
		if rest == "" {
			return q
		}
		var piece string
		quoted := false
		if after, ok := strings.CutPrefix(rest, `"`); ok {
			quoted = true
			if end := strings.IndexByte(after, '"'); end >= 0 {
				piece, rest = after[:end], after[end+1:]
			} else {
				piece, rest = after, ""
			}
		} else {
			end := strings.IndexFunc(rest, unicode.IsSpace)
			if end < 0 {
				end = len(rest)
			}
			piece, rest = rest[:end], rest[end:]
		}
		toks := searchTokens(piece)
		switch {
		case len(toks) == 0:
		case quoted && len(toks) > 1:
			q.phrases = append(q.phrases, toks)
		default:
			q.words = append(q.words, toks...)
		}
	}
}

// searchTokens splits text into lowercase, accent-free words (the
// desktop's tokens()).
func searchTokens(s string) []string {
	var out []string
	var b strings.Builder
	flush := func() {
		if b.Len() > 0 {
			out = append(out, b.String())
			b.Reset()
		}
	}
	for _, r := range norm.NFD.String(s) {
		switch {
		case unicode.Is(unicode.Mn, r):
		case unicode.IsLetter(r) || unicode.IsDigit(r):
			b.WriteRune(unicode.ToLower(r))
		default:
			flush()
		}
	}
	flush()
	return out
}

func foldWords(s string) string {
	toks := searchTokens(s)
	if len(toks) == 0 {
		return ""
	}
	return " " + strings.Join(toks, " ") + " "
}

// matches: the desktop's histRec.matches, for a decrypted message.
func (q searchQuery) matches(m message, has []string) bool {
	if m.E2EE == "locked" || m.E2EE == "error" {
		return false
	}
	parts := []string{m.Content}
	var file, image, video, audio bool
	for _, a := range m.Attachments {
		parts = append(parts, a.Name)
		file = true
		switch {
		case strings.HasPrefix(a.Mime, "image/"):
			image = true
		case strings.HasPrefix(a.Mime, "video/"):
			video = true
		case strings.HasPrefix(a.Mime, "audio/"):
			audio = true
		}
	}
	lc := strings.ToLower(m.Content)
	link := strings.Contains(lc, "http://") || strings.Contains(lc, "https://")
	for _, k := range has {
		ok := false
		switch k {
		case "link":
			ok = link
		case "file", "attachment":
			ok = file
		case "image":
			ok = image
		case "video":
			ok = video
		case "audio", "sound":
			ok = audio
		}
		if !ok {
			return false
		}
	}
	x := foldWords(strings.Join(parts, "\n"))
	for _, w := range q.words {
		if !strings.Contains(x, " "+w+" ") {
			return false
		}
	}
	for _, p := range q.phrases {
		if !strings.Contains(x, " "+strings.Join(p, " ")+" ") {
			return false
		}
	}
	return true
}

// ── Running a search ──────────────────────────────────────────────────────

type searchRun struct {
	id      int
	q       searchQuery
	has     []string
	filters url.Values
	cursor  string
	pending []searchHit // fetched and opened, not looked at yet
	done    bool

	searched int
	total    int
	oldest   string
}

type searchHit struct {
	message
	BoardName string `json:"board_name"`
}

type searchState struct {
	mu     sync.Mutex
	run    *searchRun
	seq    int
	cancel context.CancelFunc
}

// StartSearch sets up a new search and returns its id (pass it to
// SearchMore). text: words and "quoted phrases"; from: a username; has:
// comma-separated link/image/video/audio/file; inBoard: a channel id.
// Any can be "". Searching for nothing but filters is fine.
func (c *Client) StartSearch(text, from, has, inBoard string) (string, error) {
	q := parseQuery(text)
	var hasList []string
	for _, h := range strings.Split(has, ",") {
		if h = strings.ToLower(strings.TrimSpace(h)); h != "" {
			hasList = append(hasList, h)
		}
	}
	if q.empty() && len(hasList) == 0 && strings.TrimSpace(from) == "" {
		return "", errors.New("type something to search for")
	}
	v := url.Values{}
	for k, val := range map[string]string{"from": strings.TrimSpace(from), "has": strings.Join(hasList, ","), "in": inBoard} {
		if val != "" {
			v.Set(k, val)
		}
	}
	s := &c.search
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.cancel != nil {
		s.cancel()
		s.cancel = nil
	}
	s.seq++
	s.run = &searchRun{id: s.seq, q: q, has: hasList, filters: v, total: -1}
	return strconv.Itoa(s.seq), nil
}

// SearchMore carries on search searchID until it has about want new matches,
// it's searched everything, or ~0.7s have passed. Returns JSON
// {"results":[message + "board_name"], "done", "searched", "total" (-1 if
// unknown), "oldest_at"}. Blocks: call it off the main thread.
func (c *Client) SearchMore(searchID string, want int) (string, error) {
	id, _ := strconv.Atoi(searchID)
	s := &c.search
	s.mu.Lock()
	run := s.run
	if run == nil || run.id != id {
		s.mu.Unlock()
		return "", errors.New("that search was replaced by a newer one")
	}
	ctx, cancel := context.WithCancel(context.Background())
	s.cancel = cancel
	s.mu.Unlock()
	defer cancel()

	if want <= 0 {
		want = 25
	}
	start := time.Now()
	found := []searchHit{}
	for len(found) < want && time.Since(start) < searchStepTime {
		if ctx.Err() != nil {
			return "", errors.New("search stopped")
		}
		if len(run.pending) == 0 {
			if run.done {
				break
			}
			if err := c.searchFetch(ctx, run); err != nil {
				return "", err
			}
			continue
		}
		h := run.pending[0]
		run.pending = run.pending[1:]
		run.searched++
		run.oldest = h.CreatedAt
		if run.q.matches(h.message, run.has) {
			found = append(found, h)
		}
	}
	out, _ := json.Marshal(map[string]interface{}{
		"results": found, "done": run.done && len(run.pending) == 0,
		"searched": run.searched, "total": run.total, "oldest_at": run.oldest,
	})
	return string(out), nil
}

// StopSearch stops the search that's running (if any).
func (c *Client) StopSearch() {
	s := &c.search
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.cancel != nil {
		s.cancel()
		s.cancel = nil
	}
	s.run = nil
}

func (c *Client) searchFetch(ctx context.Context, run *searchRun) error {
	v := url.Values{}
	for k, val := range run.filters {
		v[k] = val
	}
	v.Set("limit", strconv.Itoa(searchPageSize))
	if run.cursor != "" {
		v.Set("cursor", run.cursor)
	}
	var resp struct {
		Messages []struct {
			wireMessage
			BoardName string `json:"board_name"`
		} `json:"messages"`
		Next  *string `json:"next"`
		Total *int    `json:"total"`
	}
	if err := c.callCtx(ctx, "GET", "/api/search/scan?"+v.Encode(), nil, &resp); err != nil {
		return err
	}
	if resp.Total != nil && run.total < 0 {
		run.total = *resp.Total
	}
	for _, m := range resp.Messages {
		run.pending = append(run.pending, searchHit{message: c.e2.open(m.wireMessage), BoardName: m.BoardName})
	}
	if resp.Next == nil || *resp.Next == "" || len(resp.Messages) == 0 {
		run.done = true
	} else {
		run.cursor = *resp.Next
	}
	return nil
}

// SearchAuthors is everyone who's written in a channel you can read —
// including people whose history was imported from Discord and who aren't
// members — plus every member, most recent writers first (for "from:").
// JSON {"authors":[{"username","messages","last_at","imported","member"}]}.
func (c *Client) SearchAuthors() (string, error) {
	var raw json.RawMessage
	if err := c.call("GET", "/api/search/authors", nil, &raw); err != nil {
		return "", err
	}
	return string(raw), nil
}
