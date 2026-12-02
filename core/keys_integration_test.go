//go:build integration

package chriscord

// The phone making channel keys, against a real chriscord-server with a
// signed member list (the owner key lets the test make alice the owner):
//
//	CHRISCORD_TEST_SERVER=http://127.0.0.1:7070 CHRISCORD_TEST_KEY=<server key> \
//	CHRISCORD_TEST_OWNER_KEY=<owner key> go test -tags integration -run PhoneMakesKeys -v ./...
//
// The server must be fresh (no member list yet).

import (
	"bytes"
	"encoding/json"
	"net/http"
	"os"
	"strings"
	"testing"
	"time"
)

func postRoster(t *testing.T, c *Client, e RosterEntry) {
	t.Helper()
	if err := c.call("POST", "/api/roster", map[string]interface{}{"body": e.Body, "sigs": e.Sigs}, nil); err != nil {
		t.Fatalf("roster: %v", err)
	}
}

// makeOwner makes c the server's owner (needs the owner key).
func makeOwner(t *testing.T, server, ownerKey string, c *Client) {
	t.Helper()
	b, _ := json.Marshal(map[string]string{"username": c.Username()})
	req, _ := http.NewRequest("POST", server+"/api/admin/owner", bytes.NewReader(b))
	req.Header.Set("X-Owner-Key", ownerKey)
	req.Header.Set("Content-Type", "application/json")
	if resp, err := http.DefaultClient.Do(req); err != nil || resp.StatusCode != 200 {
		t.Fatalf("set owner: %v %v", err, resp)
	}
}

// startMemberList: owner starts the server's signed member list with
// members, everyone reading boards; waits until each member's app has it.
func startMemberList(t *testing.T, owner *Client, members []*Client, boards ...string) RosterEntry {
	t.Helper()
	o := rk{owner.id.idPriv, owner.id.idHex}
	op := newRosterOp("", o.hex, opStart)
	op.Policy = &RosterPolicy{Approvers: "owner", Need: "1"}
	for _, m := range members {
		op.Members = append(op.Members, RosterMember{Key: m.id.idHex, Kind: kindMember})
	}
	for _, b := range boards {
		op.Access = append(op.Access, RosterAccess{Board: b, All: true})
	}
	start, err := makeRosterEntry(op, o.priv)
	if err != nil {
		t.Fatal(err)
	}
	postRoster(t, owner, start)
	for _, m := range members {
		for i := 0; m.roster.whyNoKeys() != "" && i < 40; i++ {
			time.Sleep(100 * time.Millisecond)
		}
		if why := m.roster.whyNoKeys(); why != "" {
			t.Fatalf("%s didn't take the member list: %s", m.Username(), why)
		}
	}
	return start
}

func TestIntegrationPhoneMakesKeys(t *testing.T) {
	server, skey, okey := os.Getenv("CHRISCORD_TEST_SERVER"), os.Getenv("CHRISCORD_TEST_KEY"), os.Getenv("CHRISCORD_TEST_OWNER_KEY")
	if server == "" || okey == "" {
		t.Skip("CHRISCORD_TEST_SERVER / CHRISCORD_TEST_OWNER_KEY not set")
	}
	suffix := time.Now().Format("150405")
	alice, aliceEv := newUser(t, "deskowner"+suffix)
	phone, phoneEv := newUser(t, "phonekeys"+suffix)
	if err := alice.Connect(server, skey); err != nil {
		t.Fatal(err)
	}
	if err := phone.Connect(server, skey); err != nil {
		t.Fatal(err)
	}
	makeOwner(t, server, okey, alice)

	roomsJSON, _ := phone.Rooms()
	var rooms []room
	json.Unmarshal([]byte(roomsJSON), &rooms)
	boardID := ""
	for _, r := range rooms {
		if r.RoomType == "text" && len(r.Boards) > 0 {
			boardID = r.Boards[0].ID
		}
	}
	if boardID == "" {
		t.Fatal("no text channel")
	}

	// Before there's a member list: the phone won't make keys.
	time.Sleep(500 * time.Millisecond)
	if err := phone.Send(boardID, "too early", ""); err == nil || !strings.Contains(err.Error(), "signed member list") {
		t.Fatalf("expected a refusal without a member list, got %v", err)
	}

	// alice starts the list: herself and the phone, everyone reads the channel.
	owner := rk{alice.id.idPriv, alice.id.idHex}
	start := startMemberList(t, alice, []*Client{alice, phone}, boardID)

	// The channel has no key: the phone makes the first one, for both.
	if err := phone.Subscribe(boardID); err != nil {
		t.Fatal(err)
	}
	phoneEv.wait(t, "history", nil)
	if err := phone.Send(boardID, "first words from the phone "+suffix, ""); err != nil {
		t.Fatalf("the phone couldn't send: %v", err)
	}
	if bk, _ := phone.e2.fetch(boardID); bk.latest != 1 {
		t.Fatalf("expected generation 1, got %d", bk.latest)
	}
	if err := alice.Subscribe(boardID); err != nil {
		t.Fatal(err)
	}
	h := aliceEv.wait(t, "history", func(p string) bool { return strings.Contains(p, "first words from the phone "+suffix) })
	if strings.Contains(h, `"e2ee":"locked"`) {
		t.Fatalf("alice couldn't open the phone's key: %.300s", h)
	}

	// carol joins and is added to the list: the phone shares the key it
	// made with her (runPending), and she reads the history.
	carol, carolEv := newUser(t, "carolkeys"+suffix)
	if err := carol.Connect(server, skey); err != nil {
		t.Fatal(err)
	}
	time.Sleep(500 * time.Millisecond)
	carol.e2.ensurePublished()
	add := newRosterOp("", owner.hex, opAdd)
	add.Roster = start.listID(t)
	add.Key, add.Kind = carol.id.idHex, kindMember
	e, err := makeRosterEntry(add, owner.priv)
	if err != nil {
		t.Fatal(err)
	}
	postRoster(t, alice, e)
	time.Sleep(time.Second) // the phone hears the list changed
	phone.roster.refresh()
	phone.e2.runPending()
	if err := carol.Subscribe(boardID); err != nil {
		t.Fatal(err)
	}
	h = carolEv.wait(t, "history", func(p string) bool { return strings.Contains(p, "first words from the phone "+suffix) })
	if strings.Contains(h, `"e2ee":"locked"`) {
		t.Fatalf("carol didn't get the key from the phone: %.300s", h)
	}

	// carol is taken off the list: the phone's next message starts a new key
	// she doesn't get.
	rm := newRosterOp("", owner.hex, opRemove)
	rm.Roster = add.Roster
	rm.Key = carol.id.idHex
	e, err = makeRosterEntry(rm, owner.priv)
	if err != nil {
		t.Fatal(err)
	}
	postRoster(t, alice, e)
	time.Sleep(time.Second)
	phone.roster.refresh()
	if !phone.roster.needsNewKey(boardID) {
		t.Fatal("carol's removal didn't mark the channel for a new key")
	}
	if err := phone.Send(boardID, "after carol left "+suffix, ""); err != nil {
		t.Fatal(err)
	}
	bk, _ := phone.e2.fetch(boardID)
	if bk.latest != 2 {
		t.Fatalf("expected generation 2, got %d", bk.latest)
	}
	if phone.roster.needsNewKey(boardID) {
		t.Fatal("still marked after the new key")
	}
	cbk, _ := carol.e2.fetch(boardID)
	if carol.e2.key(boardID, 2) != nil || cbk.latest != 2 {
		t.Fatalf("carol got the new key (or never saw it: latest %d)", cbk.latest)
	}
	if ak, _ := alice.e2.fetch(boardID); alice.e2.key(boardID, 2) == nil {
		t.Fatalf("alice didn't get the new key (latest %d)", ak.latest)
	}
}

// listID: the list's id (its start entry's op id).
func (e RosterEntry) listID(t *testing.T) string {
	op, err := e.op()
	if err != nil {
		t.Fatal(err)
	}
	return op.ID
}
