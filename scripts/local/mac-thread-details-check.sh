#!/usr/bin/env bash
# Checks the thread details card of a running Mac app copy by real mouse clicks (no XCUITest):
#   1. the "Run on" chevron opens its menu and lists the run targets and the Workspace choices;
#   2. the "Script actions" chevron opens its menu (only when the project has scripts);
#   3. the move handle of a block stays hidden until the pointer is over the block (screenshots),
#      and opens its Move up / Move down menu.
#
# Run it against a COPY of the app, never the installed one:
#   - own bundle id (PlistBuddy on Contents/Info.plist, then `codesign --force --sign - --deep`);
#   - throwaway daemon (`fondationd --data-dir <tmp> up --port <free>` with FONDATION_ENABLE_REPLAY=1);
#   - isolated home, so the copy never writes ~/Library/Application Support/Fondation or the real
#     preferences: open -n --env CFFIXED_USER_HOME=<tmp> --env FONDATION_DAEMON_URL=http://127.0.0.1:<port>
#     --env FONDATION_DAEMON_DATA_DIR=<daemon tmp data dir> <copy>.app (its api-token: SEC1)
# Select a thread in the copy first. Needs Accessibility access for the terminal that runs it.
#
#   scripts/local/mac-thread-details-check.sh <pid> [screenshot-dir]
set -euo pipefail

PID="$1"
OUT="${2:-${TMPDIR:-/tmp}/mac-thread-details-check}"
mkdir -p "$OUT"
HERE="$(cd "$(dirname "$0")" && pwd)"
AX="${TMPDIR:-/tmp}/mac-ax-$$"
swiftc -O "$HERE/mac-ax.swift" -o "$AX"
trap 'rm -f "$AX"' EXIT

fail() { echo "FAIL: $*"; exit 1; }
center() { read -r x y w h < <("$AX" "$PID" frame "$1"); echo "$((x + w / 2)) $((y + h / 2))"; }
# Items of the menu on screen: the menu bar's closed menus are in the tree too, with a 0x0 frame.
menu_items() {
  local tree
  tree="$("$AX" "$PID" dump 40)"
  grep 'AXMenuItem|' <<<"$tree" | grep -v ' 0x0$' | grep -o 'AXMenuItem|[^|]*' | sed 's/AXMenuItem|//' | grep -v '^$' || true
}
has() { local tree; tree="$("$AX" "$PID" dump 16)"; grep -q "$1" <<<"$tree"; }

# Thread details panel open.
if ! has 'AXMenuButton|Run on'; then
  "$AX" "$PID" press "Toggle thread details panel" >/dev/null || fail "no thread selected (no details toggle)"
  sleep 1.5
fi

# 1. Run on, by a real click on the chevron.
read -r X Y < <(center 'AXMenuButton|Run on')
"$AX" "$PID" click "$X" "$Y" >/dev/null
sleep 1
ITEMS="$(menu_items)"
screencapture -x -R "$((X - 260)),$((Y - 30)),520,320" "$OUT/run-on-menu.png"
"$AX" "$PID" esc
for want in "Run on" "Auto balance" "Add to another machine" "Workspace" "New worktree"; do
  grep -qx "$want" <<<"$ITEMS" || fail "Run on menu lacks \"$want\""
done
echo "ok: Run on menu opens: $(tr '\n' ',' <<<"$ITEMS" | sed 's/,$//')"

# 2. Script actions, when the project has scripts.
if has 'AXMenuButton|Script actions'; then
  read -r X Y < <(center 'AXMenuButton|Script actions')
  "$AX" "$PID" click "$X" "$Y" >/dev/null
  sleep 1
  ITEMS="$(menu_items)"
  screencapture -x -R "$((X - 260)),$((Y - 30)),520,320" "$OUT/script-actions-menu.png"
  "$AX" "$PID" esc
  grep -qx "Add project action…" <<<"$ITEMS" || fail "Script actions menu did not open"
  echo "ok: Script actions menu opens: $(tr '\n' ',' <<<"$ITEMS" | sed 's/,$//')"
else
  echo "skip: no project scripts, no Script actions chevron"
fi

# 3. Move handle: hidden, then shown over its block, then its menu.
read -r HX HY HW HH < <("$AX" "$PID" frame 'AXMenuButton|Move Environment and worktree')
ROW_X=$((HX + 120)); ROW_Y=$((HY + HH / 2))
"$AX" "$PID" hover "$((HX + 700))" "$((HY + 600))" >/dev/null
sleep 1
screencapture -x -R "$((HX - 20)),$((HY - 30)),320,220" "$OUT/handle-not-hovered.png"
"$AX" "$PID" hover "$ROW_X" "$ROW_Y" >/dev/null
sleep 1
screencapture -x -R "$((HX - 20)),$((HY - 30)),320,220" "$OUT/handle-hovered.png"
"$AX" "$PID" click "$((HX + HW / 2))" "$ROW_Y" >/dev/null
sleep 1
ITEMS="$(menu_items)"
"$AX" "$PID" esc
{ grep -qx "Move up" <<<"$ITEMS" && grep -qx "Move down" <<<"$ITEMS"; } || fail "move handle menu did not open"
echo "ok: move handle menu opens (Move up, Move down)"
echo "Look at $OUT/handle-not-hovered.png (no grip) and $OUT/handle-hovered.png (grip left of the row)."
