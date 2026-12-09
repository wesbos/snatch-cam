#!/usr/bin/env bash
# Inspect every media file in a take folder: duration, frames, frame-spacing gaps, timecode, audio length.
# Usage: scripts/verify-take.sh TAKE_DIR
set -uo pipefail
dir="${1:?take dir}"
printf "%-22s %-6s %10s %8s %6s %14s %s\n" FILE KIND DURATION FRAMES GAPS TIMECODE NOTES
for f in "$dir"/*.mov "$dir"/*.wav; do
  [ -e "$f" ] || continue
  name=$(basename "$f")
  if ! ffprobe -v error "$f" >/dev/null 2>&1; then printf "%-22s UNREADABLE\n" "$name"; continue; fi
  dur=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$f")
  tc=$(ffprobe -v error -show_entries stream_tags=timecode -of csv=p=0 "$f" | head -1)
  if [[ "$f" == *.mov ]]; then
    rate=$(ffprobe -v error -select_streams v:0 -show_entries stream=r_frame_rate -of csv=p=0 "$f")
    read -r frames gaps < <(ffprobe -v error -select_streams v:0 -show_entries packet=pts_time -of csv=p=0 "$f" | sort -n |
      awk -v r="$rate" 'BEGIN{split(r,a,"/"); fd=a[2]/a[1]} NR>1{d=$1-p; if (d>fd*1.5) g++} {p=$1} END{print NR, g+0}')
    audio=$(ffprobe -v error -select_streams a -show_entries stream=duration -of csv=p=0 "$f" | tr '\n' ' ')
    printf "%-22s %-6s %10.3f %8s %6s %14s %s\n" "$name" video "$dur" "$frames" "$gaps" "${tc:--}" "${rate}fps audio:[${audio}]"
  else
    sr=$(ffprobe -v error -show_entries stream=sample_rate,channels,bits_per_sample -of csv=p=0 "$f")
    printf "%-22s %-6s %10.3f %8s %6s %14s %s\n" "$name" audio "$dur" - - "-" "$sr"
  fi
done
[ -f "$dir/take.json" ] && echo "take.json status: $(python3 -c "import json,sys;print(json.load(open('$dir/take.json'))['status'])")"
