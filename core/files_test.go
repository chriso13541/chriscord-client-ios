package chriscord

// encryptFile and friends below are copied verbatim from the desktop's
// filecrypt.go, so this checks the phone opens what the desktop sealed.

import (
	"bytes"
	"crypto/cipher"
	"crypto/rand"
	"encoding/base64"
	"fmt"
	"io"
	"math/bits"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/crypto/chacha20poly1305"
)

const filePadMin = 4 << 10

func padmeLen(l int64) int64 {
	if l <= filePadMin {
		return filePadMin
	}
	e := bits.Len64(uint64(l)) - 1 // floor(log2 L)
	s := bits.Len64(uint64(e))     // floor(log2 E) + 1
	mask := int64(1)<<(e-s) - 1
	return (l + mask) &^ mask
}

func paddedCipherSize(size, maxLen int64) int64 {
	have := fileCipherSize(size)
	want := padmeLen(have)
	if maxLen > 0 && want > maxLen {
		want = max(have, maxLen)
	}
	return want
}

func encryptFile(dst io.Writer, src io.Reader, aead cipher.AEAD, maxLen int64) (int64, error) {
	if _, err := dst.Write(fileMagic[:]); err != nil {
		return 0, err
	}
	cur, next := make([]byte, fileChunk), make([]byte, fileChunk)
	n, err := io.ReadFull(src, cur)
	if err != nil && err != io.EOF && err != io.ErrUnexpectedEOF {
		return 0, err
	}
	out := make([]byte, 0, fileChunk+chacha20poly1305.Overhead)
	var total int64
	for i := int64(0); ; i++ {
		// Read ahead, to know whether this chunk is the last.
		m := 0
		if n == fileChunk {
			m, err = io.ReadFull(src, next)
			if err != nil && err != io.EOF && err != io.ErrUnexpectedEOF {
				return 0, err
			}
		}
		last := m == 0
		out = aead.Seal(out[:0], chunkNonce(i, last), cur[:n], nil)
		if _, err := dst.Write(out); err != nil {
			return 0, err
		}
		total += int64(n)
		if last {
			// Random, so nothing shows where the file ends and padding begins.
			if pad := paddedCipherSize(total, maxLen) - fileCipherSize(total); pad > 0 {
				if _, err := io.CopyN(dst, rand.Reader, pad); err != nil {
					return 0, err
				}
			}
			return total, nil
		}
		cur, next, n = next, cur, m
	}
}

func TestDecryptDesktopFile(t *testing.T) {
	for _, size := range []int{0, 10, fileChunk, fileChunk*3 + 17} {
		plain := make([]byte, size)
		rand.Read(plain)
		key := make([]byte, 32)
		rand.Read(key)
		aead, _ := chacha20poly1305.New(key)
		var blob bytes.Buffer
		if _, err := encryptFile(&blob, bytes.NewReader(plain), aead, 0); err != nil {
			t.Fatal(err)
		}
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.Header.Get("X-Session-Token") != "tok" {
				http.Error(w, "no", 401)
				return
			}
			w.Write(blob.Bytes())
		}))
		c := NewClient(t.TempDir())
		c.domain, c.token = srv.URL, "tok"
		id := c.registerFile(fileMeta{URL: "/api/files/x.e2ee", Size: int64(size), Key: base64.StdEncoding.EncodeToString(key)})
		dest := filepath.Join(t.TempDir(), "out.bin")
		if err := c.SaveFile(id, dest); err != nil {
			t.Fatalf("size %d: %v", size, err)
		}
		got, _ := os.ReadFile(dest)
		if !bytes.Equal(got, plain) {
			t.Fatalf("size %d: decrypted bytes differ", size)
		}
		srv.Close()
	}
}

var _ = io.EOF
var _ cipher.AEAD
var _ = bits.Len64

func TestStreamRanges(t *testing.T) {
	size := fileChunk*5 + 1234
	plain := make([]byte, size)
	rand.Read(plain)
	key := make([]byte, 32)
	rand.Read(key)
	aead, _ := chacha20poly1305.New(key)
	var blob bytes.Buffer
	if _, err := encryptFile(&blob, bytes.NewReader(plain), aead, 0); err != nil {
		t.Fatal(err)
	}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.ServeContent(w, r, "x", time.Time{}, bytes.NewReader(blob.Bytes()))
	}))
	defer srv.Close()
	c := NewClient(t.TempDir())
	c.domain, c.token = srv.URL, "tok"
	id := c.registerFile(fileMeta{URL: "/api/files/v.e2ee", Name: "clip.MP4", Mime: "video/mp4", Size: int64(size), Key: base64.StdEncoding.EncodeToString(key)})
	u, err := c.StreamURL(id)
	if err != nil || !strings.HasSuffix(u, "/file.mp4") {
		t.Fatalf("StreamURL: %q %v", u, err)
	}
	get := func(rng string) (int, []byte, http.Header) {
		req, _ := http.NewRequest("GET", u, nil)
		if rng != "" {
			req.Header.Set("Range", rng)
		}
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		b, _ := io.ReadAll(resp.Body)
		return resp.StatusCode, b, resp.Header
	}
	code, b, h := get("")
	if code != 200 || !bytes.Equal(b, plain) || h.Get("Content-Type") != "video/mp4" {
		t.Fatalf("whole file: %d, %d bytes, %q", code, len(b), h.Get("Content-Type"))
	}
	for _, c := range []struct {
		rng      string
		from, to int
	}{
		{"bytes=0-1", 0, 1},
		{"bytes=65530-65545", 65530, 65545}, // across a chunk boundary
		{"bytes=200000-", 200000, size - 1},
		{"bytes=-100", size - 100, size - 1},
	} {
		code, b, h := get(c.rng)
		if code != 206 || !bytes.Equal(b, plain[c.from:c.to+1]) || h.Get("Content-Range") != fmt.Sprintf("bytes %d-%d/%d", c.from, c.to, size) {
			t.Fatalf("%s: %d, %d bytes, %q", c.rng, code, len(b), h.Get("Content-Range"))
		}
	}
	// A wrong token is a 404.
	if code, _, _ := get(""); code != 200 {
		t.Fatal("sanity")
	}
	resp, _ := http.Get(u[:strings.Index(u, "/f/")] + "/f/nope/file")
	if resp.StatusCode != 404 {
		t.Fatalf("bad token: %d", resp.StatusCode)
	}
}

// AVPlayer probes with bytes=0-1, then asks for big open-ended ranges and
// needs the whole of each answered (it can't use a shortened one).
func TestStreamAVPlayerPattern(t *testing.T) {
	size := 6<<20 + 333
	plain := make([]byte, size)
	rand.Read(plain)
	key := make([]byte, 32)
	rand.Read(key)
	aead, _ := chacha20poly1305.New(key)
	var blob bytes.Buffer
	encryptFile(&blob, bytes.NewReader(plain), aead, 0)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.ServeContent(w, r, "x", time.Time{}, bytes.NewReader(blob.Bytes()))
	}))
	defer srv.Close()
	c := NewClient(t.TempDir())
	c.domain, c.token = srv.URL, "tok"
	id := c.registerFile(fileMeta{URL: "/api/files/big.e2ee", Name: "big.mp4", Mime: "video/mp4", Size: int64(size), Key: base64.StdEncoding.EncodeToString(key)})
	u, _ := c.StreamURL(id)
	for _, rng := range []string{"bytes=0-1", "bytes=0-", fmt.Sprintf("bytes=1000-%d", size-1)} {
		req, _ := http.NewRequest("GET", u, nil)
		req.Header.Set("Range", rng)
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		b, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		from, to := 0, 1
		if rng == "bytes=0-" {
			to = size - 1
		} else if rng != "bytes=0-1" {
			from, to = 1000, size-1
		}
		if resp.StatusCode != 206 || !bytes.Equal(b, plain[from:to+1]) || resp.ContentLength != int64(to-from+1) {
			t.Fatalf("%s: %d, got %d bytes (want %d)", rng, resp.StatusCode, len(b), to-from+1)
		}
	}
}
