#!/usr/bin/env bash
# End-to-end A/V sync: records the screen while ffplay plays a flash+beep video, then measures how far each
# recorded beep (system audio, and the mic if it hears the speakers) lands from its recorded flash.
# Usage: scripts/avsync-test.sh TAKE_DIR AVSYNC.mov -- [snatch record source options]   (make AVSYNC.mov with scripts/make-avsync.sh)
# Needs ffplay (ffmpeg), python3 and numpy. The player window: AVSYNC_WINDOW="-left 0 -top 0 -x 1600 -y 900".
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
. "$here/lib.sh"
if [ $# -lt 3 ]; then echo "usage: $0 TAKE_DIR AVSYNC.mov -- [snatch record source options]" >&2; exit 2; fi
dir="$1"; video="$2"
require_separator "$3" || exit 2
shift 3
[ -f "$video" ] || { echo "no such video: $video (make one with scripts/make-avsync.sh)" >&2; exit 2; }
snatch="$(find_snatch)"
remove_old_take "$dir"
"$snatch" record --out "$dir" --seconds 30 "$@" > "$dir.log" 2>&1 &
pid=$!
until grep -q "● recording" "$dir.log" 2>/dev/null; do sleep 0.1; kill -0 $pid 2>/dev/null || { cat "$dir.log"; exit 1; }; done
sleep 2
# ffplay: no automation permission prompts. Its own A/V sync error (a few ms) is included in the result.
# shellcheck disable=SC2086
ffplay -autoexit -loglevel error ${AVSYNC_WINDOW:--left 0 -top 0 -x 1600 -y 900} -window_title avsync "$video" &
player=$!
wait $player || true
wait $pid || { echo "snatch record failed:" >&2; cat "$dir.log" >&2; exit 1; }
grep -E "✓|✗|problems" "$dir.log" | head -5 || true
python3 "$here/av-sync.py" "$dir"
