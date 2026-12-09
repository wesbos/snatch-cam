#!/usr/bin/env bash
# Writes a 20 s test video: a 2-frame white flash and a sample-accurate 1 kHz beep at every whole second.
# Usage: scripts/make-avsync.sh OUT.mov   (then: scripts/avsync-test.sh takes/sync OUT.mov -- --display … --mic … --system)
set -euo pipefail
ffmpeg -v error -y -f lavfi -i "color=c=black:s=1920x1080:r=30:d=20" \
  -f lavfi -i "aevalsrc='0.8*sin(2*PI*1000*t)*lt(mod(t\,1)\,0.0667)':s=48000:d=20" \
  -filter_complex "[0:v]drawbox=x=0:y=0:w=iw:h=ih:color=white:t=fill:enable='lt(mod(n,30),2)'[v]" \
  -map "[v]" -map 1:a -c:v libx264 -pix_fmt yuv420p -c:a aac -b:a 192k "$1"
echo "wrote $1"
