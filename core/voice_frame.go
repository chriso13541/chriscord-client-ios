package chriscord

// voice_frame.go — the pure crypto pieces of call encryption, copied from
// the desktop's e2ee_frame.go (audio only: the phone doesn't send or show
// video yet). voice_crypto.go uses them. voice_frame_test.go pins the wire
// format against values the desktop's code produces.
//
// A sealed frame is
//
//	ciphertext | 16-byte tag | counter (4, big-endian) | key id (1) | magic (2)
//
// ChaCha20-Poly1305 under the sender's current key. The nonce is the
// counter, and the trailer plus the media kind are the associated data.
//
// TODO(shared-core): like crypto.go, this goes once the desktop's crypto
// moves into a package both apps import.

import (
	"bytes"
	"crypto/cipher"
	"crypto/ed25519"
	"crypto/mlkem"
	"crypto/rand"
	"crypto/sha256"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"math/big"
	"sort"
	"strings"

	"golang.org/x/crypto/chacha20poly1305"
	"golang.org/x/crypto/curve25519"
)

const (
	e2eeTrailerLen = 4 + 1 + 2
	e2eeOverhead   = chacha20poly1305.Overhead + e2eeTrailerLen
	e2eeMagic0     = 0xCC // "chriscord"
	e2eeMagic1     = 0xE2 // "e2ee"

	// What the media kinds are called in the associated data.
	kindAudio = 'a'

	// The version of call-key messages (hello, key) that carry ML-KEM too
	// (the desktop's pqVersion).
	pqVersion = 2
)

var errE2EEFrame = errors.New("not a sealed frame")

func newFrameAEAD(key []byte) (cipher.AEAD, error) { return chacha20poly1305.New(key) }

func frameNonce(counter uint32) []byte {
	n := make([]byte, chacha20poly1305.NonceSize)
	binary.BigEndian.PutUint32(n[8:], counter)
	return n
}

// sealFrameWith encrypts one media frame.
func sealFrameWith(aead cipher.AEAD, kid byte, counter uint32, kind byte, frame []byte) []byte {
	trailer := [e2eeTrailerLen]byte{}
	binary.BigEndian.PutUint32(trailer[:4], counter)
	trailer[4], trailer[5], trailer[6] = kid, e2eeMagic0, e2eeMagic1
	aad := append(trailer[:], kind)
	out := make([]byte, 0, len(frame)+e2eeOverhead)
	out = aead.Seal(out, frameNonce(counter), frame, aad)
	return append(out, trailer[:]...)
}

// frameHeader reads a sealed frame's key id and counter without decrypting.
func frameHeader(frame []byte) (sealed []byte, kid byte, counter uint32, err error) {
	n := len(frame)
	if n < e2eeOverhead || frame[n-2] != e2eeMagic0 || frame[n-1] != e2eeMagic1 {
		return nil, 0, 0, errE2EEFrame
	}
	return frame, frame[n-3], binary.BigEndian.Uint32(frame[n-7 : n-3]), nil
}

// openSealed decrypts a frame frameHeader accepted.
func openSealed(aead cipher.AEAD, kind byte, sealed []byte) ([]byte, error) {
	n := len(sealed)
	trailer := sealed[n-e2eeTrailerLen:]
	counter := binary.BigEndian.Uint32(trailer[:4])
	aad := append(append([]byte(nil), trailer...), kind)
	return aead.Open(nil, frameNonce(counter), sealed[:n-e2eeTrailerLen], aad)
}

// ── Replay protection ─────────────────────────────────────────────────────

// replayWindow remembers which counters of one key have been seen, over the
// last 4096.
type replayWindow struct {
	have bool
	max  uint32
	bits [64]uint64
}

func (w *replayWindow) bit(c uint32) (int, uint64) { i := c % 4096; return int(i / 64), 1 << (i % 64) }

// check reports whether c is new, and records it if so.
func (w *replayWindow) check(c uint32) bool {
	if !w.have {
		w.have, w.max = true, c
		i, m := w.bit(c)
		w.bits[i] |= m
		return true
	}
	if c > w.max {
		if c-w.max >= 4096 {
			w.bits = [64]uint64{}
		} else {
			for x := w.max + 1; x != c+1; x++ {
				i, m := w.bit(x)
				w.bits[i] &^= m
			}
		}
		w.max = c
	} else if w.max-c >= 4096 {
		return false
	}
	i, m := w.bit(c)
	if w.bits[i]&m != 0 {
		return false
	}
	w.bits[i] |= m
	return true
}

// ── Key exchange ──────────────────────────────────────────────────────────

func newEphemeral() (priv, pub [32]byte, err error) {
	if _, err = io.ReadFull(rand.Reader, priv[:]); err != nil {
		return
	}
	p, err := curve25519.X25519(priv[:], curve25519.Basepoint)
	copy(pub[:], p)
	return
}

// helloMessage is what a participant signs to say "these are my keys for
// this call" (both call keys, tied to the channel and their name).
func helloMessage(board, user string, eph, kem []byte) []byte {
	var b bytes.Buffer
	b.WriteString("chriscord-e2ee-v2/hello\x00" + pqSuite + "\x00")
	b.WriteString(board)
	b.WriteByte(0)
	b.WriteString(user)
	b.WriteByte(0)
	b.Write(eph)
	b.Write(kem)
	return b.Bytes()
}

func verifyHello(identity ed25519.PublicKey, board, user string, eph, kem, sig []byte) bool {
	return len(identity) == ed25519.PublicKeySize && len(eph) == 32 && len(kem) == mlkem.EncapsulationKeySize768 &&
		ed25519.Verify(identity, helloMessage(board, user, eph, kem), sig)
}

func keyWrapContext(board, from, to string, fromPub, toPub [32]byte, kid uint32) []byte {
	var info bytes.Buffer
	fmt.Fprintf(&info, "chriscord-e2ee-v2/key\x00%s\x00%s\x00%s\x00", board, from, to)
	info.Write(fromPub[:])
	info.Write(toPub[:])
	binary.Write(&info, binary.BigEndian, kid)
	return info.Bytes()
}

// wrapKey seals a sending key for one peer: hybrid X25519 + ML-KEM-768
// (pqSeal, crypto.go). The result is KEM ciphertext | nonce | sealed key.
func wrapKey(myPriv, myPub, peerPub [32]byte, peerKEM *mlkem.EncapsulationKey768, board, from, to string, kid uint32, key []byte) ([]byte, error) {
	dh, err := curve25519.X25519(myPriv[:], peerPub[:])
	if err != nil {
		return nil, err
	}
	defer clear(dh)
	return pqSeal(dh, peerKEM, keyWrapContext(board, from, to, myPub, peerPub, kid), key)
}

func unwrapKey(myPriv, myPub, peerPub [32]byte, myKEM *mlkem.DecapsulationKey768, board, from, to string, kid uint32, box []byte) ([]byte, error) {
	dh, err := curve25519.X25519(myPriv[:], peerPub[:])
	if err != nil {
		return nil, err
	}
	defer clear(dh)
	key, err := pqOpen(dh, myKEM, keyWrapContext(board, from, to, peerPub, myPub, kid), box)
	if err == nil && len(key) != chacha20poly1305.KeySize {
		err = errors.New("wrong key size")
	}
	return key, err
}

// ── Call code ─────────────────────────────────────────────────────────────

// callCode is the 20-digit code everyone in a call should see the same of
// (worked out from everyone's names and identity keys).
func callCode(members map[string]string) string {
	names := make([]string, 0, len(members))
	for n := range members {
		names = append(names, n)
	}
	sort.Strings(names)
	h := sha256.New()
	h.Write([]byte("chriscord-e2ee-v1/code\x00"))
	for _, n := range names {
		fmt.Fprintf(h, "%s\x00%s\x00", n, strings.ToLower(members[n]))
	}
	num := new(big.Int).SetBytes(h.Sum(nil))
	digits := fmt.Sprintf("%020s", new(big.Int).Mod(num, new(big.Int).Exp(big.NewInt(10), big.NewInt(20), nil)).String())
	return digits[0:5] + " " + digits[5:10] + " " + digits[10:15] + " " + digits[15:20]
}
