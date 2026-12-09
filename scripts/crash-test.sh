#!/usr/bin/env bash
# Starts a recording, SIGKILLs it after N seconds (no chance to finalize), then verifies the files.
# Usage: scripts/crash-test.sh TAKE_DIR SECONDS -- [snatch record source args...]
set -uo pipefail
dir="$1"; secs="$2"; shift 3
"$(dirname "$0")/../.build/debug/snatch" record --out "$dir" "$@" > "$dir.log" 2>&1 &
pid=$!
sleep "$secs"
kill -9 "$pid"; wait "$pid" 2>/dev/null
echo "killed -9 after ${secs}s"
"$(dirname "$0")/verify-take.sh" "$dir"
