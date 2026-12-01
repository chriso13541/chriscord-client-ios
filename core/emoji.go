package chriscord

// emoji.go — a server's custom emoji and stickers. In messages they're
// tokens: <:name:id> (<a:name:id> animated) for emoji, <s:name:id> for
// stickers; in reactions a custom emoji is "c:<id>". Always by id, so a
// rename never breaks old messages (same as the desktop).
//
// An emoji's image never changes once uploaded, so images are kept in a
// disk cache for good: they load instantly, and only once per server.

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
)

var emojiIDRe = regexp.MustCompile(`^[0-9a-fA-F-]{36}$`)

// Emojis lists the connected server's custom emoji as JSON:
// [{"id","name","animated","hidden"}]. Hidden ones still show where
// they're used, but aren't offered for picking.
func (c *Client) Emojis() (string, error) {
	var raw json.RawMessage
	if err := c.call("GET", "/api/emojis", nil, &raw); err != nil {
		return "", err
	}
	return string(raw), nil
}

// Stickers lists the connected server's stickers as JSON:
// [{"id","name","description","animated","hidden"}].
func (c *Client) Stickers() (string, error) {
	var raw json.RawMessage
	if err := c.call("GET", "/api/stickers", nil, &raw); err != nil {
		return "", err
	}
	return string(raw), nil
}

// EmojiImage is a custom emoji's image (PNG, GIF, WebP…), from the disk
// cache when it's there.
func (c *Client) EmojiImage(id string) ([]byte, error) {
	return c.cachedAsset("emoji", "/api/emojis/", id)
}

// StickerImage is a sticker's image, cached the same way.
func (c *Client) StickerImage(id string) ([]byte, error) {
	return c.cachedAsset("sticker", "/api/stickers/", id)
}

func (c *Client) cachedAsset(kind, apiPath, id string) ([]byte, error) {
	if !emojiIDRe.MatchString(id) {
		return nil, errors.New("bad id")
	}
	c.mu.Lock()
	domain := c.domain
	c.mu.Unlock()
	if domain == "" {
		return nil, errors.New("not connected")
	}
	h := sha256.Sum256([]byte(serverKeyOf(domain)))
	path := filepath.Join(c.dataDir, "asset-cache", hex.EncodeToString(h[:8]), kind, id)
	if b, err := os.ReadFile(path); err == nil && len(b) > 0 {
		return b, nil
	}
	b, err := c.fetchBytes(apiPath+url.PathEscape(id), 32<<20)
	if err != nil || b == nil {
		return b, err
	}
	os.MkdirAll(filepath.Dir(path), 0700)
	tmp := path + ".part"
	if os.WriteFile(tmp, b, 0600) == nil {
		os.Rename(tmp, path)
	}
	return b, nil
}
