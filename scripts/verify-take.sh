#!/usr/bin/env bash
# Inspect every media file in a take folder: duration, frames, frame-spacing gaps, timecode, audio length.
# Usage: scripts/verify-take.sh TAKE_DIR
# Needs ffprobe (ffmpeg) and python3. Exits 1 if a file cannot be read.
set -uo pipefail
dir="${1:?usage: verify-take.sh TAKE_DIR}"
[ -d "$dir" ] || { echo "no such folder: $dir" >&2; exit 2; }
command -v ffprobe >/dev/null || { echo "ffprobe not found (install ffmpeg)" >&2; exit 2; }
bad=0
# A duration ffprobe cannot tell is printed as it is ("N/A"), not pushed through %f.
seconds() { case "$1" in ''|*[!0-9.]*) printf "%10s" "${1:-?}";; *) printf "%10.3f" "$1";; esac; }
printf "%-22s %-6s %10s %8s %6s %14s %s\n" FILE KIND DURATION FRAMES GAPS TIMECODE NOTES
for f in "$dir"/*.mov "$dir"/*.wav; do
  [ -e "$f" ] || continue
  name=$(basename "$f")
  if ! ffprobe -v error "$f" >/dev/null 2>&1; then printf "%-22s UNREADABLE\n" "$name"; bad=1; continue; fi
  dur=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$f")
  tc=$(ffprobe -v error -show_entries stream_tags=timecode -of csv=p=0 "$f" | head -1)
  if [[ "$f" == *.mov ]]; then
    # head -1: newer ffprobe prints the stream a second time under its stream group.
    rate=$(ffprobe -v error -select_streams v:0 -show_entries stream=r_frame_rate -of csv=p=0 "$f" | head -1)
    read -r frames gaps < <(ffprobe -v error -select_streams v:0 -show_entries packet=pts_time -of csv=p=0 "$f" | sort -n |
      awk -v r="$rate" 'BEGIN{split(r,a,"/"); fd=(a[1]>0 ? a[2]/a[1] : 0)} NR>1{d=$1-p; if (fd>0 && d>fd*1.5) g++} {p=$1} END{print NR, g+0}')
    audio=$(ffprobe -v error -select_streams a -show_entries stream=duration -of csv=p=0 "$f" | tr '\n' ' ')
    printf "%-22s %-6s %s %8s %6s %14s %s\n" "$name" video "$(seconds "$dur")" "$frames" "$gaps" "${tc:--}" "${rate}fps audio:[${audio}]"
  else
    sr=$(ffprobe -v error -show_entries stream=sample_rate,channels,bits_per_sample -of csv=p=0 "$f")
    printf "%-22s %-6s %s %8s %6s %14s %s\n" "$name" audio "$(seconds "$dur")" - - "-" "$sr"
  fi
done
if [ -f "$dir/take.json" ]; then
  # The path goes in as an argument, never into the Python source: a folder name may hold a quote.
  echo "take.json status: $(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["status"])' "$dir/take.json")"
fi
exit $bad
