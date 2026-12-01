package chriscord

import (
	"archive/zip"
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"github.com/chriso13541/chriscord-ios/core/internal/cloudproto"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// fakeAccounts plays chriscord.app for one account, built with the same
// cloudproto.go functions the real service and desktop use.
func fakeAccounts(t *testing.T, username, password string, priv ed25519.PrivateKey, servers []SavedServer, pfp []byte) (*httptest.Server, *int32) {
	pubHex := hex.EncodeToString(priv.Public().(ed25519.PublicKey))
	kdf, _ := cloudproto.NewCloudKDF()
	kdf.MemKiB, kdf.Time = 19*1024, 1 // quick for the test
	auth, wrap, _ := kdf.PasswordKeys(password)
	accountKey := make([]byte, 32)
	rand.Read(accountKey)
	wrapped, _ := cloudproto.WrapAccountKey(wrap, accountKey, pubHex, cloudproto.WrapPassword)

	doc, _ := json.Marshal(vaultDoc{Format: 1, Seed: hex.EncodeToString(priv.Seed()),
		Profile: vaultProfile{CreatedAt: time.Now(), PfpUpdatedAt: 1234, Bio: "hi"}, Servers: servers})
	var zbuf bytes.Buffer
	zw := zip.NewWriter(&zbuf)
	w, _ := zw.Create("vault.json")
	w.Write(doc)
	w, _ = zw.Create("pfp.png")
	w.Write(pfp)
	zw.Close()
	const version = 7
	vault, _ := cloudproto.SealVault(accountKey, pubHex, version, zbuf.Bytes())

	var polls int32
	acct := cloudAccount{Username: username, PublicKey: pubHex, Email: "c***@example.com", VaultVersion: version}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]string
		json.NewDecoder(r.Body).Decode(&body)
		send := func(v interface{}) { json.NewEncoder(w).Encode(v) }
		switch r.URL.Path {
		case "/api/v1/prelogin":
			send(map[string]interface{}{"kdf": kdf})
		case "/api/v1/login":
			got, _ := hex.DecodeString(body["auth_key"])
			if body["username"] != username || subtle.ConstantTimeCompare(got, auth) != 1 {
				w.WriteHeader(401)
				send(map[string]string{"error": "wrong username or password"})
				return
			}
			if len(body["device"]) != 64 {
				w.WriteHeader(400)
				return
			}
			send(cloudLoginResp{Approval: "appr", Email: acct.Email, ExpiresIn: 60}) // new device
		case "/api/v1/login/approval":
			if atomic.AddInt32(&polls, 1) < 2 {
				send(map[string]string{}) // not clicked yet
				return
			}
			send(cloudLoginResp{Token: "tok", Account: acct, WrappedKey: wrapped})
		case "/api/v1/vault":
			if r.Header.Get("Authorization") != "Bearer tok" {
				w.WriteHeader(401)
				return
			}
			w.Header().Set("X-Vault-Version", strconv.Itoa(version))
			w.Write(vault)
		case "/api/v1/logout":
			send(map[string]string{})
		default:
			w.WriteHeader(404)
		}
	}))
	return srv, &polls
}

func TestCloudSignIn(t *testing.T) {
	_, priv, _ := ed25519.GenerateKey(rand.Reader)
	pfp := append([]byte("\x89PNG\r\n\x1a\n"), make([]byte, 64)...)
	srv, polls := fakeAccounts(t, "cascade", "correct horse battery", priv,
		[]SavedServer{{Domain: "http://10.0.0.5:7070", ServerKey: "k", DisplayName: "Gentleman"}}, pfp)
	defer srv.Close()

	dir := t.TempDir()
	c := NewClient(dir)
	c.SetCloudServer(srv.URL)
	rec := &eventLog{}
	c.SetHandler(rec)

	if _, err := c.CloudSignIn("cascade", "wrong password!", "Test iPhone"); err == nil || !strings.Contains(err.Error(), "wrong") {
		t.Fatalf("wrong password: %v", err)
	}
	name, err := c.CloudSignIn("cascade", "correct horse battery", "Test iPhone")
	if err != nil || name != "cascade" {
		t.Fatalf("sign in: %q %v", name, err)
	}
	if *polls < 2 || !strings.Contains(rec.String(), `cloud_approval {"email":"c***@example.com"`) {
		t.Fatalf("approval wait not reported: %s", rec.String())
	}
	if c.Fingerprint() != fingerprintOf(priv.Public().(ed25519.PublicKey)) {
		t.Fatal("wrong identity")
	}
	if !strings.Contains(c.Servers(), "Gentleman") {
		t.Fatal("vault servers not merged")
	}
	if got, _ := os.ReadFile(filepath.Join(dir, "account", "pfp.png")); !bytes.Equal(got, pfp) {
		t.Fatal("pfp not written")
	}
	if metaInt(c.readMeta(), "pfp_updated_at") != 1234 {
		t.Fatal("pfp timestamp not kept")
	}
	// The password is now this phone's passphrase for it.
	if _, err := NewClient(dir).Unlock("correct horse battery"); err != nil {
		t.Fatalf("unlock with password: %v", err)
	}
}

type eventLog struct{ b strings.Builder }

func (e *eventLog) OnEvent(kind, payload string) { e.b.WriteString(kind + " " + payload + "\n") }
func (e *eventLog) String() string               { return e.b.String() }
