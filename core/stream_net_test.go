package chriscord

// Attachments over a network that comes and goes (stream.go).

import (
	"bytes"
	"crypto/rand"
	"encoding/base64"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/crypto/chacha20poly1305"
)

func sealed(t *testing.T, size int) (plain, blob, key []byte) {
	plain = make([]byte, size)
	rand.Read(plain)
	key = make([]byte, 32)
	rand.Read(key)
	aead, _ := chacha20poly1305.New(key)
	var b bytes.Buffer
	if _, err := encryptFile(&b, bytes.NewReader(plain), aead, 0); err != nil {
		t.Fatal(err)
	}
	return plain, b.Bytes(), key
}

// cutWriter passes n bytes, then breaks the connection.
func serveCut(w http.ResponseWriter, r *http.Request, blob []byte, n int) {
	rec := httptest.NewRecorder()
	http.ServeContent(rec, r, "x", time.Time{}, bytes.NewReader(blob))
	for k, v := range rec.Header() {
		w.Header()[k] = v
	}
	w.WriteHeader(rec.Code)
	body := rec.Body.Bytes()
	if n < len(body) {
		w.Write(body[:n])
		w.(http.Flusher).Flush()
		panic(http.ErrAbortHandler)
	}
	w.Write(body)
}

// The connection breaks off partway, again and again (a network switch):
// the download carries on from where it got to, and comes out right.
func TestDownloadSurvivesBrokenConnections(t *testing.T) {
	plain, blob, key := sealed(t, fileChunk*20+999)
	var reqs atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		n := reqs.Add(1)
		if n <= 4 {
			serveCut(w, r, blob, 3*fileChunk+100) // a few chunks, then gone
			return
		}
		http.ServeContent(w, r, "x", time.Time{}, bytes.NewReader(blob))
	}))
	defer srv.Close()
	c := NewClient("")
	c.domain, c.token = srv.URL, "tok"
	id := c.registerFile(fileMeta{URL: "/api/files/a.e2ee", Name: "a.mp4", Size: int64(len(plain)), Key: base64.StdEncoding.EncodeToString(key)})
	dest := filepath.Join(t.TempDir(), "a.mp4")
	if err := c.SaveFile(id, dest); err != nil {
		t.Fatal(err)
	}
	got, _ := os.ReadFile(dest)
	if !bytes.Equal(got, plain) {
		t.Fatal("bytes differ")
	}
	t.Logf("%d requests", reqs.Load())
}

// A server that stops sending mid-file doesn't hang the download: the
// stall is noticed, and the rest is fetched again.
func TestStalledDownloadRecovers(t *testing.T) {
	fetchStall = 300 * time.Millisecond
	defer func() { fetchStall = 15 * time.Second }()
	plain, blob, key := sealed(t, fileChunk*6)
	var reqs atomic.Int32
	release := make(chan struct{})
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if reqs.Add(1) == 1 {
			rec := httptest.NewRecorder()
			http.ServeContent(rec, r, "x", time.Time{}, bytes.NewReader(blob))
			for k, v := range rec.Header() {
				w.Header()[k] = v
			}
			w.WriteHeader(rec.Code)
			w.Write(rec.Body.Bytes()[:fileChunk*2])
			w.(http.Flusher).Flush()
			select { // goes quiet, like a socket on a network that's gone
			case <-release:
			case <-r.Context().Done():
			}
			return
		}
		http.ServeContent(w, r, "x", time.Time{}, bytes.NewReader(blob))
	}))
	defer srv.Close()
	defer close(release)
	c := NewClient("")
	c.domain, c.token = srv.URL, "tok"
	id := c.registerFile(fileMeta{URL: "/api/files/s.e2ee", Size: int64(len(plain)), Key: base64.StdEncoding.EncodeToString(key)})
	dest := filepath.Join(t.TempDir(), "s")
	start := time.Now()
	if err := c.SaveFile(id, dest); err != nil {
		t.Fatal(err)
	}
	got, _ := os.ReadFile(dest)
	if !bytes.Equal(got, plain) {
		t.Fatal("bytes differ")
	}
	if d := time.Since(start); d > 5*time.Second {
		t.Fatalf("took %v", d)
	}
}

// A file the server says is gone fails at once rather than retrying.
func TestGoneFailsFast(t *testing.T) {
	srv := httptest.NewServer(http.NotFoundHandler())
	defer srv.Close()
	c := NewClient("")
	c.domain, c.token = srv.URL, "tok"
	key := make([]byte, 32)
	id := c.registerFile(fileMeta{URL: "/api/files/g.e2ee", Size: 1000, Key: base64.StdEncoding.EncodeToString(key)})
	start := time.Now()
	err := c.SaveFile(id, filepath.Join(t.TempDir(), "g"))
	if err == nil || time.Since(start) > time.Second {
		t.Fatalf("%v after %v", err, time.Since(start))
	}
	t.Log(err)
}

// Trying again happens at once when the network changes, not after the back-off.
func TestNetworkChangeWakesRetry(t *testing.T) {
	var r retrier
	r.n = 4 // a 4 s back-off
	done := make(chan error)
	go func() { done <- r.wait(t.Context(), io.ErrUnexpectedEOF) }()
	time.Sleep(50 * time.Millisecond)
	c := NewClient("")
	c.NetworkChanged("cellular")
	select {
	case err := <-done:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(time.Second):
		t.Fatal("still waiting")
	}
}
