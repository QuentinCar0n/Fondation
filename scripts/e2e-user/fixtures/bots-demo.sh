#!/usr/bin/env bash
# Demo data for the Bots screens (scenario J1, docs/design/2026-12-19-bots-review.md, Wave 2):
# what the replay provider cannot produce on the bench.
#   - The journal of a bot that used the computer today (actions approved, one declined, one
#     error), so the Journal summary card shows.
#   - A week of past work (finished inbox turns on the 6 days before today), so Today has a
#     "usual day" and a 7 day chart.
# Writes straight into the bench daemon's database (never a real one: the path must be under the
# bench run folder).
#   bots-demo.sh <bench root> <bot id>
set -euo pipefail
root="$1"; bot="$2"
db="$root/data/state.sqlite"
case "$root" in
  */fd-e2e-user-*) ;;
  *) echo "refusing: $root is not a bench run folder" >&2; exit 2 ;;
esac
[ -f "$db" ] || { echo "no database at $db" >&2; exit 2; }

now=$(( $(date +%s) * 1000 ))
today=$(( $(date -j -f "%Y-%m-%d %H:%M:%S" "$(date +%Y-%m-%d) 00:00:00" +%s) * 1000 ))
min=60000
sql=""
# Journal: 9 actions over the last 2 hours of today (or since midnight).
start=$(( now - 120 * min )); [ $start -lt $today ] && start=$(( today + min ))
i=0
for row in \
  "app_list|{}|auto|ok|420" \
  "open_app|{\"app\":\"com.apple.Safari\"}|approved_once|ok|1800" \
  "click|{\"app\":\"com.apple.Safari\",\"elementId\":\"e12\"}|approved_session|ok|650" \
  "type_text|{\"app\":\"com.apple.Safari\"}|approved_session|ok|1200" \
  "screenshot|{\"app\":\"com.apple.Safari\"}|auto|ok|380" \
  "open_app|{\"app\":\"com.apple.mail\"}|approved_once|ok|1500" \
  "click|{\"app\":\"com.apple.mail\",\"elementId\":\"e4\"}|denied|stopped|90" \
  "read_window|{\"app\":\"com.apple.Notes\"}|auto|error|2400" \
  "click|{\"app\":\"com.apple.Notes\",\"elementId\":\"e2\"}|auto|ok|540"; do
  IFS='|' read -r tool target decision outcome ms <<<"$row"
  at=$(( start + i * 13 * min ))
  t=${target//\'/\'\'}
  sql+="INSERT OR REPLACE INTO bot_journal(id,bot_id,inbox_id,tool,target_json,decision,outcome,duration_ms,thumb_path,created_at) VALUES('jrn_demo_$i','$bot','inbox_demo','$tool','$t','$decision','$outcome',$ms,NULL,$at);"
  i=$((i + 1))
done
# History: things done on each of the 6 days before today.
d=1
for n in 5 3 0 6 4 2; do
  for k in $(seq 1 $n); do
    at=$(( today - d * 86400000 + (9 + k) * 3600000 ))
    sql+="INSERT OR REPLACE INTO bot_inbox(id,bot_id,source,body,state,created_at,finished_at) VALUES('inbox_demo_${d}_$k','$bot','app','Past work $k','done',$at,$at);"
  done
  d=$((d + 1))
done
sqlite3 "$db" "PRAGMA busy_timeout=5000; BEGIN; $sql COMMIT;"
echo "seeded $i journal rows and a week of work for $bot"
