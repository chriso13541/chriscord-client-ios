package chriscord

// account.go — the account key on the phone. Same files and formats as the
// desktop client (account.go there): identity.json holds the Ed25519 seed
// sealed with AES-256-GCM under an Argon2id key from the passphrase, and an
// exported account key is that plus account.json / pfp.png / servers.json,
// zipped and wrapped in a "CCAK1" container.
//
// The phone keeps exactly one account, in <dataDir>/account/.

import (
	"archive/zip"
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"

	"golang.org/x/crypto/argon2"
)

const (
	kdfTime    = 3
	kdfMemKiB  = 64 * 1024
	kdfThreads = 4
	kdfKeyLen  = 32
)

var containerMagic = []byte("CCAK1")

type encryptedIdentity struct {
	PublicKey  string    `json:"public_key"`
	KDF        string    `json:"kdf"`
	KDFSalt    string    `json:"kdf_salt"`
	KDFTime    uint32    `json:"kdf_time"`
	KDFMemKiB  uint32    `json:"kdf_memory_kib"`
	KDFThreads uint8     `json:"kdf_threads"`
	Cipher     string    `json:"cipher"`
	Nonce      string    `json:"nonce"`
	Ciphertext string    `json:"ciphertext"`
	CreatedAt  time.Time `json:"created_at"`
}

// accountMeta is account.json. Unknown fields (bio, tint…) are kept as-is
// by copying the file whole on import, not by round-tripping this struct.
type accountMeta struct {
	Username  string    `json:"username"`
	CreatedAt time.Time `json:"created_at"`
}

func (c *Client) accountDir() string { return filepath.Join(c.dataDir, "account") }

func fingerprintOf(pub []byte) string {
	h := hex.EncodeToString(pub)
	if len(h) > 16 {
		return h[:16]
	}
	return h
}

func gcmFromPassphrase(passphrase string, salt []byte, t, mem uint32, threads uint8) (cipher.AEAD, error) {
	key := argon2.IDKey([]byte(passphrase), salt, t, mem, threads, kdfKeyLen)
	defer clear(key)
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	return cipher.NewGCM(block)
}

func decryptIdentityBytes(raw []byte, passphrase string) (ed25519.PrivateKey, error) {
	var id encryptedIdentity
	if err := json.Unmarshal(raw, &id); err != nil {
		return nil, fmt.Errorf("identity.json is corrupt: %w", err)
	}
	pub, err1 := hex.DecodeString(id.PublicKey)
	salt, err2 := hex.DecodeString(id.KDFSalt)
	nonce, err3 := hex.DecodeString(id.Nonce)
	ct, err4 := hex.DecodeString(id.Ciphertext)
	if err := errors.Join(err1, err2, err3, err4); err != nil || len(pub) != ed25519.PublicKeySize {
		return nil, errors.New("identity.json is corrupt")
	}
	gcm, err := gcmFromPassphrase(passphrase, salt, id.KDFTime, id.KDFMemKiB, id.KDFThreads)
	if err != nil {
		return nil, err
	}
	seed, err := gcm.Open(nil, nonce, ct, nil)
	if err != nil {
		return nil, errors.New("incorrect passphrase")
	}
	defer clear(seed)
	priv := ed25519.NewKeyFromSeed(seed)
	if !bytes.Equal(priv.Public().(ed25519.PublicKey), pub) {
		return nil, errors.New("identity.json is corrupt (key mismatch)")
	}
	return priv, nil
}

func encryptIdentity(priv ed25519.PrivateKey, passphrase string) ([]byte, error) {
	salt := make([]byte, 16)
	if _, err := rand.Read(salt); err != nil {
		return nil, err
	}
	gcm, err := gcmFromPassphrase(passphrase, salt, kdfTime, kdfMemKiB, kdfThreads)
	if err != nil {
		return nil, err
	}
	nonce := make([]byte, gcm.NonceSize())
	if _, err := rand.Read(nonce); err != nil {
		return nil, err
	}
	id := encryptedIdentity{
		PublicKey: hex.EncodeToString(priv.Public().(ed25519.PublicKey)), KDF: "argon2id",
		KDFSalt: hex.EncodeToString(salt), KDFTime: kdfTime, KDFMemKiB: kdfMemKiB, KDFThreads: kdfThreads,
		Cipher: "aes-256-gcm", Nonce: hex.EncodeToString(nonce),
		Ciphertext: hex.EncodeToString(gcm.Seal(nil, nonce, priv.Seed(), nil)), CreatedAt: time.Now().UTC(),
	}
	return json.MarshalIndent(id, "", "  ")
}

func decryptContainer(data []byte, passphrase string) ([]byte, error) {
	rest := data[len(containerMagic):]
	const saltLen, nonceLen = 16, 12
	if len(rest) < saltLen+nonceLen {
		return nil, errors.New("account key file is corrupt")
	}
	gcm, err := gcmFromPassphrase(passphrase, rest[:saltLen], kdfTime, kdfMemKiB, kdfThreads)
	if err != nil {
		return nil, err
	}
	plain, err := gcm.Open(nil, rest[saltLen:saltLen+nonceLen], rest[saltLen+nonceLen:], nil)
	if err != nil {
		return nil, errors.New("incorrect passphrase")
	}
	return plain, nil
}

// HasAccount reports whether an account key is stored on this device.
func (c *Client) HasAccount() bool {
	_, err := os.Stat(filepath.Join(c.accountDir(), "identity.json"))
	return err == nil
}

// StoredUsername is the stored account's name, readable before unlocking.
func (c *Client) StoredUsername() string {
	raw, err := os.ReadFile(filepath.Join(c.accountDir(), "account.json"))
	if err != nil {
		return ""
	}
	var m accountMeta
	_ = json.Unmarshal(raw, &m)
	return m.Username
}

// ImportAccount takes the bytes of an account key exported from the desktop
// app (Settings → Account → Export), checks the passphrase, stores it and
// unlocks it. Servers saved in the key (with their join keys) are merged
// into this device's server list. Returns the username.
func (c *Client) ImportAccount(data []byte, passphrase string) (string, error) {
	zipBytes := data
	if bytes.HasPrefix(data, containerMagic) {
		var err error
		if zipBytes, err = decryptContainer(data, passphrase); err != nil {
			return "", err
		}
	}
	zr, err := zip.NewReader(bytes.NewReader(zipBytes), int64(len(zipBytes)))
	if err != nil {
		return "", errors.New("that file isn't a chriscord account key")
	}
	files := map[string][]byte{}
	for _, f := range zr.File {
		name := filepath.Base(f.Name)
		switch name {
		case "identity.json", "account.json", "pfp.png", "banner.png", "servers.json", "client-settings.json":
		default:
			continue
		}
		if f.UncompressedSize64 > 32<<20 {
			continue
		}
		rc, err := f.Open()
		if err != nil {
			continue
		}
		b, _ := io.ReadAll(io.LimitReader(rc, 32<<20))
		rc.Close()
		files[name] = b
	}
	if files["identity.json"] == nil {
		return "", errors.New("no identity.json in that account key")
	}
	priv, err := decryptIdentityBytes(files["identity.json"], passphrase)
	if err != nil {
		return "", err
	}

	dir := c.accountDir()
	os.RemoveAll(dir) // one account per device for now
	if err := os.MkdirAll(dir, 0700); err != nil {
		return "", err
	}
	for _, name := range []string{"identity.json", "account.json", "pfp.png", "banner.png", "client-settings.json"} {
		if b := files[name]; b != nil {
			if err := os.WriteFile(filepath.Join(dir, name), b, 0600); err != nil {
				return "", err
			}
		}
	}
	if files["account.json"] == nil {
		meta, _ := json.Marshal(accountMeta{Username: "unnamed", CreatedAt: time.Now().UTC()})
		os.WriteFile(filepath.Join(dir, "account.json"), meta, 0600)
	}
	if b := files["servers.json"]; b != nil {
		var bundled []SavedServer
		if json.Unmarshal(b, &bundled) == nil {
			c.mergeServers(bundled)
		}
	}
	return c.setUnlocked(priv)
}

// CreateAccount makes a brand-new identity on this device. Most people will
// want ImportAccount instead, so the phone is the same account as the desktop.
func (c *Client) CreateAccount(username, passphrase string) (string, error) {
	username = strings.TrimSpace(username)
	if username == "" || passphrase == "" {
		return "", errors.New("username and passphrase are both needed")
	}
	_, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		return "", err
	}
	idJSON, err := encryptIdentity(priv, passphrase)
	if err != nil {
		return "", err
	}
	dir := c.accountDir()
	os.RemoveAll(dir)
	if err := os.MkdirAll(dir, 0700); err != nil {
		return "", err
	}
	meta, _ := json.MarshalIndent(accountMeta{Username: username, CreatedAt: time.Now().UTC()}, "", "  ")
	if err := os.WriteFile(filepath.Join(dir, "identity.json"), idJSON, 0600); err != nil {
		return "", err
	}
	if err := os.WriteFile(filepath.Join(dir, "account.json"), meta, 0600); err != nil {
		return "", err
	}
	return c.setUnlocked(priv)
}

// Unlock decrypts the stored account with its passphrase (Argon2id: takes
// about a second on a phone — call it off the main thread).
func (c *Client) Unlock(passphrase string) (string, error) {
	raw, err := os.ReadFile(filepath.Join(c.accountDir(), "identity.json"))
	if err != nil {
		return "", errors.New("no account on this device yet")
	}
	priv, err := decryptIdentityBytes(raw, passphrase)
	if err != nil {
		return "", err
	}
	return c.setUnlocked(priv)
}

// UnlockSeed unlocks from a seed kept in the iOS Keychain (see
// ExportSeedHex) so the app can skip the passphrase after the first time.
func (c *Client) UnlockSeed(seedHex string) (string, error) {
	seed, err := hex.DecodeString(seedHex)
	if err != nil || len(seed) != ed25519.SeedSize {
		return "", errors.New("saved sign-in is corrupt")
	}
	defer clear(seed)
	priv := ed25519.NewKeyFromSeed(seed)
	raw, err := os.ReadFile(filepath.Join(c.accountDir(), "identity.json"))
	if err != nil {
		return "", errors.New("no account on this device yet")
	}
	var id encryptedIdentity
	_ = json.Unmarshal(raw, &id)
	if !strings.EqualFold(id.PublicKey, hex.EncodeToString(priv.Public().(ed25519.PublicKey))) {
		return "", errors.New("saved sign-in is for a different account")
	}
	return c.setUnlocked(priv)
}

// ExportSeedHex returns the unlocked account's seed, for the Swift side to
// put in the Keychain. Never send it anywhere else.
func (c *Client) ExportSeedHex() string {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.id == nil {
		return ""
	}
	return hex.EncodeToString(c.id.idPriv.Seed())
}

// Fingerprint is the unlocked account's short fingerprint ("" if locked).
func (c *Client) Fingerprint() string {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.id == nil {
		return ""
	}
	return fingerprintOf(c.id.idPub)
}

// ForgetAccount deletes the account key from this device.
func (c *Client) ForgetAccount() {
	c.Disconnect()
	c.mu.Lock()
	c.id = nil
	c.mu.Unlock()
	os.RemoveAll(c.accountDir())
}

func (c *Client) setUnlocked(priv ed25519.PrivateKey) (string, error) {
	id, err := newIdentity(priv)
	if err != nil {
		return "", err
	}
	c.mu.Lock()
	c.id = id
	c.mu.Unlock()
	return c.StoredUsername(), nil
}
