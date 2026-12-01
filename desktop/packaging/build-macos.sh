#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
bundle=dist/ChaCha.app
mkdir -p "$bundle/Contents/MacOS" dist/mac-build
export CGO_ENABLED=1 MACOSX_DEPLOYMENT_TARGET=14.0
for arch in arm64 amd64; do
    GOARCH="$arch" go build -trimpath -ldflags "-s -w" -o "dist/mac-build/ChaCha-$arch" .
done
lipo -create dist/mac-build/ChaCha-arm64 dist/mac-build/ChaCha-amd64 -output "$bundle/Contents/MacOS/ChaCha"
lipo "$bundle/Contents/MacOS/ChaCha" -verify_arch arm64 x86_64
cp packaging/Info.plist "$bundle/Contents/Info.plist"
plutil -lint "$bundle/Contents/Info.plist"
codesign --force --sign - "$bundle"
codesign --verify --strict "$bundle"
"$bundle/Contents/MacOS/ChaCha" -self-test

root=$(cd .. && pwd)
mkdir -p "$root/dist" dist/mac-demo/app dist/mac-demo/runtime dist/mac-demo/docs
ditto "$bundle" dist/mac-demo/app/ChaCha.app
cp "$root/Start-macOS.command" dist/mac-demo/
cp "$root/docs/MODEL_SETUP.md" dist/mac-demo/docs/
cp chacha.settings.example.json dist/mac-demo/docs/
ditto -c -k --sequesterRsrc dist/mac-demo "$root/dist/ChaCha-macOS.zip"
