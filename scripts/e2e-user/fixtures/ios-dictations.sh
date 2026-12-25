#!/usr/bin/env bash
# The dictations that the iPhone app keeps on the disk of the simulator (DV4). E2E_SIM picks the simulator.
#   ios-dictations.sh <thread id> <n>   waits 20 s for exactly n of them, made for this chat
set -euo pipefail

home=$(xcrun simctl get_app_container "${E2E_SIM:-iPhone}" com.ultra.fondation.mobile.e2e data)
for _ in $(seq 40); do
  found=$(find "$home/Library/Application Support/Dictations" -name manifest.json -exec grep -l "\"$1\"" {} + 2>/dev/null | wc -l | tr -d ' ') || true
  [ "$found" != "$2" ] || { echo "$found dictations kept for $1"; exit 0; }
  sleep 0.5
done
echo "$found dictations kept for $1, expected $2" >&2
exit 1
