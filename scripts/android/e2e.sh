#!/usr/bin/env bash
# Android end to end on fondev-linux: the app on the emulator against a real test fondationd.
#
#   scripts/android/e2e.sh            build, run, clean up
#   KEEP_EMULATOR=1 scripts/android/e2e.sh   leave the emulator running afterwards
#
# 1. Builds fondationd, the Android core libraries and the app with its test APK.
# 2. Starts a throwaway fondationd on its own data dir and port, scripted agents only (the same
#    replay agent as TestDaemon in crates/fondation-client-core/tests/support/mod.rs, through the
#    flags of the E2E user bench: FONDATION_ENABLE_REPLAY=1 FONDATION_REPLAY_ONLY=1). The app
#    creates threads on "claude-default", which this daemon does not register: the daemon reroutes
#    the turn to the replay agent, so no real model is ever called. The reply to the test prompt
#    comes from a fixture and streams in chunks.
# 3. Creates a project, gets a pairing link from /api/pair/scoped, rewrites its host to 10.0.2.2
#    (the emulator's address for the VM's loopback), starts the emulator, installs the app and runs
#    FullTurnTest with the instrumentation argument pairLink while approving the pairing request
#    through /api/pair/requests/{id}/approve. The turn ends with an approval card ("/approve", a
#    replay agent trigger) answered on the phone. Then force-stops the app and runs
#    FullTurnTest#relaunchReattachesWithoutPairing in a new process on the same install.
# 4. When ~/.config/fondev/e2e.env holds FONDATION_E2E_ACCOUNT_URL and FONDATION_E2E_MAIL_TEST_KEY,
#    also runs FullTurnTest#connectSignInListsMachines on a fresh install. Those values are never
#    printed and never passed as instrumentation arguments (the runner may log them): they are
#    written through adb's stdin to a 0600 file under /data/local/tmp that the test reads and
#    deletes (the EXIT trap deletes it too). After that run, logcat is checked to hold neither
#    value (only the match counts are printed) before it is saved.
set -euo pipefail

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$repo"
SDK="${ANDROID_HOME:-$HOME/Android/Sdk}"
export ANDROID_HOME="$SDK"
ADB="$SDK/platform-tools/adb"
SERIAL="emulator-${FONDATION_EMULATOR_PORT:-5554}"
PORT="${FONDATION_E2E_PORT:-47950}"
APP_ID=app.fondation.android
RUNNER="$APP_ID.test/androidx.test.runner.AndroidJUnitRunner"
TEST_CLASS="$APP_ID.e2e.FullTurnTest"
# Same path as FullTurnTest.ACCOUNT_FILE.
ACCOUNT_FILE=/data/local/tmp/fondation-e2e-account
# Same values as FullTurnTest (PROJECT_NAME, PROMPT, REPLY_END).
PROJECT_NAME=android-e2e
PROMPT="Réponds juste OK"
REPLY="OK. Ce texte de test est rejoué en direct."

log() { printf '[e2e] %s\n' "$*"; }

if [ ! -e /dev/kvm ]; then
  echo "e2e.sh: /dev/kvm is missing: the emulator cannot be accelerated on this VM." >&2
  echo "        Spec risk: run the UI tests on Firebase Test Lab or a slower ARM emulator." >&2
  exit 3
fi

work=$(mktemp -d /tmp/fondation-android-e2e.XXXXXX)
daemon_pid=""
approver_pid=""
# shellcheck disable=SC2317 # called through the EXIT trap
cleanup() {
  set +e
  [ -n "$approver_pid" ] && kill "$approver_pid" 2>/dev/null
  "$ADB" -s "$SERIAL" shell rm -f "$ACCOUNT_FILE" >/dev/null 2>&1
  if [ -n "$daemon_pid" ]; then
    kill "$daemon_pid" 2>/dev/null
    for _ in $(seq 1 30); do kill -0 "$daemon_pid" 2>/dev/null || break; sleep 1; done
    kill -9 "$daemon_pid" 2>/dev/null
  fi
  [ "${KEEP_EMULATOR:-0}" = 1 ] || scripts/android/emulator.sh stop >/dev/null
  log "logs kept in $work"
}
trap cleanup EXIT

# --- Build -------------------------------------------------------------------------------------
log "building fondationd"
cargo build --locked -p fondationd
log "building the Android core libraries and bindings"
scripts/client-core/build-android.sh
log "building the app and its test APK"
(cd android && ./gradlew :app:assembleDebug :app:assembleDebugAndroidTest --no-daemon -q)

# --- Test daemon -------------------------------------------------------------------------------
if ss -ltn "( sport = :$PORT )" | grep -q ":$PORT"; then
  echo "e2e.sh: port $PORT is busy (set FONDATION_E2E_PORT)" >&2
  exit 1
fi
data="$work/data"
mkdir -p "$data" "$work/project"
git -C "$work/project" init -q
python3 -I -c 'import json,sys; json.dump({sys.argv[1]: sys.argv[2]}, open(sys.argv[3], "w"), ensure_ascii=False)' \
  "$PROMPT" "$REPLY" "$work/replay-fixtures.json"
log "starting the test daemon on 127.0.0.1:$PORT (data $data)"
# Empty environment plus an allowlist: no provider API key, no ~/.claude credential, no user HOME.
mkdir -p "$work/home"
env -i \
  PATH=/usr/local/bin:/usr/bin:/bin \
  HOME="$work/home" \
  LANG=C.UTF-8 \
  RUST_LOG=info \
  FONDATION_ENABLE_REPLAY=1 FONDATION_REPLAY_ONLY=1 \
  FONDATION_REPLAY_FIXTURES="$work/replay-fixtures.json" \
  FONDATION_REPLAY_STREAM_CHARS=4 FONDATION_REPLAY_STREAM_DELAY_MS=900 \
  target/debug/fondationd --data-dir "$data" up --port "$PORT" >"$work/daemon.log" 2>&1 &
daemon_pid=$!
base="http://127.0.0.1:$PORT"
for _ in $(seq 1 150); do
  curl -fsS "$base/api/health" >/dev/null 2>&1 && break
  kill -0 "$daemon_pid" 2>/dev/null || { echo "e2e.sh: daemon exited, see $work/daemon.log" >&2; exit 1; }
  sleep 0.2
done
curl -fsS "$base/api/health" >/dev/null
token=$(cat "$data/api-token")
api() { curl -fsS -H "Authorization: Bearer $token" -H 'content-type: application/json' "$@"; }

api -X POST "$base/api/dispatch" -d "$(jq -n --arg root "$work/project" --arg name "$PROJECT_NAME" \
  '{idempotency_key: "android_e2e_project", command: {type: "create_project", project_id: "p-android-e2e", name: $name, root_path: $root}}')" >/dev/null

link=$(api "$base/api/pair/scoped?scopes=all&label=android-e2e&host=127.0.0.1" | jq -r .uri)
# The emulator reaches the VM's loopback at 10.0.2.2.
link=${link//127.0.0.1/10.0.2.2}
case "$link" in fondation://pair\?*10.0.2.2*) ;; *)
  echo "e2e.sh: unexpected pairing link from /api/pair/scoped" >&2
  exit 1
  ;;
esac
case "$link" in *"'"*) echo "e2e.sh: quote in pairing link" >&2; exit 1 ;; esac

# Approves every pending pairing request, as the Mac's toast does.
approve_loop() {
  while true; do
    api "$base/api/pair/requests" 2>/dev/null |
      jq -r '(if type == "array" then . else (.requests // []) end)[] | select((.status // "pending") == "pending") | .id' 2>/dev/null |
      while read -r id; do
        [ -n "$id" ] || continue
        if api -X POST "$base/api/pair/requests/$id/approve" -d '{}' >/dev/null; then
          echo "[e2e] approved pairing request $id"
        fi
      done
    sleep 1
  done
}

# --- Emulator and app --------------------------------------------------------------------------
scripts/android/emulator.sh start
apk=android/app/build/outputs/apk/debug/app-debug.apk
test_apk=android/app/build/outputs/apk/androidTest/debug/app-debug-androidTest.apk

fresh_install() {
  "$ADB" -s "$SERIAL" uninstall "$APP_ID" >/dev/null 2>&1 || true
  "$ADB" -s "$SERIAL" uninstall "$APP_ID.test" >/dev/null 2>&1 || true
  "$ADB" -s "$SERIAL" install -g -t "$apk" >/dev/null
  "$ADB" -s "$SERIAL" install -t "$test_apk" >/dev/null
}

# Runs one test method through adb's stdin. Arguments: method name, output file, then "-e key
# value" pairs already single-quoted for the device shell (never a secret: see ACCOUNT_FILE).
run_test() {
  local method=$1 out=$2
  shift 2
  printf 'am instrument -w -r %s -e class %s#%s %s\nexit\n' "$*" "$TEST_CLASS" "$method" "$RUNNER" |
    timeout 600 "$ADB" -s "$SERIAL" shell >"$out" 2>&1 || true # a test that hangs must not keep the emulator
  # Status codes: 0 test passed, -1 error, -2 failure, -3 ignored, -4 assumption failed.
  if grep -q 'INSTRUMENTATION_STATUS_CODE: 0' "$out" &&
    ! grep -Eq 'INSTRUMENTATION_STATUS_CODE: -[1-4]' "$out" &&
    grep -q 'INSTRUMENTATION_CODE: -1' "$out"; then
    log "PASS $method"
    return 0
  fi
  log "FAIL $method (instrumentation output in $out)"
  grep -E 'INSTRUMENTATION_STATUS: stack=|AssertionError|Exception' "$out" | head -20 >&2 || true
  return 1
}

# The first minute after a boot is busy with the system's own work: a test started in it can wait
# for ever for an idle screen.
sleep 45
status=0
fresh_install
approve_loop >"$work/approver.log" 2>&1 &
approver_pid=$!
log "running FullTurnTest (pairing, home, live reply)"
"$ADB" -s "$SERIAL" logcat -c || true
run_test pairSendAndSeeLiveThenFinalReply "$work/full-turn.txt" "-e pairLink '$link'" || status=1
"$ADB" -s "$SERIAL" logcat -d >"$work/logcat-full-turn.txt" 2>&1 || true
kill "$approver_pid" 2>/dev/null || true
approver_pid=""
cat "$work/approver.log"

# Same install, new process: the app must attach again by itself (no pairing) and come online.
log "running FullTurnTest#relaunchReattachesWithoutPairing (force-stop, then a new process)"
"$ADB" -s "$SERIAL" shell am force-stop "$APP_ID" || true
"$ADB" -s "$SERIAL" logcat -c || true
run_test relaunchReattachesWithoutPairing "$work/relaunch.txt" || status=1
"$ADB" -s "$SERIAL" logcat -d >"$work/logcat-relaunch.txt" 2>&1 || true

# --- Fondation Connect sign-in (optional) ------------------------------------------------------
secrets="$HOME/.config/fondev/e2e.env"
account_ok=0
if [ -f "$secrets" ]; then
  # shellcheck disable=SC1090 # private file outside the repository, never printed
  . "$secrets"
  if [ -n "${FONDATION_E2E_ACCOUNT_URL:-}" ] && [ -n "${FONDATION_E2E_MAIL_TEST_KEY:-}" ]; then
    account_ok=1
  fi
fi
if [ "$account_ok" = 1 ]; then
  case "$FONDATION_E2E_ACCOUNT_URL$FONDATION_E2E_MAIL_TEST_KEY" in *"'"*)
    echo "e2e.sh: quote in the account settings" >&2
    exit 1
    ;;
  esac
  log "running FullTurnTest#connectSignInListsMachines (account service from $secrets)"
  fresh_install
  # The values only travel on adb's stdin, inside a here-document of the device shell (no device
  # or host command line holds them). The file is 0600, owned by the shell user.
  printf 'umask 077\ncat > %s <<'"'"'FONDATION_EOF'"'"'\n%s\n%s\nFONDATION_EOF\nexit\n' \
    "$ACCOUNT_FILE" "$FONDATION_E2E_ACCOUNT_URL" "$FONDATION_E2E_MAIL_TEST_KEY" |
    "$ADB" -s "$SERIAL" shell >/dev/null
  "$ADB" -s "$SERIAL" logcat -c || true
  run_test connectSignInListsMachines "$work/connect.txt" || status=1
  "$ADB" -s "$SERIAL" shell rm -f "$ACCOUNT_FILE" >/dev/null 2>&1 || true
  # Logcat must hold neither value; only the counts are printed, the file is saved only if clean.
  key_hits=$("$ADB" -s "$SERIAL" logcat -d | grep -cF "$FONDATION_E2E_MAIL_TEST_KEY" || true)
  url_hits=$("$ADB" -s "$SERIAL" logcat -d | grep -cF "$FONDATION_E2E_ACCOUNT_URL" || true)
  log "logcat after the connect run: mail key matches=$key_hits, account URL matches=$url_hits"
  if [ "$key_hits" = 0 ] && [ "$url_hits" = 0 ]; then
    "$ADB" -s "$SERIAL" logcat -d >"$work/logcat-connect.txt" 2>&1 || true
  else
    log "FAIL logcat holds the account settings: not saved"
    status=1
  fi
else
  log "SKIP connectSignInListsMachines: no FONDATION_E2E_ACCOUNT_URL / FONDATION_E2E_MAIL_TEST_KEY in $secrets"
fi

if [ "$status" = 0 ]; then log "e2e PASS"; else log "e2e FAIL"; fi
exit "$status"
