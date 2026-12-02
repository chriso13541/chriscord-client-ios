package chriscord

import (
	"crypto/ed25519"
	"crypto/mlkem"
	"encoding/hex"
	"encoding/json"
	"sync"
	"testing"
	"time"

	"golang.org/x/crypto/curve25519"
)

// Values made by the desktop's own e2ee_frame.go and pqcrypt.go (same
// inputs as below), so the phone and the desktop are known to agree on
// the wire format.
const (
	desktopFrame = "aa0f117bc9afe2b1dba26232789bd0d2fba0d5f05ba84235867b9ae9867623e8dd0000004d03cce2"
	desktopCode  = "56037 76365 64226 84450"
	desktopBox   = "e27d1eef6a1882efaff105b48db74943830620de53858616fe5bd19eb1a7744b5620eea207d2b24c1cc2c62fb6d07e4c5b0aae700c2a8d28111b0f3b7a85db13f514ec90ebc31846e901caa9d3729d0d7a16186a4abc8aaf9bdd7a8d2ccafaebd2f05814d730935bd49b67074460b55c8f5277088b9d369fead31cfaf30f8e08b2462bab304bbc7456aeb1f04d65998345b798cbdbadfbc6198380113386e791572599ccf111d0772a811b08387c3c24794e26dc7e045e29a08c12e30e513ec1a5ed53d853e831fe451254daa98c69a4480848ffe1bbc2b611ba27c1cf8f3c0f31096b6f56cf0248e80b156975fed3a1a1bad777c99036e0e9442310b95992904446a7f5c879d0df5c5de5370b1fd08a787257b88047c83bbf1c7b048b6075966879446ded4aebb2764e4e9d95087af4619751da01457b49a12af9524c91f2837ad65310ee1328c8cfad1bdb6d21ed3ae9db3607f7585e8cd71739dc2a21ee844c0d57cacac6cd6e0aee4da4467a1190ddd25c9fa2aad1b59892f7abd65f45907cd75b736cde4b516edc883f991c492c36fd25244f73d411cdfb681e30b71342c6549c958f22c7ea4dd3ca5a21b35fcdc13532d588ff7120e52ad71264153be92f9eda3b1fe9ba356b3bee26df6f3e07313c250e46253c0ade5a4e499977e3d9fcaed3d9a69c946bd8d9c3863a8c68a98cdb5d35a1712dee4cf8c9584ab7c346a2cb058d66702c663766e6b9c7b2fc03ffbf237aaf8fbc347034bf85fae04610b347efa4785a91e98553b9bd3ac8a7a75da49de41c0a6a929af8cc18ecdeb3e3953d2053d29fab07c8532cd254b4b62103b9a497c44ae9a515347b229bd59fad910a851b9ef554ab911b71e2908928bb90af8e11114d61f1592d46229f35eefd57430e8a3232404fe8bd0581e5ebb92c525900dec9293b60ea1624ca608ffeeaf41976bd5662a88e6eb1081feaec725962df3f9a8bd91f222ce190311b08f32e1aa53fb40f9b651b8a2b452c595af52688b9c69973988472b1f83d4d055df98d0f03a649fef944817ca2d1268c5383d7b7f1a20cfe5b0678b94b217538de5da6c55d3323d673865d693e5306b1c0c5a1087c56f0563d0e33bfd6f5d141b668144b10db78322829674ff57d2ae6b924105c5fa427431b2a4178eb41251506312937e6e10bfdbc6c7c6b94aa6b38ed13c2613d28187a8e934456fcaf9af7135276b7cc38b8e2e08e9b7d8108576d0555793f033a053fd16abb5feede4805e365903fbb20048bf9626d4d65f9f7320284f763a05ae6482a907775464e20201735c48e94b40a307b270fd249450c041a1148645ab91bcb24fb98fcd6e35139b398472ad35f3f3c7a03230b810a05a265ebc5a9d9fe7f1d79cae598e0118d0ff21c02a3b5c58572be20fbe2ef462b0391d1c77bc428a573eff7c977088cefcfc9d5b0779bead4a91e15fe0ae667ed1c47bedae9568fdc3241cabd3867ca540333860569713a03c18a71ebdeca78a89ae21a4ed0851e9327bb726b63788e47d2f7967dd25be37efaaae2dd61ddfd9c00351b58132411ace5c0267789e926756fa01eea92d72310750f458414ad012efccfcde307a4d9e725b9606c29608786"
	desktopSig   = "6cbc976104e343e064604d4191c9f0ba2fd573ab2ca6665cccb799f1baca94d269896d52b6c80719fc2361e8388247ffe6dc238ab9f622ae167030e6b3cb490d"
)

func katSeed(b byte, n int) []byte {
	s := make([]byte, n)
	for i := range s {
		s[i] = b + byte(i)
	}
	return s
}

func TestVoiceFrameMatchesDesktop(t *testing.T) {
	aead, _ := newFrameAEAD(katSeed(1, 32))
	got := hex.EncodeToString(sealFrameWith(aead, 3, 77, kindAudio, []byte("opus-packet-bytes")))
	if got != desktopFrame {
		t.Fatalf("sealed frame differs from the desktop's:\n got %s\nwant %s", got, desktopFrame)
	}
	raw, _ := hex.DecodeString(desktopFrame)
	sealed, kid, counter, err := frameHeader(kindAudio, raw)
	if err != nil || kid != 3 || counter != 77 {
		t.Fatalf("header: kid %d counter %d err %v", kid, counter, err)
	}
	plain, err := openSealed(aead, kindAudio, sealed)
	if err != nil || string(plain) != "opus-packet-bytes" {
		t.Fatalf("open: %q %v", plain, err)
	}
	if _, err := openSealed(aead, 'v', sealed); err == nil {
		t.Fatal("an audio frame opened as video")
	}
	if c := callCode(map[string]string{"chris": "AABB", "qwrtey": "ccdd", "RyanSGuy": "0011"}); c != desktopCode {
		t.Fatalf("call code %s, desktop %s", c, desktopCode)
	}
}

func TestVoiceKeyFromDesktopUnwraps(t *testing.T) {
	var aPriv, bPriv [32]byte
	copy(aPriv[:], katSeed(10, 32))
	copy(bPriv[:], katSeed(50, 32))
	ap, _ := curve25519.X25519(aPriv[:], curve25519.Basepoint)
	bp, _ := curve25519.X25519(bPriv[:], curve25519.Basepoint)
	var aPub, bPub [32]byte
	copy(aPub[:], ap)
	copy(bPub[:], bp)
	bDK, _ := mlkem.NewDecapsulationKey768(katSeed(90, 64))
	box, _ := hex.DecodeString(desktopBox)
	key, err := unwrapKey(bPriv, bPub, aPub, bDK, "board1", "alice", "bob", 5, box)
	if err != nil || hex.EncodeToString(key) != hex.EncodeToString(katSeed(200, 32)) {
		t.Fatalf("desktop's wrapped key didn't unwrap: %v", err)
	}
	idPriv := ed25519.NewKeyFromSeed(katSeed(7, 32))
	sig, _ := hex.DecodeString(desktopSig)
	if !verifyHello(idPriv.Public().(ed25519.PublicKey), "board1", "alice", aPub[:], bDK.EncapsulationKey().Bytes(), sig) {
		t.Fatal("desktop's hello signature didn't verify")
	}
}

func TestReplayWindow(t *testing.T) {
	var w replayWindow
	for _, c := range []uint32{5, 6, 4, 10} {
		if !w.check(c) {
			t.Fatalf("%d refused", c)
		}
	}
	if w.check(6) || w.check(10) {
		t.Fatal("a repeat was accepted")
	}
	if !w.check(10000) || w.check(10000-5000) {
		t.Fatal("window didn't slide")
	}
}

// ── Two apps in one call, through a pretend server ────────────────────────

type relay struct {
	mu    sync.Mutex
	queue []relayed
	peers map[string]*Client
	drop  func(from string, msg map[string]interface{}) bool // lost on the way
}

type relayed struct {
	from string
	msg  map[string]interface{}
}

func (r *relay) transport(from string) func(v interface{}) error {
	return func(v interface{}) error {
		r.mu.Lock()
		r.queue = append(r.queue, relayed{from, v.(map[string]interface{})})
		r.mu.Unlock()
		return nil
	}
}

// pump delivers what's queued, as the server does: to everyone in the
// channel (or just "to"), with the sender's name and identity key.
func (r *relay) pump() {
	for {
		r.mu.Lock()
		if len(r.queue) == 0 {
			r.mu.Unlock()
			return
		}
		m := r.queue[0]
		r.queue = r.queue[1:]
		drop := r.drop
		r.mu.Unlock()
		if drop != nil && drop(m.from, m.msg) {
			continue
		}
		for name, c := range r.peers {
			to, _ := m.msg["to"].(string)
			if name == m.from || (to != "" && to != name) {
				continue
			}
			out := map[string]interface{}{"type": "voice_e2ee", "board_id": m.msg["board_id"], "from": m.from,
				"from_key": r.peers[m.from].id.idHex, "data": m.msg["data"]}
			if to != "" {
				out["to"] = to
			}
			b, _ := json.Marshal(out)
			c.callKeys.handleMessage(b)
		}
	}
}

func callPeer(t *testing.T, name string, priv ed25519.PrivateKey, r *relay) *Client {
	c := NewClient(t.TempDir())
	id, err := newIdentity(priv)
	if err != nil {
		t.Fatal(err)
	}
	c.id, c.username, c.domain = id, name, "http://server"
	c.callKeys.transport = r.transport(name)
	r.peers[name] = c
	return c
}

func TestCallKeysBetweenTwoApps(t *testing.T) {
	alice, bob := newRK(), newRK()
	l := startLog(t, alice, RosterPolicy{Approvers: "owner", Need: "1"},
		[]RosterMember{rosterMemberOf(alice), rosterMemberOf(bob)}, nil,
		[]RosterAccess{{Board: "voice1", All: true}})

	r := &relay{peers: map[string]*Client{}}
	a := callPeer(t, "alice", alice.priv, r)
	b := callPeer(t, "bob", bob.priv, r)
	for _, c := range []*Client{a, b} {
		c.roster.r, c.roster.state = l.r, rosterActive
	}
	state := map[string][]string{"voice1": {"alice", "bob"}}
	a.callKeys.updateRoster(state)
	a.callKeys.begin("voice1")
	b.callKeys.updateRoster(state)
	b.callKeys.begin("voice1")
	for i := 0; i < 15; i++ { // hellos, keys, and any rotation they set off
		r.pump()
		time.Sleep(100 * time.Millisecond)
	}
	time.Sleep(switchDelay)

	for _, pair := range [][2]*Client{{a, b}, {b, a}} {
		from, to := pair[0], pair[1]
		frame := from.callKeys.seal(kindAudio, []byte("hello from "+from.username))
		plain, ok := to.callKeys.open(from.username, kindAudio, frame)
		if !ok || string(plain) != "hello from "+from.username {
			t.Fatalf("%s couldn't hear %s", to.username, from.username)
		}
		if _, ok := to.callKeys.open(from.username, kindAudio, frame); ok {
			t.Fatal("a replayed frame was played")
		}
	}
	sa, sb := a.callKeys.snapshot(), b.callKeys.snapshot()
	if sa.Code != sb.Code || sa.Code == "" {
		t.Fatalf("call codes differ: %q vs %q", sa.Code, sb.Code)
	}
	if len(sa.Peers) != 1 || sa.Peers[0].Status != "ok" || sa.NoKeys != "" {
		t.Fatalf("alice sees %+v", sa)
	}

	// Someone the member list doesn't let in never gets a key: they can't
	// hear the call, though the server put them in it.
	eve := newRK()
	e := callPeer(t, "eve", eve.priv, r)
	e.roster.r, e.roster.state = l.r, rosterActive
	state = map[string][]string{"voice1": {"alice", "bob", "eve"}}
	for _, c := range []*Client{a, b, e} {
		c.callKeys.updateRoster(state)
	}
	e.callKeys.begin("voice1")
	for i := 0; i < 15; i++ {
		r.pump()
		time.Sleep(100 * time.Millisecond)
	}
	time.Sleep(switchDelay)
	frame := a.callKeys.seal(kindAudio, []byte("secret"))
	if _, ok := e.callKeys.open("alice", kindAudio, frame); ok {
		t.Fatal("eve, who isn't on the member list, heard alice")
	}
	if plain, ok := b.callKeys.open("alice", kindAudio, frame); !ok || string(plain) != "secret" {
		t.Fatal("bob lost alice after eve turned up")
	}
}

// Without a member list, the phone hands its key to nobody (as the desktop).
func TestNoRosterNoKeys(t *testing.T) {
	alice, bob := newRK(), newRK()
	r := &relay{peers: map[string]*Client{}}
	a := callPeer(t, "alice", alice.priv, r)
	b := callPeer(t, "bob", bob.priv, r)
	state := map[string][]string{"voice1": {"alice", "bob"}}
	a.callKeys.updateRoster(state)
	b.callKeys.updateRoster(state)
	a.callKeys.begin("voice1")
	b.callKeys.begin("voice1")
	for i := 0; i < 8; i++ {
		r.pump()
		time.Sleep(100 * time.Millisecond)
	}
	frame := a.callKeys.seal(kindAudio, []byte("x"))
	if _, ok := b.callKeys.open("alice", kindAudio, frame); ok {
		t.Fatal("a key went out with no member list")
	}
	if a.callKeys.snapshot().NoKeys == "" {
		t.Fatal("the snapshot doesn't say why nobody can hear")
	}
}

// Someone already in the call never got this phone's key (a message lost
// while it joined): once the call connects, saying hello again gets it to
// them, without leaving and joining again.
func TestRehelloResendsLostKeys(t *testing.T) {
	alice, bob := newRK(), newRK()
	l := startLog(t, alice, RosterPolicy{Approvers: "owner", Need: "1"},
		[]RosterMember{rosterMemberOf(alice), rosterMemberOf(bob)}, nil,
		[]RosterAccess{{Board: "voice1", All: true}})
	r := &relay{peers: map[string]*Client{}}
	a := callPeer(t, "alice", alice.priv, r)
	b := callPeer(t, "bob", bob.priv, r)
	for _, c := range []*Client{a, b} {
		c.roster.r, c.roster.state = l.r, rosterActive
	}
	a.callKeys.updateRoster(map[string][]string{"voice1": {"alice"}})
	a.callKeys.begin("voice1")
	a.callKeys.seal(kindAudio, []byte("talking alone"))
	// bob joins; every key bob sends is lost on the way
	r.drop = func(from string, m map[string]interface{}) bool {
		d, _ := m["data"].(map[string]interface{})
		return from == "bob" && d["t"] == "key"
	}
	st := map[string][]string{"voice1": {"alice", "bob"}}
	a.callKeys.updateRoster(st)
	b.callKeys.updateRoster(st)
	b.callKeys.begin("voice1")
	for i := 0; i < 12; i++ {
		b.callKeys.seal(kindAudio, []byte("y"))
		r.pump()
		time.Sleep(100 * time.Millisecond)
	}
	time.Sleep(switchDelay)
	if _, ok := a.callKeys.open("bob", kindAudio, b.callKeys.seal(kindAudio, []byte("bob"))); ok {
		t.Fatal("the test's lost keys got through anyway")
	}
	// The call connects: hello again, nothing lost this time.
	r.drop = nil
	b.callKeys.rehello()
	for i := 0; i < 5; i++ {
		r.pump()
		time.Sleep(50 * time.Millisecond)
	}
	if _, ok := a.callKeys.open("bob", kindAudio, b.callKeys.seal(kindAudio, []byte("bob"))); !ok {
		t.Fatal("alice still can't hear bob after his hello again")
	}
}
