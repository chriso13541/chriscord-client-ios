package chriscord

import (
	"archive/zip"
	"bytes"
	"crypto/rand"
	"testing"
)

func makeZip(t *testing.T, files map[string]string) []byte {
	var buf bytes.Buffer
	zw := zip.NewWriter(&buf)
	for name, body := range files {
		w, _ := zw.Create(name)
		w.Write([]byte(body))
	}
	if err := zw.Close(); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

// sealContainerForTest mirrors the desktop's encryptContainer.
func sealContainerForTest(t *testing.T, plain []byte, passphrase string) []byte {
	salt := make([]byte, 16)
	rand.Read(salt)
	gcm, err := gcmFromPassphrase(passphrase, salt, kdfTime, kdfMemKiB, kdfThreads)
	if err != nil {
		t.Fatal(err)
	}
	nonce := make([]byte, gcm.NonceSize())
	rand.Read(nonce)
	out := append(append(append([]byte{}, containerMagic...), salt...), nonce...)
	return append(out, gcm.Seal(nil, nonce, plain, nil)...)
}
