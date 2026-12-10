#!/usr/bin/env bash
# Counts frames whose content differs from the previous frame (effective content frame rate).
# Usage: scripts/unique-frames.sh MOVIE      Needs ffmpeg.
set -euo pipefail
f="${1:?usage: unique-frames.sh MOVIE}"
[ -f "$f" ] || { echo "no such file: $f" >&2; exit 2; }
log=$(ffmpeg -v error -i "$f" -vf "scale=640:-1,mpdecimate=hi=64*4:lo=64*2:frac=0.1" -f null - -loglevel debug 2>&1) || { echo "ffmpeg could not read $f" >&2; exit 1; }
# grep -c exits 1 on a count of 0, which is an answer here, not a failure.
grep -c "keep pts" <<<"$log" || true
