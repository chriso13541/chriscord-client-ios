package chriscord

// stream.go — playing encrypted videos without downloading them first.
//
// Same idea as the desktop's serveE2EEFile: a small HTTP server on
// 127.0.0.1 answers the player's Range requests by fetching just the
// encrypted chunks that cover them and decrypting those. So AVPlayer
// starts at once and can seek anywhere in a 141 MB video.
//
// Each file gets an unguessable URL (other apps on the phone can reach
// localhost too), and the server only listens on the loopback address.
//
// On a phone the network under a download can change or vanish at any
// moment, so (copyPlain):
//   - chunks already fetched come from the phone (chunkcache.go);
//   - every fetch has timeouts, and one that goes quiet for fetchStall is
//     dropped rather than left hanging;
//   - a fetch that fails or breaks off is retried from the chunk it got to
//     (straight away when the network changes, else with a short back-off)
//     for up to fetchPatience, so a switch from Wi-Fi to mobile data is a
//     pause in the video, not a dead player.

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/chacha20poly1305"
)

// (Variables so the tests can shorten them.)
var (
	// How long one read keeps trying to fetch a piece of a file while the
	// network won't deliver it, before giving up.
	fetchPatience = 45 * time.Second
	// A fetch that delivers nothing for this long is taken for dead.
	fetchStall = 15 * time.Second
)

// Downloads: timeouts on connecting and on the server answering, and
// cleared when the network changes (netwatch.go). No overall limit — a big
// video takes as long as it takes — but stalls fail (stallReader).
var downloadHTTP = &http.Client{Transport: downloadTransport}

type streamServer struct {
	mu     sync.Mutex
	ln     net.Listener
	port   int               // kept, so URLs already handed out work again after a restart
	tokens map[string]string // url token → file id
	byID   map[string]string // file id → token
}

// StreamURL is a local http:// URL that plays (or shows) the attachment
// with this id, decrypting as it goes. Give it to AVPlayer.
func (c *Client) StreamURL(id string) (string, error) {
	if _, ok := c.files.get(id); !ok {
		return "", errors.New("that file isn't available — reopen the channel")
	}
	s := &c.stream
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.ln == nil {
		// The same port as before if it's free: iOS can close the listener
		// while the app's in the background, and a player may still hold a
		// URL from before.
		var ln net.Listener
		var err error
		if s.port != 0 {
			ln, err = net.Listen("tcp", fmt.Sprintf("127.0.0.1:%d", s.port))
		}
		if ln == nil {
			ln, err = net.Listen("tcp", "127.0.0.1:0")
		}
		if err != nil {
			return "", err
		}
		s.ln = ln
		s.port = ln.Addr().(*net.TCPAddr).Port
		if s.tokens == nil {
			s.tokens, s.byID = map[string]string{}, map[string]string{}
		}
		go func() {
			err := http.Serve(ln, http.HandlerFunc(c.serveStream))
			log.Printf("stream server stopped: %v", err)
			s.mu.Lock()
			if s.ln == ln {
				s.ln = nil // made again on the next StreamURL (e.g. after iOS closed it)
			}
			s.mu.Unlock()
		}()
	}
	tok := s.byID[id]
	if tok == "" {
		b := make([]byte, 24)
		rand.Read(b)
		tok = hex.EncodeToString(b)
		s.tokens[tok], s.byID[id] = id, tok
	}
	// The name on the end lets AVPlayer guess the type from the extension.
	e, _ := c.files.get(id)
	return fmt.Sprintf("http://%s/f/%s/file%s", s.ln.Addr().String(), tok, e.ext), nil
}

func (c *Client) serveStream(w http.ResponseWriter, r *http.Request) {
	parts := strings.Split(strings.TrimPrefix(r.URL.Path, "/f/"), "/")
	c.stream.mu.Lock()
	id := c.stream.tokens[parts[0]]
	c.stream.mu.Unlock()
	e, ok := c.files.get(id)
	if id == "" || !ok || e.aead == nil || e.size < 0 {
		http.NotFound(w, r)
		return
	}
	size := e.size
	from, to, ranged := parseRange(r.Header.Get("Range"), size)
	if !ranged {
		from, to = 0, size-1
	}
	// Answer the whole range asked for: AVPlayer, unlike Chromium, doesn't
	// cope with a shorter answer. Decryption streams, so memory stays flat,
	// and when the player has enough it hangs up and we stop.
	h := w.Header()
	if e.mime != "" {
		h.Set("Content-Type", e.mime)
	}
	h.Set("Accept-Ranges", "bytes")
	if size == 0 {
		h.Set("Content-Length", "0")
		w.WriteHeader(http.StatusOK)
		return
	}
	// The answer starts at once (the size is known), and the bytes follow
	// as they're fetched: AVPlayer waits for a slow body far more patiently
	// than for headers, so a network change mid-video is a buffering pause.
	h.Set("Content-Length", strconv.FormatInt(to-from+1, 10))
	if ranged {
		h.Set("Content-Range", fmt.Sprintf("bytes %d-%d/%d", from, to, size))
		w.WriteHeader(http.StatusPartialContent)
	} else {
		w.WriteHeader(http.StatusOK)
	}
	if r.Method == http.MethodHead {
		return
	}
	pw := &playerWriter{w: w}
	if err := c.copyPlain(r.Context(), pw, e, from, to); err != nil {
		if r.Context().Err() == nil && !pw.failed {
			log.Printf("stream %s: %v", e.url, err)
		}
		// Headers are gone already. Breaking the connection (rather than
		// ending the body early) tells the player the answer was cut
		// short, so it asks again instead of taking it as the file's end.
		panic(http.ErrAbortHandler)
	}
}

// playerWriter notes when the player's end failed (it hung up, which is
// normal: it has enough, or it's seeking).
type playerWriter struct {
	w      io.Writer
	failed bool
}

func (p *playerWriter) Write(b []byte) (int, error) {
	n, err := p.w.Write(b)
	if err != nil {
		p.failed = true
	}
	return n, err
}

// copyPlain writes plaintext bytes from..to of an encrypted attachment.
// Chunks come from the phone when they're kept there, the rest from the
// server — fetched in runs, retried where they broke off — and are kept
// as they arrive.
func (c *Client) copyPlain(ctx context.Context, dst io.Writer, e fileEntry, from, to int64) error {
	return c.copyPlainKeeping(ctx, dst, e, from, to, true)
}

// copyPlainKeeping is copyPlain, with keep saying whether fetched chunks
// are kept. A whole download (SaveFile) doesn't keep them: the app keeps
// the opened file instead, and keeping both wrote every picture twice.
func (c *Client) copyPlainKeeping(ctx context.Context, dst io.Writer, e fileEntry, from, to int64, keep bool) error {
	first, last := from/fileChunk, to/fileChunk
	total := fileChunks(e.size)
	key := c.cacheKey(e.url)
	c.chunks.touch(key)
	buf := make([]byte, fileChunk+chacha20poly1305.Overhead)
	plain := make([]byte, 0, fileChunk)
	var body io.ReadCloser
	var at, end int64 // the chunk the open fetch is at, and the last it covers
	defer func() {
		if body != nil {
			body.Close()
		}
	}()
	var retry retrier
	for i := first; i <= last; {
		ct := buf[:chunkPlainLen(e.size, i)+chacha20poly1305.Overhead]
		nonce := chunkNonce(i, i == total-1)
		var err error
		if body == nil && c.chunks.read(key, i, ct) {
			if plain, err = e.aead.Open(plain[:0], nonce, ct, nil); err != nil {
				c.chunks.drop(key, i) // damaged: fetch it again
				continue
			}
		} else {
			if body == nil || at != i {
				if body != nil {
					body.Close()
					body = nil
				}
				// The run of chunks from here that aren't kept yet.
				end = i
				for end < last && !c.chunks.has(key, end+1) {
					end++
				}
				if body, err = c.fetchChunks(ctx, e, i, end); err != nil {
					body = nil
					if werr := retry.wait(ctx, err); werr != nil {
						return werr
					}
					continue
				}
				at = i
			}
			if _, err = io.ReadFull(body, ct); err != nil {
				body.Close()
				body = nil
				if werr := retry.wait(ctx, fmt.Errorf("reading chunk %d: %w", i, err)); werr != nil {
					return werr
				}
				continue
			}
			at++
			if at > end {
				body.Close()
				body = nil
			}
			if plain, err = e.aead.Open(plain[:0], nonce, ct, nil); err != nil {
				return fmt.Errorf("chunk %d didn't decrypt (tampered with?)", i)
			}
			if keep {
				c.chunks.put(key, i, ct)
			}
		}
		retry.ok()
		start, stop := i*fileChunk, i*fileChunk+int64(len(plain))
		lo, hi := max(start, from), min(stop, to+1)
		if lo < hi {
			if _, err := dst.Write(plain[lo-start : hi-start]); err != nil {
				return err
			}
		}
		i++
	}
	return nil
}

// fetchChunks fetches encrypted chunks first..last of an attachment.
func (c *Client) fetchChunks(ctx context.Context, e fileEntry, first, last int64) (io.ReadCloser, error) {
	stride := int64(fileChunk + chacha20poly1305.Overhead)
	from := fileHeaderLen + first*stride
	to := min(fileHeaderLen+(last+1)*stride, fileCipherSize(e.size)) - 1
	return c.fetchRange(ctx, e.url, from, to)
}

func fileCipherSize(size int64) int64 {
	return fileHeaderLen + size + chacha20poly1305.Overhead*fileChunks(size)
}

// fetchRange gets bytes from..to (inclusive) of a blob on the server. The
// session is read fresh each time, so a retry after the app signed in
// again uses the new one.
func (c *Client) fetchRange(ctx context.Context, path string, from, to int64) (io.ReadCloser, error) {
	c.mu.Lock()
	domain, token := c.domain, c.token
	c.mu.Unlock()
	if domain == "" {
		return nil, errors.New("not connected")
	}
	ctx, cancel := context.WithCancel(ctx)
	req, err := http.NewRequestWithContext(ctx, "GET", normaliseHTTP(domain)+path, nil)
	if err != nil {
		cancel()
		return nil, err
	}
	req.Header.Set("X-Session-Token", token)
	req.Header.Set("Range", fmt.Sprintf("bytes=%d-%d", from, to))
	resp, err := downloadHTTP.Do(req)
	if err != nil {
		cancel()
		return nil, err
	}
	body := newStallReader(resp.Body, cancel, fetchStall)
	switch resp.StatusCode {
	case http.StatusPartialContent:
		return body, nil
	case http.StatusOK: // no Range support: skip to the start
		if _, err := io.CopyN(io.Discard, body, from); err != nil {
			body.Close()
			return nil, err
		}
		return body, nil
	default:
		body.Close()
		return nil, &httpError{resp.StatusCode, fmt.Sprintf("HTTP %d", resp.StatusCode)}
	}
}

// stallReader gives up on a download that stops delivering: a read that
// waits longer than wait for bytes cancels the request. Only time spent
// waiting in Read counts, so a player that's simply not asking for more
// yet doesn't look like a stall.
type stallReader struct {
	rc     io.ReadCloser
	cancel context.CancelFunc
	timer  *time.Timer
	wait   time.Duration
}

func newStallReader(rc io.ReadCloser, cancel context.CancelFunc, wait time.Duration) *stallReader {
	t := time.AfterFunc(time.Hour, cancel)
	t.Stop()
	return &stallReader{rc: rc, cancel: cancel, timer: t, wait: wait}
}

func (s *stallReader) Read(p []byte) (int, error) {
	s.timer.Reset(s.wait)
	n, err := s.rc.Read(p)
	s.timer.Stop()
	return n, err
}

func (s *stallReader) Close() error {
	s.timer.Stop()
	s.cancel()
	return s.rc.Close()
}

// retrier paces retries of a failing fetch: soon at first, backing off to
// 4 s, at once when the network changes, and giving up after
// fetchPatience without any progress.
type retrier struct {
	since time.Time
	n     int
}

func (r *retrier) ok() { r.since, r.n = time.Time{}, 0 }

// wait returns nil when it's time to try again, or the error to give up with.
func (r *retrier) wait(ctx context.Context, err error) error {
	if ctx.Err() != nil {
		return ctx.Err()
	}
	if !retryable(err) {
		return err
	}
	now := time.Now()
	if r.since.IsZero() {
		r.since = now
	}
	if now.Sub(r.since) > fetchPatience {
		return err
	}
	d := min(time.Duration(250<<min(r.n, 4))*time.Millisecond, 4*time.Second)
	r.n++
	log.Printf("download: %v — trying again in %v", err, d)
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-t.C:
	case <-networkWoke():
	}
	return nil
}

// retryable: whether trying the same fetch again could work. The server
// saying no for good (gone, forbidden) can't; anything about the network
// can, and so can a session that's being renewed (401) or a busy server.
func retryable(err error) bool {
	var he *httpError
	if errors.As(err, &he) {
		return he.code == 401 || he.code == 408 || he.code == 429 || he.code >= 500
	}
	return true
}

// decryptChunks writes plaintext bytes from..to of chunks first..last
// (the desktop's function of the same name).
func decryptChunks(dst io.Writer, src io.Reader, aead interface {
	Open(dst, nonce, ciphertext, additionalData []byte) ([]byte, error)
}, size, first, last, from, to int64) error {
	total := fileChunks(size)
	buf := make([]byte, fileChunk+chacha20poly1305.Overhead)
	plain := make([]byte, 0, fileChunk)
	for i := first; i <= last; i++ {
		ct := buf[:chunkPlainLen(size, i)+chacha20poly1305.Overhead]
		if _, err := io.ReadFull(src, ct); err != nil {
			return fmt.Errorf("reading chunk %d: %w", i, err)
		}
		var err error
		plain, err = aead.Open(plain[:0], chunkNonce(i, i == total-1), ct, nil)
		if err != nil {
			return fmt.Errorf("chunk %d didn't decrypt (tampered with?)", i)
		}
		start, end := i*fileChunk, i*fileChunk+int64(len(plain))
		lo, hi := max(start, from), min(end, to+1)
		if lo < hi {
			if _, err := dst.Write(plain[lo-start : hi-start]); err != nil {
				return err
			}
		}
	}
	return nil
}

func parseRange(h string, size int64) (from, to int64, ok bool) {
	spec, found := strings.CutPrefix(strings.TrimSpace(h), "bytes=")
	if !found || strings.Contains(spec, ",") || size <= 0 {
		return 0, 0, false
	}
	a, b, found := strings.Cut(spec, "-")
	if !found {
		return 0, 0, false
	}
	switch {
	case a == "" && b != "":
		n, err := strconv.ParseInt(b, 10, 64)
		if err != nil || n <= 0 {
			return 0, 0, false
		}
		return max(size-n, 0), size - 1, true
	case a != "":
		f, err := strconv.ParseInt(a, 10, 64)
		if err != nil || f < 0 || f >= size {
			return 0, 0, false
		}
		t := size - 1
		if b != "" {
			if v, err := strconv.ParseInt(b, 10, 64); err == nil && v < t {
				t = v
			}
		}
		if t < f {
			return 0, 0, false
		}
		return f, t, true
	}
	return 0, 0, false
}
