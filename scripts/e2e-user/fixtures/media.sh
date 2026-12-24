#!/usr/bin/env bash
# Media files for MD1, MD2 and MD3 (issue #29), made at run time, never committed. From the repo root:
#   media.sh make <folder>                six pictures, a film (12 s) and a sound (60 s)
#   media.sh transcript <root> <hash>...  the daemon answers this text for those files, without a speech engine
#   media.sh forget <root> <hash>         the daemon no longer keeps that file
# <root> is the bench's run folder. The sounds are quiet: the simulator plays through the Mac's speakers.
# Each make gives new bytes, so a new hash: the Mac app keeps the files it read from one run to the next.
set -euo pipefail

f() { ffmpeg -nostdin -y -v error "$@"; }
bench() { case "$1" in */fd-e2e-user-*) ;; *) echo "refusing: $1 is not a bench run folder" >&2; exit 2 ;; esac; }

case "${1:-}" in
make)
  dir=$2
  command -v ffmpeg >/dev/null || { echo "ffmpeg is missing (brew install ffmpeg)" >&2; exit 2; }
  mkdir -p "$dir"
  [ -f "$dir/done" ] && exit 0 # the second attempt of a scenario reuses the files
  tag=$(printf '%06x' $(((RANDOM << 15 | RANDOM) & 0xffffff)))
  picture() { f -f lavfi -i "$1:duration=1:rate=1" -vf "drawbox=x=0:y=0:w=2:h=2:color=0x${tag}:t=fill" -frames:v 1 -q:v 3 "$dir/$2"; }
  picture "testsrc2=size=1206x2622" draft-a.png
  picture "gradients=size=1206x2622:c0=0x1b2735:c1=0x4f7cac:seed=7" draft-b.png
  picture "smptehdbars=size=1920x1080" wide.jpg
  picture "gradients=size=1600x1200:c0=0x3a5a40:c1=0xdad7cd:seed=3" photo.jpg
  picture "gradients=size=800x800:type=circular:c0=0x7a4ea3:c1=0xf2c14e:seed=5" square.png
  picture "testsrc2=size=48x48" icon.png
  f -f lavfi -i "testsrc2=size=1080x1920:rate=30:duration=12" -f lavfi -i "sine=frequency=440:duration=12" \
    -af volume=0.05 -metadata comment="$tag" -c:v libx264 -preset veryfast -pix_fmt yuv420p -c:a aac \
    -movflags +faststart -shortest "$dir/film.mp4"
  f -f lavfi -i "aevalsrc='0.05*sin(2*PI*220*t)*(0.15+0.85*pow(abs(sin(2*PI*0.9*t)),2))*gt(mod(t,3.2),0.35):s=44100:d=60'" \
    -metadata comment="$tag" -c:a aac -b:a 96k "$dir/note.m4a"
  touch "$dir/done"
  ;;
transcript)
  bench "$2"
  folder="$2/data/media/transcripts"
  mkdir -p "$folder"
  for hash in "${@:3}"; do
    printf '%s' '{"state":"ready","engine":"whisper","segments":[{"start_ms":0,"end_ms":4200,"text":"Two drafts are ready."},{"start_ms":4200,"end_ms":9000,"text":"The film shows the new home screen."}]}' \
      >"$folder/$hash.json"
  done
  ;;
forget)
  bench "$2"
  rm -f "$2/data/assets/${3:0:2}/$3"
  ;;
*)
  echo "usage: media.sh make <folder> | transcript <root> <hash>... | forget <root> <hash>" >&2
  exit 2
  ;;
esac
