#!/usr/bin/env python3
"""Fake computer helper: JSON lines on stdin, JSON lines on stdout.

Behaviour comes from the JSON file named by FAKE_HELPER_SCRIPT (locked,
takeoverAfter, userEventAfter, delayMs, permissions, frontmostApp, elements,
screen). Every request is logged without its token to FAKE_HELPER_LOG.

userEventAfter names a tool: once, right after answering it, the fake sees a
user input event (as when the user answers an approval card with the Mac's
mouse). That sets the takeover mark: status reports it, and actions answer
user_took_control until ack_user_events clears it.
"""
import json
import os
import sys
import time

JPEG = ("/9j/4AAQSkZJRgABAQEASABIAAD/2wBDAP//////////////////////////////////////"
        "////////////////////////////////////////////////wgALCAABAAEBAREA/8QAFBAB"
        "AAAAAAAAAAAAAAAAAAAAAP/aAAgBAQABPxA=")

script = {}
path = os.environ.get("FAKE_HELPER_SCRIPT")
if path:
    with open(path) as f:
        script = json.load(f)
log_path = os.environ.get("FAKE_HELPER_LOG")

CONTROL = {"status", "inspect", "set_stopped", "set_banner", "never_capture",
           "ack_user_events"}
state = {"stopped": False, "actions": 0, "takeover": False,
         "lastUserEventMs": None, "userEventDone": False}


def log(req):
    if not log_path:
        return
    entry = {k: v for k, v in req.items() if k != "token"}
    with open(log_path, "a") as f:
        f.write(json.dumps(entry) + "\n")


def fail(rid, code, message):
    return {"id": rid, "ok": False, "error": {"code": code, "message": message}}


def handle(req):
    rid, tool, args = req.get("id"), req.get("tool"), req.get("args") or {}
    perms = script.get("permissions", {})
    if tool == "fake_exit":
        sys.exit(0)
    if tool == "fake_argv":
        return {"id": rid, "ok": True, "result": {"argv": sys.argv[1:]}}
    if tool == "status":
        return {"id": rid, "ok": True, "result": {
            "running": True,
            "accessibility": perms.get("accessibility", True),
            "screenRecording": perms.get("screenRecording", True),
            "version": "fake-1",
            "screenLocked": bool(script.get("locked", False)),
            "frontmostApp": script.get("frontmostApp"),
            "takeover": state["takeover"],
            "lastUserEventMs": state["lastUserEventMs"],
            "stopped": state["stopped"],
            "resumeRequested": False,
            "stopRequested": False,
        }}
    if tool == "set_stopped":
        state["stopped"] = bool(args.get("stopped", True))
        return {"id": rid, "ok": True, "result": {"stopped": state["stopped"]}}
    if tool == "ack_user_events":
        state["takeover"] = False
        return {"id": rid, "ok": True, "result": {}}
    if tool in ("set_banner", "never_capture"):
        return {"id": rid, "ok": True, "result": {}}
    if tool == "inspect":
        inner = args.get("args") or {}
        el = script.get("elements", {}).get(inner.get("elementId"), {})
        return {"id": rid, "ok": True, "result": {
            "frontmostApp": script.get("frontmostApp"),
            "elementApp": el.get("app"),
            "elementRole": el.get("role"),
            "elementFrame": el.get("frame"),
            "screenSize": script.get("screen"),
        }}
    delay = script.get("delayMs", {}).get(tool)
    if delay:
        time.sleep(delay / 1000.0)
    if state["stopped"]:
        return fail(rid, "stopped", "bots are stopped")
    if script.get("locked"):
        return fail(rid, "screen_locked", "screen is locked")
    if not perms.get("accessibility", True):
        return fail(rid, "permission_missing", "accessibility")
    if state["takeover"]:
        return fail(rid, "user_took_control", "user input detected")
    state["actions"] += 1
    after = script.get("takeoverAfter")
    if after is not None and state["actions"] > after:
        return fail(rid, "user_took_control", "user input detected")
    resp = {"id": rid, "ok": True, "result": {"tool": tool}, "durationMs": 1}
    resp["screenshotJpegB64"] = JPEG
    resp["thumbJpegB64"] = JPEG
    return resp


for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    req = json.loads(raw)
    log(req)
    reply = handle(req)
    if not state["userEventDone"] and req.get("tool") == script.get("userEventAfter"):
        state["userEventDone"] = True
        state["takeover"] = True
        state["lastUserEventMs"] = int(time.time() * 1000)
    sys.stdout.write(json.dumps(reply) + "\n")
    sys.stdout.flush()
