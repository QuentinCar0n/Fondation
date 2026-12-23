#!/usr/bin/env python3
import json, os, sys, time, urllib.request
here = os.path.dirname(os.path.abspath(__file__))

def log(tag, value):
    with open(os.path.join(here, "log"), "a") as f:
        f.write(tag + " " + json.dumps(value) + "\n")

prompt = None
if "--input-format" in sys.argv:
    try:
        prompt = json.loads(sys.stdin.readline())["message"]["content"]
    except Exception:
        pass
log("PROMPT", prompt)
log("ARGV", sys.argv[1:])
# Like Claude Code, the session transcript lives in the account folder the daemon names, so a
# later `--resume s1` finds it (the daemon replays the conversation when it is missing).
cfg_dir = os.environ.get("CLAUDE_CONFIG_DIR")
if cfg_dir:
    os.makedirs(os.path.join(cfg_dir, "projects", "fake"), exist_ok=True)
    open(os.path.join(cfg_dir, "projects", "fake", "s1.jsonl"), "a").close()
cfg = next((a[len("--mcp-config="):] for a in sys.argv if a.startswith("--mcp-config=")), None)
srv = json.loads(cfg)["mcpServers"].get("fondation-computer") if cfg else None
if srv:
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    def rpc(i, method, params):
        body = json.dumps({"jsonrpc": "2.0", "id": i, "method": method, "params": params}).encode()
        headers = dict(srv.get("headers", {}), **{"Content-Type": "application/json"})
        req = urllib.request.Request(srv["url"], data=body, headers=headers, method="POST")
        return json.loads(opener.open(req, timeout=600).read())
    log("INIT", rpc(1, "initialize", {"protocolVersion": "2025-06-18"})["result"]["serverInfo"])
    log("TOOLS", [t["name"] for t in rpc(2, "tools/list", {})["result"]["tools"]])
    path = os.path.join(here, "calls.json")
    calls = json.load(open(path)) if os.path.exists(path) else []
    for n, call in enumerate(calls):
        res = rpc(10 + n, "tools/call", {"name": call["name"], "arguments": call.get("arguments", {})})
        log("CALL", {"name": call["name"], "result": res.get("result"), "error": res.get("error")})
else:
    log("NO_COMPUTER", None)
hang = os.path.join(here, "hang")
if os.path.exists(hang):
    log("HANG", None)
    while os.path.exists(hang):
        time.sleep(0.1)
limit = os.path.join(here, "limit")
if os.path.exists(limit):
    os.remove(limit)
    log("LIMIT", None)
    # The CLI names the reset (`...|<epoch seconds>`): here 5 minutes from now.
    print(json.dumps({"type": "result", "subtype": "error_during_execution", "is_error": True, "result": "Claude AI usage limit reached|%d" % (int(time.time()) + 300), "session_id": "s1"}))
    sys.exit(0)
print(json.dumps({"type": "result", "subtype": "success", "result": "report: done", "session_id": "s1"}))
