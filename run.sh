#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"

BIN="./AutoCapturePDF.app/Contents/MacOS/AutoCapturePDF"

if [[ "${1:-}" == "--rebuild" ]]; then
    shift
    ./build.sh
elif [[ ! -x "$BIN" ]]; then
    ./build.sh
fi

exec "$BIN" "$@"
