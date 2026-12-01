package chriscord

// userprofile.go — what a profile card shows: someone's bio, banner, card
// colour, join date, whether they were imported from Discord, and the key
// behind their name. Same endpoints and meaning as the desktop
// (FetchUserProfile / MemberIdentity / RequestClaim in app.go and
// keycheck.go there).

import (
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
)

// UserProfile is someone's card on the connected server, as JSON:
// {"username","nickname","global_nickname","bio","tint","has_banner",
//
//	"updated_at","member_since","imported":{source,name,handle,
//	first_message,requested}|null}. tint is "" unless it's a #rrggbb colour.
func (c *Client) UserProfile(username string) (string, error) {
	var raw struct {
		Username       string          `json:"username"`
		Nickname       string          `json:"nickname"`
		GlobalNickname string          `json:"global_nickname"`
		Bio            string          `json:"bio"`
		Tint           string          `json:"tint"`
		HasBanner      bool            `json:"has_banner"`
		UpdatedAt      int64           `json:"updated_at"`
		MemberSince    string          `json:"member_since"`
		Imported       json.RawMessage `json:"imported,omitempty"`
	}
	if err := c.call("GET", "/api/profile/"+url.PathEscape(username), nil, &raw); err != nil {
		return "", err
	}
	if t := strings.ToLower(raw.Tint); isHexColour(t) {
		raw.Tint = t
	} else {
		raw.Tint = ""
	}
	if len(raw.Imported) == 0 || string(raw.Imported) == "null" {
		raw.Imported = nil
	}
	b, err := json.Marshal(raw)
	return string(b), err
}

// UserBanner is someone's profile banner image (nil if they have none).
func (c *Client) UserBanner(username string) ([]byte, error) {
	return c.fetchBytes("/api/banner/"+url.PathEscape(username), 16<<20)
}

// RequestClaim asks the server's owner to give you an imported person's
// messages ("This is me" on their card).
func (c *Client) RequestClaim(username string) error {
	return c.call("POST", "/api/claims", map[string]string{"username": username}, nil)
}

func isHexColour(s string) bool {
	if len(s) != 7 || s[0] != '#' {
		return false
	}
	for _, r := range s[1:] {
		if !(r >= '0' && r <= '9' || r >= 'a' && r <= 'f') {
			return false
		}
	}
	return true
}

// ── The key behind a name ─────────────────────────────────────────────────

// Keys that changed while the app's been running: domain\x00user → new key.
var keyChanges sync.Map

// MemberIdentity is the "who is this, really" section of a card, as JSON:
// {"known","self","fingerprint","changed"}. known is false until this phone
// has seen a message signed by them. fingerprint is the start of their
// public key in groups of four (the same text the desktop shows), so two
// people can compare it.
func (c *Client) MemberIdentity(username string) (string, error) {
	c.mu.Lock()
	domain, me, id := c.domain, c.username, c.id
	c.mu.Unlock()
	if domain == "" {
		return "", errors.New("not connected")
	}
	v := struct {
		Known       bool   `json:"known"`
		Self        bool   `json:"self"`
		Fingerprint string `json:"fingerprint"`
		Changed     bool   `json:"changed"`
	}{}
	var pub string
	if username == me && id != nil {
		v.Self, pub = true, hex.EncodeToString(id.idPub)
	} else {
		pub = c.pinnedIdentity(domain, username)
	}
	if pub != "" {
		v.Known, v.Fingerprint = true, groupedFingerprint(pub)
		if k, ok := keyChanges.Load(domain + "\x00" + username); ok && k.(string) == pub {
			v.Changed = true
		}
	}
	b, err := json.Marshal(v)
	return string(b), err
}

func (c *Client) pinnedIdentity(domain, user string) string {
	pinsMu.Lock()
	defer pinsMu.Unlock()
	pins := map[string]map[string]string{}
	if b, err := os.ReadFile(filepath.Join(c.dataDir, "identity_pins.json")); err == nil {
		_ = json.Unmarshal(b, &pins)
	}
	return pins[domain][user]
}

// groupedFingerprint: the first 32 hex characters of a key in groups of four.
func groupedFingerprint(pubHex string) string {
	if len(pubHex) < 32 {
		return pubHex
	}
	f := pubHex[:32]
	var b strings.Builder
	for i := 0; i < len(f); i += 4 {
		if i > 0 {
			b.WriteByte(' ')
		}
		b.WriteString(f[i : i+4])
	}
	return b.String()
}
