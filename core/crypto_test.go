package chriscord

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func testIdentity(t *testing.T) *identity {
	t.Helper()
	_, priv, _ := ed25519.GenerateKey(rand.Reader)
	id, err := newIdentity(priv)
	if err != nil {
		t.Fatal(err)
	}
	return id
}

func TestBoxAndMessageRoundTrip(t *testing.T) {
	sender, me := testIdentity(t), testIdentity(t)
	key := make([]byte, 32)
	rand.Read(key)
	box, err := sealBox(sender, me.idHex, me.encPub, me.pqDK.EncapsulationKey(), "b", 2, key)
	if err != nil {
		t.Fatal(err)
	}
	got, classical, err := openBox(me, sender.idHex, sender.encPub, "b", 2, box)
	if err != nil || classical || hex.EncodeToString(got) != hex.EncodeToString(key) {
		t.Fatalf("box didn't round-trip: %v", err)
	}
	// Bound to the board and generation.
	if _, _, err := openBox(me, sender.idHex, sender.encPub, "other", 2, box); err == nil {
		t.Fatal("box opened for the wrong board")
	}

	p := textPlain{U: "chris", T: "hi"}
	signPlain(&p, "b", 2, sender)
	content, err := sealPlain(key, "b", 2, p)
	if err != nil {
		t.Fatal(err)
	}
	gen, blob, ok := parseText(content)
	if !ok || gen != 2 {
		t.Fatal("parseText")
	}
	back, err := openText(key, "b", gen, blob)
	if err != nil || back.T != "hi" || !msgSigCheck(back.K, back.S, msgSigMessage("b", 2, back.U, back.T, nil, nil)) {
		t.Fatalf("message didn't round-trip: %v", err)
	}
}

// TestDesktopVectors opens a box, message and signature sealed by verbatim
// copies of the desktop client's functions (set CHRISCORD_VECTORS to the
// JSON they wrote), and writes ones sealed here for the reverse check
// (CHRISCORD_VECTORS_OUT).
func TestDesktopVectors(t *testing.T) {
	path := os.Getenv("CHRISCORD_VECTORS")
	if path == "" {
		t.Skip("CHRISCORD_VECTORS not set")
	}
	var v struct {
		SenderSeed                      string `json:"sender_seed"`
		RecipientSeed                   string `json:"recipient_seed"`
		Board, Key, Content, Text, User string
		Gen                             int
		PQBox                           string `json:"pq_box"`
		ClassicBox                      string `json:"classic_box"`
	}
	b, _ := os.ReadFile(path)
	if err := json.Unmarshal(b, &v); err != nil {
		t.Fatal(err)
	}
	ss, _ := hex.DecodeString(v.SenderSeed)
	rs, _ := hex.DecodeString(v.RecipientSeed)
	s, _ := newIdentity(ed25519.NewKeyFromSeed(ss))
	r, _ := newIdentity(ed25519.NewKeyFromSeed(rs))

	for name, box := range map[string]string{"pq": v.PQBox, "classic": v.ClassicBox} {
		key, classical, err := openBox(r, s.idHex, s.encPub, v.Board, v.Gen, box)
		if err != nil || hex.EncodeToString(key) != v.Key || classical != (name == "classic") {
			t.Fatalf("%s box from desktop didn't open: %v", name, err)
		}
	}
	key, _ := hex.DecodeString(v.Key)
	gen, blob, _ := parseText(v.Content)
	p, err := openText(key, v.Board, gen, blob)
	if err != nil || p.T != v.Text {
		t.Fatalf("desktop message didn't open: %v", err)
	}
	if !msgSigCheck(p.K, p.S, msgSigMessage(v.Board, gen, p.U, p.T, msgSigFiles(p.A), msgSigPreviewOf(p.L))) {
		t.Fatal("desktop signature (with attachment + preview) didn't verify")
	}

	if out := os.Getenv("CHRISCORD_VECTORS_OUT"); out != "" {
		k := make([]byte, 32)
		rand.Read(k)
		box, _ := sealBox(s, r.idHex, r.encPub, r.pqDK.EncapsulationKey(), v.Board, v.Gen, k)
		mp := textPlain{U: "phone", T: "hello from iOS 📱"}
		signPlain(&mp, v.Board, v.Gen, s)
		content, _ := sealPlain(k, v.Board, v.Gen, mp)
		o, _ := json.Marshal(map[string]interface{}{
			"sender_seed": v.SenderSeed, "recipient_seed": v.RecipientSeed, "board": v.Board, "gen": v.Gen,
			"key": hex.EncodeToString(k), "pq_box": box, "content": content, "text": mp.T, "user": mp.U,
		})
		os.WriteFile(out, o, 0600)
	}
}

func TestImportAccountKey(t *testing.T) {
	dir := t.TempDir()
	c := NewClient(dir)
	_, priv, _ := ed25519.GenerateKey(rand.Reader)
	idJSON, err := encryptIdentity(priv, "pw")
	if err != nil {
		t.Fatal(err)
	}
	// Build a desktop-style export: zip → CCAK1 container.
	zipBytes := makeZip(t, map[string]string{
		"identity.json": string(idJSON),
		"account.json":  `{"username":"chris","bio":"kept as-is"}`,
		"servers.json":  `[{"domain":"http://10.0.0.5:7070","server_key":"sekrit","display_name":"Home","last_username":"chris"}]`,
	})
	container := sealContainerForTest(t, zipBytes, "pw")

	if _, err := c.ImportAccount(container, "wrong"); err == nil || !strings.Contains(err.Error(), "incorrect") {
		t.Fatalf("wrong passphrase: %v", err)
	}
	name, err := c.ImportAccount(container, "pw")
	if err != nil || name != "chris" {
		t.Fatalf("import: %q %v", name, err)
	}
	if !strings.Contains(c.Servers(), "sekrit") {
		t.Fatal("servers.json wasn't merged")
	}
	b, _ := os.ReadFile(filepath.Join(dir, "account", "account.json"))
	if !strings.Contains(string(b), "kept as-is") {
		t.Fatal("account.json wasn't copied whole")
	}
	// Fresh client: unlock by passphrase, then by Keychain seed.
	c2 := NewClient(dir)
	if _, err := c2.Unlock("pw"); err != nil {
		t.Fatal(err)
	}
	seed := c2.ExportSeedHex()
	c3 := NewClient(dir)
	if _, err := c3.UnlockSeed(seed); err != nil || c3.Fingerprint() != c2.Fingerprint() {
		t.Fatal("unlock with seed")
	}
}

func TestParseInvite(t *testing.T) {
	if ParseInvite("https://chat.example.com/invite/AbC123xyz") == "" {
		t.Fatal("plain invite")
	}
	if !strings.Contains(ParseInvite("http://10.0.0.5:7070/invite/AbC123xyz#k="+strings.Repeat("a", 43)), `"signed":true`) {
		t.Fatal("signed invite")
	}
	if ParseInvite("https://example.com/whatever") != "" {
		t.Fatal("non-invite parsed")
	}
}

var _ = base64.StdEncoding
