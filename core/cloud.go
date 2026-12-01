package chriscord

// cloud.go — signing in with a chriscord.app online account (username +
// password), the same way the desktop's CloudSignIn does it:
//
//	prelogin (KDF params) → Argon2id(password) → authKey + wrapKey
//	POST /login with authKey  → token + accountKey wrapped by wrapKey
//	  (first time on this device: wait for the emailed confirmation link)
//	GET /vault → open with accountKey → the account seed, profile, picture
//	  and saved servers
//
// The password becomes this phone's passphrase for the account, like on a
// new computer. What's not here yet: the sync engine (uploading changes
// made on the phone back to the vault) and the live feed. Changes made on
// the desktop show up on the phone the next time you sign in.

import (
	"archive/zip"
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"github.com/chriso13541/chriscord-ios/core/internal/cloudproto"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

const defaultCloudServer = "https://chriscord.app"

// SetCloudServer points sign-in at another copy of the accounts service
// (for testing). "" goes back to chriscord.app.
func (c *Client) SetCloudServer(url string) {
	c.mu.Lock()
	c.cloudServer = strings.TrimRight(strings.TrimSpace(url), "/")
	c.mu.Unlock()
}

func (c *Client) cloudURL() string {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.cloudServer != "" {
		return c.cloudServer
	}
	return defaultCloudServer
}

type cloudAccount struct {
	Username     string `json:"username"`
	PublicKey    string `json:"public_key"`
	Email        string `json:"email"`
	VaultVersion int64  `json:"vault_version"`
}

type cloudLoginResp struct {
	Token      string       `json:"token"`
	Account    cloudAccount `json:"account"`
	WrappedKey string       `json:"wrapped_key"`
	Approval   string       `json:"approval"`
	Email      string       `json:"email"`
	ExpiresIn  int          `json:"expires_in"`
}

type cloudHTTPError struct {
	status int
	msg    string
}

func (e *cloudHTTPError) Error() string { return e.msg }

var cloudHTTP = &http.Client{Timeout: 60 * time.Second}

func cloudCall(server, method, path, token string, body, out interface{}) error {
	var rd io.Reader
	if body != nil {
		data, err := json.Marshal(body)
		if err != nil {
			return err
		}
		rd = bytes.NewReader(data)
	}
	req, err := http.NewRequest(method, server+"/api/v1"+path, rd)
	if err != nil {
		return err
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := cloudHTTP.Do(req)
	if err != nil {
		return fmt.Errorf("couldn't reach %s — check your connection", strings.TrimPrefix(server, "https://"))
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode >= 400 {
		var e struct {
			Error string `json:"error"`
		}
		json.Unmarshal(raw, &e)
		if e.Error == "" {
			e.Error = fmt.Sprintf("%s answered %d", strings.TrimPrefix(server, "https://"), resp.StatusCode)
		}
		return &cloudHTTPError{status: resp.StatusCode, msg: e.Error}
	}
	if out != nil {
		return json.Unmarshal(raw, out)
	}
	return nil
}

func cloudGetVault(server, token string) (int64, []byte, error) {
	req, _ := http.NewRequest("GET", server+"/api/v1/vault", nil)
	req.Header.Set("Authorization", "Bearer "+token)
	resp, err := cloudHTTP.Do(req)
	if err != nil {
		return 0, nil, fmt.Errorf("couldn't reach %s — check your connection", strings.TrimPrefix(server, "https://"))
	}
	defer resp.Body.Close()
	if resp.StatusCode >= 400 {
		return 0, nil, &cloudHTTPError{status: resp.StatusCode, msg: fmt.Sprintf("couldn't download your synced data (%d)", resp.StatusCode)}
	}
	version, _ := strconv.ParseInt(resp.Header.Get("X-Vault-Version"), 10, 64)
	if resp.StatusCode == http.StatusNoContent {
		return version, nil, nil
	}
	blob, err := io.ReadAll(io.LimitReader(resp.Body, 256<<20))
	return version, blob, err
}

// ── The vault (same layout as the desktop's cloud.go) ─────────────────────

type vaultProfile struct {
	CreatedAt        time.Time `json:"created_at"`
	PfpUpdatedAt     int64     `json:"pfp_updated_at,omitempty"`
	Bio              string    `json:"bio,omitempty"`
	Tint             string    `json:"tint,omitempty"`
	Nickname         string    `json:"nickname,omitempty"`
	ProfileUpdatedAt int64     `json:"profile_updated_at,omitempty"`
}

type vaultDoc struct {
	Format   int             `json:"format"`
	Seed     string          `json:"seed"`
	Profile  vaultProfile    `json:"profile"`
	Settings json.RawMessage `json:"settings,omitempty"` // client-settings.json
	Servers  []SavedServer   `json:"servers"`
}

type vaultSnapshot struct {
	Doc    vaultDoc
	Pfp    []byte
	Banner []byte
}

func unmarshalVault(data []byte) (*vaultSnapshot, error) {
	zr, err := zip.NewReader(bytes.NewReader(data), int64(len(data)))
	if err != nil {
		return nil, fmt.Errorf("the synced copy is corrupt: %w", err)
	}
	v := &vaultSnapshot{}
	found := false
	for _, f := range zr.File {
		rc, err := f.Open()
		if err != nil {
			return nil, err
		}
		data, err := io.ReadAll(io.LimitReader(rc, 64<<20))
		rc.Close()
		if err != nil {
			return nil, err
		}
		switch f.Name {
		case "vault.json":
			if err := json.Unmarshal(data, &v.Doc); err != nil {
				return nil, fmt.Errorf("the synced copy is corrupt: %w", err)
			}
			found = true
		case "pfp.png":
			v.Pfp = data
		case "banner.png":
			v.Banner = data
		}
	}
	if !found {
		return nil, errors.New("the synced copy is corrupt (no vault.json)")
	}
	return v, nil
}

// deviceSecret identifies this phone to chriscord.app, so the emailed
// "is this you?" confirmation is only needed the first time.
func (c *Client) deviceSecret() string {
	path := filepath.Join(c.dataDir, "device.json")
	var f struct {
		Secret string `json:"secret"`
	}
	if data, err := os.ReadFile(path); err == nil && json.Unmarshal(data, &f) == nil && len(f.Secret) == 64 {
		return f.Secret
	}
	b := make([]byte, 32)
	rand.Read(b)
	f.Secret = hex.EncodeToString(b)
	if data, err := json.Marshal(f); err == nil {
		os.WriteFile(path, data, 0600)
	}
	return f.Secret
}

// CloudSignIn signs in with a chriscord.app account and makes it this
// phone's account. It blocks — call it off the main thread. The first time
// on this phone, chriscord.app emails a confirmation link; while waiting a
// "cloud_approval" event says where it went ({"email","expires_in"}), and
// another with {} when the wait is over. Returns the username.
func (c *Client) CloudSignIn(username, password, deviceName string) (string, error) {
	username = strings.TrimSpace(username)
	if username == "" || password == "" {
		return "", errors.New("enter your username and password")
	}
	server := c.cloudURL()
	var pre struct {
		KDF cloudproto.CloudKDF `json:"kdf"`
	}
	if err := cloudCall(server, "POST", "/prelogin", "", map[string]string{"username": username}, &pre); err != nil {
		return "", err
	}
	if err := pre.KDF.Validate(); err != nil {
		return "", fmt.Errorf("the server sent odd password settings (%v)", err)
	}
	auth, wrap, err := pre.KDF.PasswordKeys(password)
	if err != nil {
		return "", err
	}
	if deviceName == "" {
		deviceName = "iPhone"
	}
	device := c.deviceSecret()
	var resp cloudLoginResp
	if err := cloudCall(server, "POST", "/login", "", map[string]string{"username": username,
		"auth_key": hex.EncodeToString(auth), "device": device, "device_name": deviceName}, &resp); err != nil {
		return "", err
	}
	if resp.Approval != "" {
		if resp, err = c.waitApproval(server, resp, device); err != nil {
			return "", err
		}
	}
	defer cloudCall(server, "POST", "/logout", resp.Token, map[string]string{}, nil)

	accountKey, err := cloudproto.UnwrapAccountKey(wrap, resp.WrappedKey, resp.Account.PublicKey, cloudproto.WrapPassword)
	if err != nil {
		return "", err
	}
	version, blob, err := cloudGetVault(server, resp.Token)
	if err != nil {
		return "", err
	}
	if blob == nil {
		return "", errors.New("this account hasn't finished its first sync — open Chriscord on the computer it was made on, then try again")
	}
	plain, err := cloudproto.OpenVault(accountKey, resp.Account.PublicKey, version, blob)
	if err != nil {
		return "", err
	}
	v, err := unmarshalVault(plain)
	if err != nil {
		return "", err
	}
	seed, err := hex.DecodeString(v.Doc.Seed)
	if err != nil || len(seed) != ed25519.SeedSize {
		return "", errors.New("the synced copy has no usable account key")
	}
	priv := ed25519.NewKeyFromSeed(seed)
	if !strings.EqualFold(hex.EncodeToString(priv.Public().(ed25519.PublicKey)), resp.Account.PublicKey) {
		return "", errors.New("the synced account key doesn't match this account — not using it")
	}

	// Store it like an imported account key, with the password as its
	// passphrase on this phone.
	idJSON, err := encryptIdentity(priv, password)
	if err != nil {
		return "", err
	}
	dir := c.accountDir()
	c.Disconnect()
	os.RemoveAll(dir)
	if err := os.MkdirAll(dir, 0700); err != nil {
		return "", err
	}
	p := v.Doc.Profile
	meta := map[string]interface{}{"username": resp.Account.Username, "created_at": p.CreatedAt}
	if p.PfpUpdatedAt != 0 {
		meta["pfp_updated_at"] = p.PfpUpdatedAt
	}
	for k, s := range map[string]string{"bio": p.Bio, "tint": p.Tint, "nickname": p.Nickname} {
		if s != "" {
			meta[k] = s
		}
	}
	if p.ProfileUpdatedAt != 0 {
		meta["profile_updated_at"] = p.ProfileUpdatedAt
	}
	metaJSON, _ := json.MarshalIndent(meta, "", "  ")
	if err := os.WriteFile(filepath.Join(dir, "identity.json"), idJSON, 0600); err != nil {
		return "", err
	}
	if err := os.WriteFile(filepath.Join(dir, "account.json"), metaJSON, 0600); err != nil {
		return "", err
	}
	if len(v.Pfp) > 0 {
		os.WriteFile(filepath.Join(dir, "pfp.png"), v.Pfp, 0600)
	}
	if len(v.Banner) > 0 {
		os.WriteFile(filepath.Join(dir, "banner.png"), v.Banner, 0600)
	}
	if len(v.Doc.Settings) > 0 && json.Valid(v.Doc.Settings) {
		os.WriteFile(filepath.Join(dir, "client-settings.json"), v.Doc.Settings, 0600)
	}
	c.mergeServers(v.Doc.Servers)
	return c.setUnlocked(priv)
}

func (c *Client) waitApproval(server string, first cloudLoginResp, device string) (cloudLoginResp, error) {
	cancel := make(chan struct{})
	c.mu.Lock()
	c.approvalCancel = cancel
	c.mu.Unlock()
	defer func() {
		c.mu.Lock()
		if c.approvalCancel == cancel {
			c.approvalCancel = nil
		}
		c.mu.Unlock()
		c.emit("cloud_approval", struct{}{})
	}()
	c.emit("cloud_approval", map[string]interface{}{"email": first.Email, "expires_in": first.ExpiresIn})
	deadline := time.Now().Add(time.Duration(first.ExpiresIn+30) * time.Second)
	for time.Now().Before(deadline) {
		select {
		case <-cancel:
			return cloudLoginResp{}, errors.New("sign-in cancelled")
		case <-time.After(3 * time.Second):
		}
		var resp cloudLoginResp
		err := cloudCall(server, "POST", "/login/approval", "", map[string]string{"approval": first.Approval, "device": device}, &resp)
		if err != nil {
			var he *cloudHTTPError
			if !errors.As(err, &he) {
				continue // a network blip: keep waiting
			}
			return cloudLoginResp{}, err
		}
		if resp.Token != "" {
			return resp, nil
		}
	}
	return cloudLoginResp{}, errors.New("the email wasn't confirmed in time — sign in again for a new one")
}

// CancelCloudSignIn stops waiting for the emailed confirmation.
func (c *Client) CancelCloudSignIn() {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.approvalCancel != nil {
		close(c.approvalCancel)
		c.approvalCancel = nil
	}
}
