#!/bin/sh
set -eu
root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
case ${1:-} in
    ''|--demo-weights) ;;
    *) printf '%s\n' 'Usage: runtime/setup-linux.sh [--demo-weights]' >&2; exit 2 ;;
esac
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
mkdir -p "$root/app" "$root/runtime/llama" "$root/runtime/whisper"

if [ ! -x "$root/app/ChaCha" ]; then
    (cd "$root/desktop" && go build -trimpath -o "$root/app/ChaCha" .)
fi
if [ ! -x "$root/runtime/llama/llama-cli" ]; then
    if [ "$(uname -m)" = x86_64 ]; then
        curl -fL --retry 2 -o "$scratch/llama.zip" https://github.com/ggml-org/llama.cpp/releases/download/b6500/llama-b6500-bin-ubuntu-x64.zip
        unzip -q "$scratch/llama.zip" -d "$scratch/llama"
        binary=$(find "$scratch/llama" -type f -name llama-cli -print -quit)
        test -n "$binary"
        cp -a "$(dirname "$binary")/." "$root/runtime/llama/"
        chmod +x "$root/runtime/llama/llama-cli"
    else
        git clone --depth 1 --branch b6500 https://github.com/ggml-org/llama.cpp.git "$scratch/llama"
        cmake -S "$scratch/llama" -B "$scratch/llama/build" -DCMAKE_BUILD_TYPE=Release -DGGML_NATIVE=OFF -DBUILD_SHARED_LIBS=OFF
        cmake --build "$scratch/llama/build" --target llama-cli -j 4
        cp "$scratch/llama/build/bin/llama-cli" "$root/runtime/llama/"
    fi
fi
if [ ! -x "$root/runtime/whisper/whisper-cli" ]; then
    git clone --depth 1 --branch v1.8.3 https://github.com/ggml-org/whisper.cpp.git "$scratch/whisper"
    cmake -S "$scratch/whisper" -B "$scratch/whisper/build" -DCMAKE_BUILD_TYPE=Release -DGGML_NATIVE=OFF \
        -DBUILD_SHARED_LIBS=OFF -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_SERVER=OFF
    cmake --build "$scratch/whisper/build" --target whisper-cli -j 4
    cp "$scratch/whisper/build/bin/whisper-cli" "$root/runtime/whisper/"
fi
if [ "${1:-}" = --demo-weights ]; then
    if [ ! -s "$root/Qwen3-0.6B-Q8_0.gguf" ]; then
        curl -fL --retry 2 -o "$scratch/qwen.gguf" https://huggingface.co/Qwen/Qwen3-0.6B-GGUF/resolve/main/Qwen3-0.6B-Q8_0.gguf
        mv "$scratch/qwen.gguf" "$root/Qwen3-0.6B-Q8_0.gguf"
    fi
    if [ ! -s "$root/ggml-small-q5_1.bin" ]; then
        curl -fL --retry 2 -o "$scratch/whisper.bin" https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-small-q5_1.bin
        mv "$scratch/whisper.bin" "$root/ggml-small-q5_1.bin"
    fi
fi
printf '%s\n' 'Launch Start-Linux.sh. Model weights belong next to the launchers.'
