#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
UPDATE_HELPER="$SCRIPT_DIR/intlimiter-update"

if [[ ! -f "$UPDATE_HELPER" || ! -x "$UPDATE_HELPER" || -L "$UPDATE_HELPER" ]]; then
    printf 'Error: required intlimiter-update helper is missing or not executable: %s\n' "$UPDATE_HELPER" >&2
    printf 'Download install.sh and intlimiter-update from the same repository revision.\n' >&2
    exit 3
fi

exec "$UPDATE_HELPER" install
