#!/usr/bin/env bash
# Builds the Go core into ios/Frameworks/Chriscord.xcframework (device +
# simulator). Run on the Mac, from anywhere:  ./scripts/build-core.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export PATH="$PATH:$(go env GOPATH)/bin"

if ! command -v gomobile >/dev/null; then
  echo "→ installing gomobile + gobind"
  go install golang.org/x/mobile/cmd/gomobile@latest
  go install golang.org/x/mobile/cmd/gobind@latest
  gomobile init
fi

# The official chriscord-server history, built in (server version checks).
sh "$ROOT/scripts/server-commits.sh"

cd "$ROOT/core"
# First run: pulls the deps and writes go.sum (tools.go keeps x/mobile listed).
go get golang.org/x/mobile/bind
go mod tidy

echo "→ testing the core"
go test ./...

echo "→ binding (takes a minute or two)"
rm -rf "$ROOT/ios/Frameworks/Chriscord.xcframework"
gomobile bind \
  -target=ios,iossimulator \
  -iosversion=18.0 \
  -ldflags="-s -w" \
  -o "$ROOT/ios/Frameworks/Chriscord.xcframework" \
  .

echo "✓ ios/Frameworks/Chriscord.xcframework"
