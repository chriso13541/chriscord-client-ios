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

import (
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
	"syscall"

	"golang.org/x/crypto/chacha20poly1305"
)

type streamServer struct {
	mu     sync.Mutex
	ln     net.Listener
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
		ln, err := net.Listen("tcp", "127.0.0.1:0")
		if err != nil {
			return "", err
		}
		s.ln = ln
		s.tokens, s.byID = map[string]string{}, map[string]string{}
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
	first, last := from/fileChunk, to/fileChunk
	stride := int64(fileChunk + chacha20poly1305.Overhead)
	cStart := fileHeaderLen + first*stride
	cEnd := min(fileHeaderLen+(last+1)*stride, fileCipherSize(size)) - 1
	body, err := c.fetchRange(e.url, cStart, cEnd)
	if err != nil {
		log.Printf("stream %s: %v", e.url, err)
		http.Error(w, "couldn't fetch the file", http.StatusBadGateway)
		return
	}
	defer body.Close()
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
	if err := decryptChunks(w, body, e.aead, size, first, last, from, to); err != nil &&
		!errors.Is(err, syscall.EPIPE) && !errors.Is(err, syscall.ECONNRESET) { // the player hanging up is normal
		log.Printf("stream %s: %v", e.url, err)
	}
}

func fileCipherSize(size int64) int64 {
	return fileHeaderLen + size + chacha20poly1305.Overhead*fileChunks(size)
}

// fetchRange gets bytes from..to (inclusive) of a blob on the server.
func (c *Client) fetchRange(path string, from, to int64) (io.ReadCloser, error) {
	c.mu.Lock()
	domain, token := c.domain, c.token
	c.mu.Unlock()
	if domain == "" {
		return nil, errors.New("not connected")
	}
	req, err := http.NewRequest("GET", normaliseHTTP(domain)+path, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("X-Session-Token", token)
	req.Header.Set("Range", fmt.Sprintf("bytes=%d-%d", from, to))
	resp, err := fileHTTP.Do(req)
	if err != nil {
		return nil, err
	}
	switch resp.StatusCode {
	case http.StatusPartialContent:
		return resp.Body, nil
	case http.StatusOK: // no Range support: skip to the start
		if _, err := io.CopyN(io.Discard, resp.Body, from); err != nil {
			resp.Body.Close()
			return nil, err
		}
		return resp.Body, nil
	default:
		resp.Body.Close()
		return nil, fmt.Errorf("HTTP %d", resp.StatusCode)
	}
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
