package chriscord

// profile.go — your own profile picture (and bio card), kept in sync with
// servers the same way the desktop does it:
//
//	on connect:   pfp_info / profile_info {updated_at}
//	server:       pfp_request / profile_request  (its copy is stale)
//	us:           pfp_upload / profile_upload
//	server:       pfp_updated / profile_updated {username} → refetch theirs

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
)

const maxPfpBytes = 8 << 20 // the server's cap too

func pfpMime(data []byte) string {
	switch {
	case bytes.HasPrefix(data, []byte("\x89PNG\r\n\x1a\n")):
		return "image/png"
	case bytes.HasPrefix(data, []byte{0xFF, 0xD8, 0xFF}):
		return "image/jpeg"
	case bytes.HasPrefix(data, []byte("GIF87a")), bytes.HasPrefix(data, []byte("GIF89a")):
		return "image/gif"
	case len(data) >= 12 && string(data[0:4]) == "RIFF" && string(data[8:12]) == "WEBP":
		return "image/webp"
	case len(data) > 26 && bytes.HasPrefix(data, []byte("BM")):
		return "image/bmp"
	case len(data) >= 12 && string(data[4:8]) == "ftyp" && (string(data[8:12]) == "avif" || string(data[8:12]) == "avis"):
		return "image/avif"
	}
	return ""
}

// readMeta reads account.json as a loose map, so fields this app doesn't
// know about (written by the desktop) survive a rewrite.
func (c *Client) readMeta() map[string]interface{} {
	m := map[string]interface{}{}
	if b, err := os.ReadFile(filepath.Join(c.accountDir(), "account.json")); err == nil {
		_ = json.Unmarshal(b, &m)
	}
	return m
}

func metaInt(m map[string]interface{}, k string) int64 {
	if f, ok := m[k].(float64); ok {
		return int64(f)
	}
	return 0
}

func metaStr(m map[string]interface{}, k string) string {
	s, _ := m[k].(string)
	return s
}

// OwnTint is this account's own profile colour (#rrggbb, or "" for none):
// what the desktop paints your call tile with.
func (c *Client) OwnTint() string {
	if t := strings.ToLower(metaStr(c.readMeta(), "tint")); isHexColour(t) {
		return t
	}
	return ""
}

// OwnAvatar is this account's own picture (nil if it has none).
func (c *Client) OwnAvatar() []byte {
	b, err := os.ReadFile(filepath.Join(c.accountDir(), "pfp.png"))
	if err != nil {
		return nil
	}
	return b
}

// SetProfilePicture saves a new picture (PNG/JPEG/GIF/WebP…, ≤ 8 MB — the
// app sends a 512px JPEG) and tells the connected server about it.
func (c *Client) SetProfilePicture(data []byte) error {
	if !c.unlocked() {
		return errors.New("unlock your account first")
	}
	if pfpMime(data) == "" {
		return errors.New("profile pictures can be PNG, JPEG, GIF, WebP, BMP or AVIF")
	}
	if len(data) > maxPfpBytes {
		return fmt.Errorf("profile picture is too large (%d MB max)", maxPfpBytes>>20)
	}
	dir := c.accountDir()
	if err := os.WriteFile(filepath.Join(dir, "pfp.png"), data, 0600); err != nil {
		return err
	}
	m := c.readMeta()
	updated := time.Now().Unix()
	m["pfp_updated_at"] = updated
	b, _ := json.MarshalIndent(m, "", "  ")
	if err := os.WriteFile(filepath.Join(dir, "account.json"), b, 0600); err != nil {
		return err
	}
	_ = c.writeJSON(map[string]interface{}{"type": "pfp_info", "pfp_updated_at": updated})
	return nil
}

func (c *Client) unlocked() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.id != nil
}

// sendProfileInfo: right after connecting, say how fresh our picture and
// card are, so the server asks for them if its copies are older.
func (c *Client) sendProfileInfo() {
	m := c.readMeta()
	if t := metaInt(m, "pfp_updated_at"); t != 0 {
		_ = c.writeJSON(map[string]interface{}{"type": "pfp_info", "pfp_updated_at": t})
	}
	if t := metaInt(m, "profile_updated_at"); t != 0 {
		_ = c.writeJSON(map[string]interface{}{"type": "profile_info", "profile_updated_at": t})
	}
}

func (c *Client) uploadPfp() {
	data := c.OwnAvatar()
	if len(data) == 0 || len(data) > maxPfpBytes {
		return
	}
	_ = c.writeJSON(map[string]interface{}{
		"type": "pfp_upload", "pfp_data": base64.StdEncoding.EncodeToString(data),
		"pfp_updated_at": metaInt(c.readMeta(), "pfp_updated_at"),
	})
}

func (c *Client) uploadProfile() {
	m := c.readMeta()
	t := metaInt(m, "profile_updated_at")
	if t == 0 {
		return
	}
	banner := ""
	if b, err := os.ReadFile(filepath.Join(c.accountDir(), "banner.png")); err == nil && len(b) <= maxPfpBytes {
		banner = base64.StdEncoding.EncodeToString(b)
	}
	_ = c.writeJSON(map[string]interface{}{
		"type": "profile_upload", "profile_updated_at": t, "bio": metaStr(m, "bio"),
		"tint": metaStr(m, "tint"), "nickname": metaStr(m, "nickname"), "banner_data": banner,
	})
}
