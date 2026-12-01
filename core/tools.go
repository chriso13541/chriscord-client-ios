//go:build tools

package chriscord

// Keeps golang.org/x/mobile in go.mod: gomobile bind needs its bind package
// importable from this module, and `go mod tidy` would drop it otherwise.
import _ "golang.org/x/mobile/bind"
