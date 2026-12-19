#!/usr/bin/env python3
"""Fake computer helper: JSON lines on stdin, JSON lines on stdout.

Behaviour comes from the JSON file named by FAKE_HELPER_SCRIPT (locked,
takeoverAfter, userEventAfter, userEventFile, exitFile, delayMs, permissions,
frontmostApp, frontmostPid, focusKnown, pointApps, menuBar, activeDuring,
elements, screen). Every request is logged without its token to FAKE_HELPER_LOG.

inspect answers frontmostPid (default 4242), focusKnown (default true) and,
for click, scroll and drag, pointApps (default: the frontmost app under each
point) and menuBar (default false; for ax_press and ax_set_value, true when the
element has a menu role, as the real helper does). activeDuring maps an action to the app active while it runs (default:
the frontmost app): an action carrying expectApp answers target_changed when
that app is neither expectApp nor in expectApps, as the real helper does
before each step.

State and refusals follow the real helper (`HelperState` in
apple/Tools/FondationComputerHelper/Sources/ComputerHelperCore/ToolBackend.swift):
one banner per bot (keyed on botId, else botName); a turn is active while a
banner is `running` and the helper is not stopped; a real user event sets the
takeover mark only during an active turn. Refusals, in order: an action while
stopped answers `stopped`, anything while locked `screen_locked`, an action
while taken over (the mark, or a paused banner with none running)
`user_took_control`. Reads are refused by the lock only. Each process has its
own `bootId` and starts with no banner, not stopped, like a relaunched helper.

userEventAfter names a tool: once, right after answering it, the fake sees a
user input event (as when the user answers an approval card with the Mac's
mouse). userEventFile names a file: when it exists at a request, the fake
removes it and sees a user input event before answering. Either sets the
takeover mark during an active turn: status reports it, and actions answer
user_took_control until ack_user_events, a running or hidden banner (no other
bot running), set_stopped or reset_banners clears it.

exitFile names a file: when it exists after a reply, the fake removes it and
exits as `fake_exit` does (the daemon's next call starts a fresh one, as when
the real helper crashes or is relaunched between two calls).
"""
import json
import os
import sys
import time
import uuid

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
           "ack_user_events", "reset_banners"}
READS = {"screenshot", "ax_tree", "app_list"}
MENU_ROLES = {"AXMenuBar", "AXMenuBarItem", "AXMenu", "AXMenuItem"}
state = {"stopped": False, "actions": 0, "takeover": False,
         "lastUserEventMs": None, "userEventDone": False, "banners": {},
         "bootId": uuid.uuid4().hex}


def any_phase(phase):
    return any(b["state"] == phase for b in state["banners"].values())


def turn_active():
    return any_phase("running") and not state["stopped"]


def user_event():
    """A real user input event, as the real helper's event tap sees it."""
    state["lastUserEventMs"] = int(time.time() * 1000)
    if turn_active():
        state["takeover"] = True


def refusal(tool):
    """`HelperState.refusal`: stop, lock, takeover; reads only by the lock."""
    action = tool not in READS
    if action and state["stopped"]:
        return "stopped", "bots are stopped"
    if script.get("locked"):
        return "screen_locked", "screen is locked"
    if action and (state["takeover"]
                   or (any_phase("paused") and not any_phase("running"))):
        return "user_took_control", "user input detected"
    return None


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
            "inputMonitoring": perms.get("inputMonitoring", True),
            "bootId": state["bootId"],
        }}
    if tool == "set_stopped":
        state["stopped"] = bool(args.get("stopped", True))
        state["takeover"] = False
        return {"id": rid, "ok": True, "result": {"stopped": state["stopped"]}}
    if tool == "ack_user_events":
        state["takeover"] = False
        return {"id": rid, "ok": True, "result": {}}
    if tool == "reset_banners":
        state["banners"] = {}
        state["takeover"] = False
        return {"id": rid, "ok": True, "result": {}}
    if tool == "set_banner":
        phase = args.get("state")
        if phase not in ("running", "paused", "hidden"):
            return fail(rid, "invalid_args", "bad banner state")
        key = args.get("botId") or args.get("botName") or ""
        if phase == "hidden":
            state["banners"].pop(key, None)
        else:
            state["banners"][key] = {"state": phase,
                                     "resumable": bool(args.get("resumable"))}
        others = any(k != key and b["state"] == "running"
                     for k, b in state["banners"].items())
        if phase != "paused" and not others:
            state["takeover"] = False
        return {"id": rid, "ok": True, "result": {}}
    if tool == "never_capture":
        return {"id": rid, "ok": True, "result": {}}
    if tool == "inspect":
        inner = args.get("args") or {}
        el = script.get("elements", {}).get(inner.get("elementId"), {})
        result = {
            "frontmostApp": script.get("frontmostApp"),
            "frontmostPid": script.get("frontmostPid", 4242),
            "elementApp": el.get("app"),
            "elementRole": el.get("role"),
            "elementFrame": el.get("frame"),
            "focusedRole": el.get("focusedRole"),
            "screenSize": script.get("screen"),
            "focusKnown": script.get("focusKnown", True),
        }
        points = {"click": 1, "scroll": 1, "drag": 2}.get(args.get("tool"))
        if points:
            result["pointApps"] = script.get(
                "pointApps", [script.get("frontmostApp")] * points)
            result["menuBar"] = bool(script.get("menuBar", False))
        elif args.get("tool") in ("ax_press", "ax_set_value"):
            result["menuBar"] = el.get("role") in MENU_ROLES
        return {"id": rid, "ok": True, "result": result}
    refused = refusal(tool)
    if refused:
        return fail(rid, *refused)
    # `Permissions.require`, then the takeover tap every action needs (`SystemBackend.run`).
    if tool == "screenshot" and not perms.get("screenRecording", True):
        return fail(rid, "permission_missing", "screen recording permission missing")
    if tool not in ("screenshot", "app_list", "app_open") and not perms.get("accessibility", True):
        return fail(rid, "permission_missing", "accessibility permission missing")
    if tool not in READS and not perms.get("inputMonitoring", True):
        return fail(rid, "permission_missing", "input monitoring permission missing")
    delay = script.get("delayMs", {}).get(tool)
    if delay:
        time.sleep(delay / 1000.0)
    # Checked again after the work, as the real helper does between the steps of an action.
    refused = refusal(tool)
    if refused:
        return fail(rid, *refused)
    if "expectApp" in args:
        active = script.get("activeDuring", {}).get(tool, script.get("frontmostApp"))
        if active != args["expectApp"] and active not in (args.get("expectApps") or []):
            return fail(rid, "target_changed", "the active app changed")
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
    event_file = script.get("userEventFile")
    if event_file and os.path.exists(event_file):
        os.remove(event_file)
        user_event()
    reply = handle(req)
    if not state["userEventDone"] and req.get("tool") == script.get("userEventAfter"):
        state["userEventDone"] = True
        user_event()
    sys.stdout.write(json.dumps(reply) + "\n")
    sys.stdout.flush()
    exit_file = script.get("exitFile")
    if exit_file and os.path.exists(exit_file):
        os.remove(exit_file)
        sys.exit(0)
