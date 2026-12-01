#!/bin/sh
set -eu
root=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
if [ ! -x "$root/app/ChaCha" ]; then
    printf '%s\n' 'ChaCha is missing. See docs/MODEL_SETUP.md.' >&2
    exit 1
fi
exec "$root/app/ChaCha" -bundle "$root" "$@"
