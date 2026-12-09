#!/usr/bin/env bash
# Counts frames whose content differs from the previous frame (effective content frame rate).
f="${1:?movie}"
ffmpeg -v error -i "$f" -vf "scale=640:-1,mpdecimate=hi=64*4:lo=64*2:frac=0.1" -f null - -loglevel debug 2>&1 | grep -c "keep pts"
