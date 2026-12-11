#!/usr/bin/env bash
# Turns docs/demo/<name>.mp4 (written by the tape) into the site's media in
# site/public/demo: <name>.webm (VP9) and <name>.mp4 (H.264), each at most
# 1.5 MB, and a <name>.jpg poster of at most 80 KB. The quality steps down
# until a file fits. The poster is the last frame unless a time is given.
# Needs ffmpeg; the VHS Docker image has it. Run from the repository root.
#   site-media.sh <name> [poster time, e.g. 00:00:12]
set -euo pipefail

name=${1:?usage: site-media.sh <name> [poster time]}
at=${2:-}
src=docs/demo/$name.mp4
out=site/public/demo
max_video=1500000
max_poster=80000

command -v ffmpeg >/dev/null || {
  echo "site-media.sh: ffmpeg not found; install it or run this in the VHS image" >&2
  exit 1
}
[ -f "$src" ] || {
  echo "site-media.sh: no $src; record docs/demo/$name.tape first" >&2
  exit 1
}
mkdir -p "$out"

webm() {
  ffmpeg -v error -y -i "$src" -an -vf fps=20 -c:v libvpx-vp9 -b:v 0 -crf "$1" \
    -row-mt 1 -deadline good -cpu-used 2 -pix_fmt yuv420p -f webm "$2"
}

mp4() {
  ffmpeg -v error -y -i "$src" -an -vf fps=20 -c:v libx264 -preset slow -tune animation -crf "$1" \
    -pix_fmt yuv420p -movflags +faststart -f mp4 "$2"
}

jpg() {
  if [ -n "$at" ]; then
    ffmpeg -v error -y -ss "$at" -i "$src" -frames:v 1 -q:v "$1" -f image2 "$2"
  else
    ffmpeg -v error -y -sseof -1 -i "$src" -update 1 -q:v "$1" -f image2 "$2"
  fi
}

fit() {
  local encode=$1 file=$2 limit=$3 q bytes
  shift 3
  for q in "$@"; do
    "$encode" "$q" "$file.tmp"
    bytes=$(wc -c <"$file.tmp")
    if [ "$bytes" -le "$limit" ]; then
      mv "$file.tmp" "$file"
      echo "$file: $((bytes / 1000)) KB ($encode at $q)"
      return 0
    fi
  done
  rm -f "$file.tmp"
  echo "site-media.sh: $file is still over $((limit / 1000)) KB at $q" >&2
  return 1
}

fit webm "$out/$name.webm" "$max_video" 32 36 40 44 48 52
fit mp4 "$out/$name.mp4" "$max_video" 26 29 32 35 38
fit jpg "$out/$name.jpg" "$max_poster" 3 5 7 9 12 15
