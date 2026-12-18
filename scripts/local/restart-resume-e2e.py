#!/usr/bin/env python3
"""Restart-safe turns, end to end, on a throwaway daemon (pilot 2026-12-15, bug 4).

Starts `fondationd up` on its own port with a temporary data directory and the replay provider,
runs a long turn (`/longturn`), stops the daemon in the middle of it, starts it again and checks
that the turn resumes: compact "Interrupted by restart" row, one resume turn sent by the app, no
duplicated user message, unique ordinals. Scenarios: graceful stop (SIGTERM), crash (SIGKILL),
setting off (no auto resume, then Retry through the API, then a second Retry refused).

Never touches the installed app, its data directory or the launchd daemon.

Usage: restart-resume-e2e.py <path/to/fondationd> [--port 47811]
"""

import argparse
import json
import os
import signal
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
import uuid

RESUME_TEXT = "Continue where you left off. Fondation restarted while you were working."

# API token of each daemon, by port: local writes need it (SEC1).
TOKENS = {}


class Daemon:
    def __init__(self, binary, port, data_dir, log):
        self.binary, self.port, self.data_dir, self.log = binary, port, data_dir, log
        self.proc = None

    def start(self):
        env = dict(os.environ)
        env.pop("FONDATION_EMBEDDED", None)
        env["FONDATION_ENABLE_REPLAY"] = "1"
        env.setdefault("FONDATION_SHUTDOWN_DRAIN_MS", "1500")
        t0 = time.monotonic()
        self.proc = subprocess.Popen(
            [self.binary, "--data-dir", self.data_dir, "up", "--port", str(self.port)],
            stdout=self.log, stderr=self.log, env=env,
        )
        while time.monotonic() - t0 < 30:
            try:
                if get(self.port, "/api/health") is not None:
                    with open(os.path.join(self.data_dir, "api-token")) as f:
                        TOKENS[self.port] = f.read().strip()
                    return (time.monotonic() - t0) * 1000
            except Exception:
                pass
            time.sleep(0.02)
        raise RuntimeError("daemon did not come up")

    def stop(self, sig):
        t0 = time.monotonic()
        self.proc.send_signal(sig)
        self.proc.wait(timeout=30)
        return (time.monotonic() - t0) * 1000


def request(port, method, path, body=None):
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(f"http://127.0.0.1:{port}{path}", data=data, method=method)
    req.add_header("Content-Type", "application/json")
    if port in TOKENS:
        req.add_header("Authorization", f"Bearer {TOKENS[port]}")
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            raw = r.read()
            return r.status, (json.loads(raw) if raw.strip() else None)
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode(errors="replace")


def get(port, path):
    code, body = request(port, "GET", path)
    return body if code == 200 else None


def dispatch(port, command):
    code, body = request(port, "POST", "/api/dispatch",
                         {"idempotency_key": f"e2e_{uuid.uuid4().hex}", "command": command})
    if code != 200:
        raise RuntimeError(f"dispatch {command['type']}: {code} {body}")
    return body


def items(port, thread_id):
    page = get(port, f"/api/threads/{thread_id}?limit=200")
    return page["items"], page["thread"]


def wait_for(pred, timeout, step=0.05):
    t0 = time.monotonic()
    while time.monotonic() - t0 < timeout:
        v = pred()
        if v:
            return v, (time.monotonic() - t0) * 1000
        time.sleep(step)
    raise TimeoutError("condition not met")


def new_thread(port, project_id, title):
    tid = f"thr_{uuid.uuid4().hex[:8]}"
    dispatch(port, {
        "type": "create_thread", "thread_id": tid, "project_id": project_id, "title": title,
        "provider_instance_id": "replay", "model_id": None, "runtime_mode": "auto",
        "interaction_mode": "default", "use_worktree": False, "base_branch": None,
        "parent_thread_id": None, "link_origin": None, "is_side_chat": False,
    })
    return tid


def send(port, tid, text):
    dispatch(port, {
        "type": "send_turn", "thread_id": tid, "run_id": f"run_{uuid.uuid4().hex}", "text": text,
        "attachments": [], "model_id": None, "provider_instance_id": None, "runtime_mode": None,
        "interaction_mode": None,
    })


def streaming_step(port, tid, n):
    its, _ = items(port, tid)
    return any(i["kind"]["type"] == "assistant_message" and f"Step {n} done." in i["kind"]["text"]
               for i in its)


def resumed_reply(port, tid):
    its, thread = items(port, tid)
    for i in its:
        if i["kind"]["type"] == "assistant_message" and i["kind"]["text"].startswith("Resumed session"):
            if thread["run_state"]["kind"] == "completed":
                return i["kind"]["text"]
    return None


def check_timeline(port, tid, prompt, expect_resume):
    its, thread = items(port, tid)
    users = [i for i in its if i["kind"]["type"] == "user_message"]
    typed = [u for u in users if u["kind"]["text"] == prompt]
    app = [u for u in users if (u["kind"].get("sender") or {}).get("attribution") == "app"]
    errors = [i for i in its if i["kind"]["type"] == "error"]
    ordinals = [i["ordinal"] for i in its]
    assert len(typed) == 1, f"user message duplicated: {len(typed)}"
    assert len(set(ordinals)) == len(ordinals), f"ordinals collide: {ordinals}"
    assert [e["kind"]["code"] for e in errors] == ["daemon_restarted"], errors
    if expect_resume:
        assert len(app) == 1 and app[0]["kind"]["text"] == RESUME_TEXT, app
    else:
        assert not app, app
    return thread


def scenario(d, port, project_id, name, sig, setting_on=True):
    print(f"\n== {name} ==")
    request(port, "PUT", "/api/kv/settings.continueAfterRestart", setting_on)
    tid = new_thread(port, project_id, name)
    prompt = "/longturn 30 restart test"
    send(port, tid, prompt)
    _, t_step = wait_for(lambda: streaming_step(port, tid, 4), 15)
    print(f"turn streaming (step 4 after {t_step:.0f} ms)")
    stop_ms = d.stop(sig)
    print(f"daemon stopped by {signal.Signals(sig).name} in {stop_ms:.0f} ms")
    restart_t0 = time.monotonic()
    up_ms = d.start()
    print(f"daemon back (health) in {up_ms:.0f} ms")
    if setting_on:
        reply, _ = wait_for(lambda: resumed_reply(port, tid), 20)
        total = (time.monotonic() - restart_t0) * 1000
        print(f"resumed turn completed {total:.0f} ms after the restart began: {reply!r}")
        assert "replay_sess_" in reply and "restart instructions" in reply, reply
        check_timeline(port, tid, prompt, expect_resume=True)
        return total
    _, thread = items(port, tid)
    assert thread["run_state"]["kind"] == "failed", thread["run_state"]
    check_timeline(port, tid, prompt, expect_resume=False)
    print("setting off: no auto resume, row offers Retry")
    t0 = time.monotonic()
    code, body = request(port, "POST", f"/api/threads/{tid}/resume-after-restart", {})
    assert code == 200, (code, body)
    reply, _ = wait_for(lambda: resumed_reply(port, tid), 20)
    print(f"Retry resumed in {(time.monotonic() - t0) * 1000:.0f} ms: {reply!r}")
    check_timeline(port, tid, prompt, expect_resume=True)
    code, _ = request(port, "POST", f"/api/threads/{tid}/resume-after-restart", {})
    assert code == 409, f"second Retry must be refused, got {code}"
    print("second Retry refused (409)")
    return None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("binary")
    ap.add_argument("--port", type=int, default=47811)
    args = ap.parse_args()
    data_dir = tempfile.mkdtemp(prefix="fondation-restart-e2e-")
    repo = os.path.join(data_dir, "repo")
    os.makedirs(repo)
    log_path = os.path.join(data_dir, "daemon.log")
    print(f"data dir {data_dir}, port {args.port}, log {log_path}")
    with open(log_path, "ab") as log:
        d = Daemon(args.binary, args.port, data_dir, log)
        print(f"daemon up in {d.start():.0f} ms")
        try:
            pid = f"prj_{uuid.uuid4().hex[:8]}"
            dispatch(args.port, {"type": "create_project", "project_id": pid, "name": "Restart E2E",
                                 "root_path": repo})
            graceful = scenario(d, args.port, pid, "graceful restart (SIGTERM)", signal.SIGTERM)
            crash = scenario(d, args.port, pid, "crash (SIGKILL)", signal.SIGKILL)
            scenario(d, args.port, pid, "setting off, Retry", signal.SIGTERM, setting_on=False)
            print(f"\nOK. Resume after restart: graceful {graceful:.0f} ms, crash {crash:.0f} ms")
        finally:
            if d.proc and d.proc.poll() is None:
                d.stop(signal.SIGTERM)


if __name__ == "__main__":
    sys.exit(main())
