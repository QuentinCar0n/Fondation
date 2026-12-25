#!/usr/bin/env python3
"""Kills the iPhone app a moment after its next message is on the disk (DV5). A tap of the bench returns up to a second
after the finger: too late for a kill this close. E2E_SIM picks the simulator.

    ios-kill-after-send.py arm <folder> <seconds>   returns at once; the kill comes <seconds> after the message is written
    ios-kill-after-send.py wait <folder>            waits for that kill, and says what the disk held then
"""
import json, os, pathlib, signal, subprocess, sys, time

BUNDLE = "com.ultra.fondation.mobile.e2e"
SIM = os.environ.get("E2E_SIM", "iPhone")


def container(kind):
    return subprocess.run(["xcrun", "simctl", "get_app_container", SIM, BUNDLE, kind], check=True, capture_output=True, text=True).stdout.strip()


def pids(app):
    """The app only: its command starts with the path of its own binary."""
    out = subprocess.run(["ps", "-axo", "pid=,command="], capture_output=True, text=True).stdout
    return [int(l.split(None, 1)[0]) for l in out.splitlines() if l.split(None, 1)[1].startswith(app + "/")]


def outbox(support):
    try:
        return json.loads((support / "Unsent/fondation.mobile.threadOutbox.json").read_text())
    except (OSError, ValueError):
        return []


def disk(support):
    takes = {}
    for m in (support / "Dictations").glob("*/manifest.json"):
        r = json.loads(m.read_text())
        takes[r["id"]] = r
    held = support / "Dictations/held.json"
    drafts = support / "Unsent/fondation.threadDrafts.v1.json"
    return {"outbox": outbox(support), "takes": takes, "held": json.loads(held.read_text()) if held.exists() else None,
            "drafts": json.loads(drafts.read_text()) if drafts.exists() else None}


def main():
    folder = pathlib.Path(sys.argv[2])
    told = folder / "killed.json"
    if sys.argv[1] == "wait":
        end = time.time() + 20
        while not told.exists():
            if time.time() > end:
                sys.exit("the app was not killed: no message was written")
            time.sleep(0.1)
        print(told.read_text())
        return
    folder.mkdir(parents=True, exist_ok=True)
    told.unlink(missing_ok=True)
    support, app = pathlib.Path(container("data")) / "Library/Application Support", container("app")
    app, before = pids(app), {m["id"] for m in outbox(support)}
    if not app:
        sys.exit("the app does not run")
    if os.fork():
        return
    os.setsid()
    for fd in range(3):
        os.dup2(os.open(os.devnull, os.O_RDWR), fd)
    end = time.time() + 60
    while time.time() < end:
        if {m["id"] for m in outbox(support)} - before:
            time.sleep(float(sys.argv[3]))
            for pid in app:
                os.kill(pid, signal.SIGKILL)
            part = folder / "part.json"
            part.write_text(json.dumps(disk(support), indent=1))
            part.rename(told)
            return
        time.sleep(0.005)


main()
