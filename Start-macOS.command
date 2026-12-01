#!/bin/sh
set -eu
root=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
if [ ! -d "$root/app/ChaCha.app" ]; then
    printf '%s\n' 'ChaCha is missing. See docs/MODEL_SETUP.md.' >&2
    exit 1
fi
exec open -a "$root/app/ChaCha.app" --args -bundle "$root"
