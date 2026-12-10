#!/usr/bin/env bash
# Starts a recording, SIGKILLs it after N seconds (no chance to finalize), then verifies the files.
# Usage: scripts/crash-test.sh TAKE_DIR SECONDS -- [snatch record source args...]
# Uses the release build if there is one, else the debug build. Needs ffprobe (ffmpeg) and python3.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
. "$here/lib.sh"
if [ $# -lt 3 ]; then echo "usage: $0 TAKE_DIR SECONDS -- [snatch record source options]" >&2; exit 2; fi
dir="$1"; secs="$2"
require_separator "$3" || exit 2
shift 3
case "$secs" in ''|*[!0-9.]*) echo "SECONDS must be a number, got '$secs'" >&2; exit 2;; esac
snatch="$(find_snatch)"
remove_old_take "$dir"
"$snatch" record --out "$dir" "$@" > "$dir.log" 2>&1 &
pid=$!
sleep "$secs"
# If it already exited, nothing was killed: the recording never ran this long, and there is nothing to verify.
if ! kill -9 "$pid" 2>/dev/null; then
  echo "the recording had already ended before ${secs}s:" >&2; cat "$dir.log" >&2; exit 1
fi
wait "$pid" 2>/dev/null || true
echo "killed -9 after ${secs}s"
"$here/verify-take.sh" "$dir"
