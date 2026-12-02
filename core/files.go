package chriscord

// files.go — opening attachments. Encrypted ones use the desktop's format
// (filecrypt.go there): an 8-byte "CCE2" header, then 64 KB chunks each
// sealed with ChaCha20-Poly1305 (nonce = chunk index, plus a flag on the
// last), then random padding. The file's real name, size and key travel
// inside its (decrypted) message, so the phone learns them in open() and
// keeps them here under an id the Swift side asks for.

import (
	"context"
	"crypto/cipher"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"

	"golang.org/x/crypto/chacha20poly1305"
)

const (
	fileChunk     = 64 * 1024
	fileHeaderLen = 8
)

var fileMagic = [fileHeaderLen]byte{'C', 'C', 'E', '2', 1, 0, 0, 0}

type fileEntry struct {
	url  string
	size int64
	mime string
	ext  string      // ".mp4" etc., from the real name
	aead cipher.AEAD // nil: a plain (unencrypted) attachment
}

type fileRegistry struct {
	mu    sync.Mutex
	files map[string]fileEntry
}

func (r *fileRegistry) put(id string, e fileEntry) {
	r.mu.Lock()
	if r.files == nil {
		r.files = map[string]fileEntry{}
	}
	r.files[id] = e
	r.mu.Unlock()
}

func (r *fileRegistry) get(id string) (fileEntry, bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	e, ok := r.files[id]
	return e, ok
}

func fileChunks(size int64) int64 {
	if size <= 0 {
		return 1
	}
	return (size + fileChunk - 1) / fileChunk
}

func chunkNonce(i int64, last bool) []byte {
	n := make([]byte, chacha20poly1305.NonceSize)
	binary.BigEndian.PutUint64(n[:8], uint64(i))
	if last {
		n[8] = 1
	}
	return n
}

func chunkPlainLen(size, i int64) int64 {
	if i == fileChunks(size)-1 {
		return size - i*fileChunk
	}
	return fileChunk
}

func decryptFile(dst io.Writer, src io.Reader, aead cipher.AEAD, size int64) error {
	var magic [fileHeaderLen]byte
	if _, err := io.ReadFull(src, magic[:]); err != nil || magic != fileMagic {
		return errors.New("not an encrypted Chriscord file")
	}
	total := fileChunks(size)
	buf := make([]byte, fileChunk+chacha20poly1305.Overhead)
	plain := make([]byte, 0, fileChunk)
	for i := int64(0); i < total; i++ {
		ct := buf[:chunkPlainLen(size, i)+chacha20poly1305.Overhead]
		if _, err := io.ReadFull(src, ct); err != nil {
			return fmt.Errorf("reading chunk %d: %w", i, err)
		}
		var err error
		plain, err = aead.Open(plain[:0], chunkNonce(i, i == total-1), ct, nil)
		if err != nil {
			return fmt.Errorf("chunk %d didn't decrypt (tampered with?)", i)
		}
		if _, err := dst.Write(plain); err != nil {
			return err
		}
	}
	return nil
}

// registerFile makes an attachment openable; returns its id ("" if it
// can't be opened).
func (c *Client) registerFile(f fileMeta) string {
	if f.Missing || f.URL == "" {
		return ""
	}
	key, err := base64.StdEncoding.DecodeString(f.Key)
	if err != nil {
		return ""
	}
	aead, err := chacha20poly1305.New(key)
	if err != nil {
		return ""
	}
	c.files.put(f.URL, fileEntry{url: f.URL, size: f.Size, mime: f.Mime, ext: safeExt(f.Name), aead: aead})
	return f.URL
}

func (c *Client) registerPlainFile(url string) string {
	if url == "" {
		return ""
	}
	c.files.put(url, fileEntry{url: url, size: -1})
	return url
}

// SaveFile downloads an attachment (by the id in Message.attachments)
// and writes it, decrypted, to destPath. Blocks: call it off the main thread.
//
// Encrypted attachments go chunk by chunk (copyPlain, stream.go): pieces
// already on the phone (a video that was streamed) aren't fetched again,
// and a download the network breaks picks up where it stopped instead of
// starting over. The chunks aren't kept as well: the app keeps the file.
func (c *Client) SaveFile(id, destPath string) error {
	e, ok := c.files.get(id)
	if !ok {
		return errors.New("that file isn't available — reopen the channel")
	}
	if c.Domain() == "" {
		return errors.New("not connected")
	}
	os.MkdirAll(filepath.Dir(destPath), 0700)
	tmp := destPath + ".part"
	out, err := os.Create(tmp)
	if err != nil {
		return err
	}
	if e.aead != nil {
		err = c.copyPlainKeeping(context.Background(), out, e, 0, e.size-1, false)
	} else {
		err = c.savePlain(out, e.url)
	}
	if cerr := out.Close(); err == nil {
		err = cerr
	}
	if err != nil {
		os.Remove(tmp)
		var he *httpError
		if errors.As(err, &he) {
			return fmt.Errorf("couldn't download the file (HTTP %d)", he.code)
		}
		return err
	}
	return os.Rename(tmp, destPath)
}

// savePlain downloads an unencrypted attachment (from before encryption).
func (c *Client) savePlain(out io.Writer, path string) error {
	c.mu.Lock()
	domain, token := c.domain, c.token
	c.mu.Unlock()
	ctx, cancel := context.WithCancel(context.Background())
	req, err := http.NewRequestWithContext(ctx, "GET", normaliseHTTP(domain)+path, nil)
	if err != nil {
		cancel()
		return err
	}
	req.Header.Set("X-Session-Token", token)
	resp, err := downloadHTTP.Do(req)
	if err != nil {
		cancel()
		return err
	}
	body := newStallReader(resp.Body, cancel, fetchStall)
	defer body.Close()
	if resp.StatusCode >= 400 {
		return &httpError{resp.StatusCode, fmt.Sprintf("HTTP %d", resp.StatusCode)}
	}
	_, err = io.Copy(out, body)
	return err
}

// Uploads: timeouts on connecting, cleared when the network changes
// (netwatch.go). No limit on the answer: the server stores the whole file
// before it replies. upload.go gives up on a stalled one itself.
var fileHTTP = &http.Client{Transport: uploadTransport}

// safeExt is the name's extension if it's a plain short one (".mp4"), else "".
func safeExt(name string) string {
	ext := strings.ToLower(filepath.Ext(name))
	if len(ext) < 2 || len(ext) > 8 {
		return ""
	}
	for _, r := range ext[1:] {
		if (r < 'a' || r > 'z') && (r < '0' || r > '9') {
			return ""
		}
	}
	return ext
}
