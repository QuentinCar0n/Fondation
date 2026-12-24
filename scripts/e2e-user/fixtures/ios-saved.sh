#!/usr/bin/env bash
# What the iPhone app saved, read back from the disk of the simulator (MD4, MD5). E2E_SIM picks the simulator.
#   ios-saved.sh allow                      the bench app may add to Photos, without the question of the system
#   ios-saved.sh drop-large                 the films over 50 MB that the bench app keeps go
#   ios-saved.sh photos|files|cache <file>  waits 20 s for a file with the same bytes in Photos, in Files, or in
#                                           the app's own media folder. In Files it is then removed.
set -euo pipefail

sim=${E2E_SIM:-iPhone}
bundle=com.ultra.fondation.mobile.e2e
case "${1:-}" in
allow)
  xcrun simctl privacy "$sim" grant photos-add "$bundle"
  exit 0
  ;;
drop-large)
  home=$(xcrun simctl get_app_container "$sim" "$bundle" data)
  find "$home/Library/Caches" -type f -path '*/media/*' -size +50000000c -delete
  exit 0
  ;;
photos | files | cache) ;;
*)
  echo "usage: ios-saved.sh allow | drop-large | photos|files|cache <file>" >&2
  exit 2
  ;;
esac

data=$(xcrun simctl getenv "$sim" HOME)
case "$1" in
photos) roots=("$data/Media/DCIM") ;;
files) roots=("$data"/Containers/Shared/AppGroup/*/"File Provider Storage") ;;
cache) roots=("$(xcrun simctl get_app_container "$sim" "$bundle" data)/Library/Caches") ;;
esac
size=$(stat -f %z "$2")
for _ in $(seq 40); do
  while IFS= read -r found; do
    cmp -s "$2" "$found" || continue
    echo "same bytes ($size): $found"
    [ "$1" != files ] || rm -f "$found"
    exit 0
  done < <(find "${roots[@]}" -type f -size "${size}c" 2>/dev/null)
  sleep 0.5
done
echo "no file with the bytes of $2 in $1" >&2
exit 1
