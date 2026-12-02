package chriscord

// chunkcache.go — attachments' chunks, kept on the phone once fetched.
//
// An encrypted attachment is fetched 64 KB chunk by chunk (stream.go). Each
// chunk that arrives is kept here exactly as the server stored it — still
// encrypted. Its key only ever lives in memory (inside the decrypted
// message), so what's on disk is no more readable than the server's copy.
//
// That makes what you've already loaded work without the network: a video
// played on Wi-Fi plays again on mobile data (or with no signal) without
// fetching it twice, scrubbing back is instant, and a download that broke
// off picks up where it stopped. Chunks are checked as they're read back
// (each is sealed), so a damaged one is thrown away and fetched again.
//
// It lives in the app's Caches folder (SetCacheDir), which iOS may empty
// when the phone's short of space — that only means fetching again. Past
// its limit the files used least recently go first.

import (
	"crypto/sha256"
	"encoding/hex"
	"log"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"sync"
	"time"
)

const defaultChunkCacheMB = 1024

type chunkCache struct {
	mu    sync.Mutex
	dir   string // "": not kept
	limit int64
	// How much is kept, counted once (in the background) and then kept up
	// to date as chunks are written, so nothing has to look through every
	// file until it's actually over the limit.
	total    int64
	measured bool
	tidying  bool
}

// SetCacheDir sets where fetched attachment chunks are kept (a folder in
// Caches), and how much they may take up (MB; 0 for the default, 1 GB).
// Until it's called nothing is kept.
func (c *Client) SetCacheDir(dir string, limitMB int) {
	if limitMB <= 0 {
		limitMB = defaultChunkCacheMB
	}
	if dir != "" {
		_ = os.MkdirAll(dir, 0700)
	}
	k := &c.chunks
	k.mu.Lock()
	changed := k.dir != dir
	k.dir, k.limit = dir, int64(limitMB)<<20
	if changed {
		k.total, k.measured = 0, false
	}
	k.mu.Unlock()
	go k.tidy() // measures it the first time, and trims it if it's over
}

// ClearAttachmentCache empties it (signing out, say).
func (c *Client) ClearAttachmentCache() {
	k := &c.chunks
	k.mu.Lock()
	dir := k.dir
	k.mu.Unlock()
	if dir == "" {
		return
	}
	entries, _ := os.ReadDir(dir)
	for _, e := range entries {
		_ = os.RemoveAll(filepath.Join(dir, e.Name()))
	}
	k.mu.Lock()
	k.total, k.measured = 0, true
	k.mu.Unlock()
}

// cacheKey names one attachment on one server.
func (c *Client) cacheKey(url string) string {
	sum := sha256.Sum256([]byte(serverKeyOf(c.Domain()) + "|" + url))
	return hex.EncodeToString(sum[:16])
}

func (k *chunkCache) folder(key string) string {
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.dir == "" {
		return ""
	}
	return filepath.Join(k.dir, key)
}

func (k *chunkCache) path(key string, i int64) string {
	f := k.folder(key)
	if f == "" {
		return ""
	}
	return filepath.Join(f, strconv.FormatInt(i, 10))
}

// has: whether chunk i is kept.
func (k *chunkCache) has(key string, i int64) bool {
	p := k.path(key, i)
	if p == "" {
		return false
	}
	_, err := os.Stat(p)
	return err == nil
}

// read fills into with chunk i, if it's kept and the right length.
func (k *chunkCache) read(key string, i int64, into []byte) bool {
	p := k.path(key, i)
	if p == "" {
		return false
	}
	b, err := os.ReadFile(p)
	if err != nil || len(b) != len(into) {
		return false
	}
	copy(into, b)
	return true
}

// put keeps chunk i (encrypted, as fetched).
func (k *chunkCache) put(key string, i int64, ct []byte) {
	p := k.path(key, i)
	if p == "" {
		return
	}
	_ = os.MkdirAll(filepath.Dir(p), 0700)
	// A temporary name of its own: the player often asks for overlapping
	// ranges at once, so two fetches can be keeping the same chunk.
	f, err := os.CreateTemp(filepath.Dir(p), "part-*")
	if err != nil {
		return // out of space, say: just not kept
	}
	_, werr := f.Write(ct)
	cerr := f.Close()
	if werr != nil || cerr != nil || os.Rename(f.Name(), p) != nil {
		os.Remove(f.Name())
		return
	}
	k.mu.Lock()
	k.total += int64(len(ct))
	due := k.measured && k.total > k.limit && !k.tidying
	k.mu.Unlock()
	if due {
		go k.tidy()
	}
}

// drop forgets chunk i (it didn't open).
func (k *chunkCache) drop(key string, i int64) {
	if p := k.path(key, i); p != "" {
		os.Remove(p)
	}
}

// touch marks an attachment as just used, so tidying keeps it longest.
func (k *chunkCache) touch(key string) {
	if f := k.folder(key); f != "" {
		now := time.Now()
		_ = os.Chtimes(f, now, now)
	}
}

// tidy removes the attachments used least recently until everything
// fits in four fifths of the limit.
func (k *chunkCache) tidy() {
	k.mu.Lock()
	if k.tidying || k.dir == "" {
		k.mu.Unlock()
		return
	}
	k.tidying = true
	dir, limit := k.dir, k.limit
	k.mu.Unlock()
	defer func() {
		k.mu.Lock()
		k.tidying = false
		k.mu.Unlock()
	}()

	type item struct {
		path string
		size int64
		used time.Time
	}
	var items []item
	var total int64
	entries, err := os.ReadDir(dir)
	if err != nil {
		return
	}
	for _, e := range entries {
		if !e.IsDir() {
			continue
		}
		p := filepath.Join(dir, e.Name())
		info, err := e.Info()
		if err != nil {
			continue
		}
		var size int64
		files, _ := os.ReadDir(p)
		for _, f := range files {
			if fi, err := f.Info(); err == nil {
				size += fi.Size()
			}
		}
		items = append(items, item{p, size, info.ModTime()})
		total += size
	}
	if total <= limit {
		k.mu.Lock()
		k.total, k.measured = total, true
		k.mu.Unlock()
		return
	}
	sort.Slice(items, func(a, b int) bool { return items[a].used.Before(items[b].used) })
	keep := limit / 5 * 4
	removed := 0
	for _, it := range items {
		if total <= keep {
			break
		}
		if os.RemoveAll(it.path) == nil {
			total -= it.size
			removed++
		}
	}
	k.mu.Lock()
	k.total, k.measured = total, true
	k.mu.Unlock()
	log.Printf("attachment cache: removed %d old files, %d MB left", removed, total>>20)
}
