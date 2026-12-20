#!/usr/bin/env bash
# L1 (Device tab) helpers. Usage, from the repo root:
#   l1-device.sh boot <root>                          boot "iPhone" when stopped; print its name
#   l1-device.sh page <root>                          serve the tap page on 127.0.0.1:$L1_PORT
#   l1-device.sh tap <fx> <fy> <aspect>               click the panel's device picture at fractions
#   l1-device.sh taphit <root> <fx> <fy> <aspect> <expected>
#                                                     tap, then the page must report <expected>
#   l1-device.sh teardown <root> <daemon> <tokenFile> stop the page, then the simulator L1 booted
# Only "iPhone" (never "iPhone Duo", which another lane may drive).
set -u
SIM=iPhone
# Outside every lane's ports (daemon port .. port + 3, lanes 47930 and 47960): 47961 was the
# iPhone Duo lane's command server, and Safari loaded its "not found" page instead of the tap page.
PORT=${L1_PORT:-47925}
BUILD=${E2E_BUILD_DIR:-/tmp/fd-e2e-build}

booted() { xcrun simctl list devices | grep -q "^ *$SIM (.*(Booted)"; }

case "${1:-}" in
boot)
  root=$2
  if ! booted; then
    # Recorded before booting: a boot that fails halfway is still shut down in teardown.
    echo "$SIM" > "$root/L1-booted"
    xcrun simctl bootstatus "$SIM" -b >/dev/null || exit 1
  fi
  echo "$SIM"
  ;;
page)
  root=$2 dir="$2/l1-page"
  mkdir -p "$dir"
  # Each touch reports its quadrant of the page and whether the page is wide (landscape).
  cat > "$dir/tap.html" <<'EOF'
<!doctype html><meta name="viewport" content="width=device-width,initial-scale=1"><title>L1 tap</title>
<body style="margin:0;height:100vh;background:#fff;font:32px -apple-system;display:grid;place-items:center">
<div id="o">Tap</div>
<script>
addEventListener("pointerdown", (e) => {
  const h = (e.clientX < innerWidth / 2 ? "left" : "right") + "-" + (e.clientY < innerHeight / 2 ? "top" : "bottom")
    + "-" + (innerWidth > innerHeight ? "wide" : "tall");
  o.textContent = h;
  new Image().src = "/hit/" + h + "?" + Date.now();
});
</script>
EOF
  : > "$root/l1-http.log"
  nohup python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$dir" </dev/null >"$root/l1-http.log" 2>&1 &
  echo $! > "$root/l1-http.pid"
  for _ in $(seq 1 50); do curl -sf "http://127.0.0.1:$PORT/tap.html" >/dev/null && break; sleep 0.1; done
  # A fresh Safari: the daemon binds its device session to the newest running app (pid order) at
  # the first rotation, and an older Safari lost to Calendar, which iOS had started in the
  # background, so the panel brought Calendar forward (gate-2, L1 in the shared iPhone lane).
  xcrun simctl terminate "$SIM" com.apple.mobilesafari 2>/dev/null
  xcrun simctl openurl "$SIM" "http://127.0.0.1:$PORT/tap.html"
  # Safari has the page once it asked for it (the curl above is the first request).
  for _ in $(seq 1 100); do [ "$(grep -c 'GET /tap.html' "$root/l1-http.log")" -ge 2 ] && break; sleep 0.2; done
  ;;
tap)
  fx=$2 fy=$3 aspect=$4
  pid=$(pgrep -f "$BUILD/mac/Build/Products/Debug/FondationMac.app/Contents/MacOS/FondationMac" | head -1)
  [ -n "$pid" ] || { echo "no test Mac app" >&2; exit 1; }
  read -r x y w h < <("$BUILD/mac-ax" "$pid" frame "=fd.panel.device.screen")
  # The picture is fitted, centered, in that frame (DeviceTouchScreen.fitted).
  read -r cx cy < <(python3 -c "
x,y,w,h,a,fx,fy=$x,$y,$w,$h,$aspect,$fx,$fy
pw,ph=(h*a,h) if w/h>a else (w,w/a)
print(round(x+(w-pw)/2+fx*pw), round(y+(h-ph)/2+fy*ph))")
  "$BUILD/mac-ax" "$pid" click "$cx" "$cy"
  ;;
taphit)
  root=$2 fx=$3 fy=$4 aspect=$5 want=$6
  hits() { grep -c 'GET /hit/' "$root/l1-http.log"; }
  # Safari drops the first touch on a page it just loaded or turned: a tap that reports nothing
  # is tried once more. A tap reported in another quadrant fails at once (wrong mapping).
  # Safari also lays the page out again a moment after the simulator turned: a tap reported with
  # the old shape (tall for wide, or the reverse) is tried again after a pause (gate-2, L1).
  for try in 1 2 3; do
    before=$(hits)
    "$0" tap "$fx" "$fy" "$aspect" >/dev/null || exit 1
    for _ in $(seq 1 40); do
      [ "$(hits)" -gt "$before" ] && break
      sleep 0.1
    done
    last=$(grep -o 'GET /hit/[a-z-]*' "$root/l1-http.log" | tail -1 | sed 's|GET /hit/||')
    if [ "$(hits)" -gt "$before" ]; then
      [ "${last##*-}" = "${want##*-}" ] && break
      sleep 1.5
    fi
  done
  [ "$(hits)" -gt "${before:-0}" ] && [ "$last" = "$want" ] && { echo "$last (try $try)"; exit 0; }
  echo "page reported '${last:-nothing}' after the tap, expected '$want'" >&2
  exit 1
  ;;
teardown)
  root=$2 daemon=$3 token=$4
  [ -f "$root/l1-http.pid" ] && kill "$(cat "$root/l1-http.pid")" 2>/dev/null
  rm -f "$root/l1-http.pid"
  xcrun simctl ui "$SIM" appearance light 2>/dev/null
  # Back to portrait: an attempt that failed in landscape left the simulator turned, and the next
  # attempt's first (portrait) tap then reported a wide page (gate-2, L1).
  udid=$(xcrun simctl list devices | sed -n "s/^ *$SIM (\([0-9A-F-]*\)) (Booted).*/\1/p" | head -1)
  if [ -n "$udid" ]; then
    curl -sf -m 30 -X POST -H "Authorization: Bearer $(cat "$token")" -H 'Content-Type: application/json' \
      -d '{"type":"key","key":"portrait"}' "$daemon/api/devices/$udid/input" >/dev/null 2>&1
  fi
  [ -f "$root/L1-booted" ] || exit 0
  # The agent-device XCTest runner (xcodebuild) boots its simulator again when it dies: stop
  # the bench daemon's agent-device first, then shut the simulator down.
  tc=$(curl -sf -H "Authorization: Bearer $(cat "$token")" "$daemon/api/devices/toolchain")
  read -r node entry < <(printf '%s' "$tc" | python3 -c '
import json, sys
a = (json.load(sys.stdin).get("agentDevice") or {})
print(a.get("node", ""), a.get("entry", ""))' 2>/dev/null)
  if [ -n "${node:-}" ] && [ -d "$root/data/devices/agent-device" ]; then
    AGENT_DEVICE_NO_UPDATE_NOTIFIER=1 "$node" "$entry" daemon stop --state-dir "$root/data/devices/agent-device" >/dev/null 2>&1
  fi
  for _ in 1 2 3; do
    booted || break
    xcrun simctl shutdown "$SIM" 2>/dev/null
    sleep 2
  done
  rm -f "$root/L1-booted"
  booted && { echo "$SIM is still booted" >&2; exit 1; }
  exit 0
  ;;
*)
  echo "usage: l1-device.sh boot|page|tap|hit|teardown ..." >&2
  exit 2
  ;;
esac
