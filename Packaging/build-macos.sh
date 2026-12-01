#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
if [[ "$(uname -s)" != Darwin ]]; then
    printf '%s\n' 'Use Xcode on macOS to build the app bundle.' >&2
    exit 1
fi

app="dist/ChaCha.app"
mkdir -p "$app/Contents/MacOS"

if [[ "${1:-}" == "--universal" ]]; then
    for arch in arm64 x86_64; do
        swift build -c release --arch "$arch" --scratch-path ".build/$arch" --product ChaCha
        bin_path="$(swift build -c release --arch "$arch" --scratch-path ".build/$arch" --show-bin-path)"
        cp "$bin_path/ChaCha" ".build/$arch/ChaCha"
    done
    lipo -create .build/arm64/ChaCha .build/x86_64/ChaCha -output "$app/Contents/MacOS/ChaCha"
elif [[ "$#" -eq 0 ]]; then
    swift build -c release --product ChaCha
    bin_path="$(swift build -c release --show-bin-path)"
    cp "$bin_path/ChaCha" "$app/Contents/MacOS/ChaCha"
else
    printf '%s\n' 'Usage: bash Packaging/build-macos.sh [--universal]' >&2
    exit 1
fi

cp Packaging/Info.plist "$app/Contents/Info.plist"
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign - "$app"
codesign --verify --strict --verbose=2 "$app"
"$app/Contents/MacOS/ChaCha" --self-test
if [[ "${1:-}" == "--universal" ]]; then
    lipo "$app/Contents/MacOS/ChaCha" -verify_arch arm64 x86_64
fi

extras="dist/demo"
mkdir -p "$extras"
cp MODEL_SETUP.md README.md requirements-voice.txt voice_server.py "$extras"
ditto "$app" "$extras/ChaCha.app"
ditto -c -k --sequesterRsrc --keepParent "$extras" dist/ChaCha-macOS.zip
