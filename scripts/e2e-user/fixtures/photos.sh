#!/usr/bin/env bash
# photos.sh <folder>: adds five photos to the library of the simulator of the run (E2E_SIM), under 1 MB together (IM1, #25). The
# picker shows the newest first, so index 0 to 4 of "Photo, " are these: a tall one, a wide one, a square one, one of 4:3, a tall
# one again. Each run makes new bytes: the composer keeps a picture once, and an older library may hold copies of one picture.
# Nothing in the library is removed.
set -euo pipefail
dir=${1:?folder}
[ -f "$dir/added" ] && exit 0 # the second attempt of a scenario reuses them
mkdir -p "$dir"
tag=$(printf '%06x' $(((RANDOM << 15 | RANDOM) & 0xffffff)))
add() {
  ffmpeg -nostdin -y -v error -f lavfi -i "$2:duration=1:rate=1" -vf "drawbox=x=0:y=0:w=16:h=16:color=0x${tag}:t=fill" -frames:v 1 -q:v 4 "$dir/$1.jpg"
  xcrun simctl addmedia "${E2E_SIM:-iPhone}" "$dir/$1.jpg"
  sleep 1.1 # the library sorts by the second
}
add tall2 "gradients=size=900x1600:c0=0x1b2735:c1=0x4f7cac:seed=7"
add photo "gradients=size=1600x1200:c0=0x3a5a40:c1=0xdad7cd:seed=3"
add square "gradients=size=800x800:type=circular:c0=0x7a4ea3:c1=0xf2c14e:seed=5"
add wide "smptehdbars=size=1920x1080"
add tall "testsrc2=size=900x1600"
touch "$dir/added"
