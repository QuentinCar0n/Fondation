//! The fake agents of `chat_chaos_e2e`: Python scripts that read the mode from the prompt.

/// Fake `claude -p --output-format stream-json --input-format stream-json`.
pub const FAKE_CLAUDE: &str = r#"#!/usr/bin/env python3
import json, os, re, signal, sys, time
if sys.argv[1:] == ["--version"]:
    print("2.1.346 (Claude Code)"); sys.exit(0)
here = os.path.dirname(os.path.abspath(__file__))
def emit(o):
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
def mode_of(line):
    if os.path.exists(os.path.join(here, "force_ok")):
        return "ok"
    found = re.findall(r"MODE=([a-z_]+)", line)
    return found[-1] if found else "ok"
def hang(secs=60):
    end = time.time() + secs
    while time.time() < end:
        time.sleep(0.1)
    sys.exit(0)
sid = sys.argv[sys.argv.index("--resume") + 1] if "--resume" in sys.argv else "sid-%d" % os.getpid()
def text(t):
    emit({"type": "assistant", "session_id": sid, "message": {"content": [{"type": "text", "text": t}]}})
def ok():
    emit({"type": "result", "subtype": "success", "is_error": False, "session_id": sid, "result": ""})
def init():
    emit({"type": "system", "subtype": "init", "session_id": sid})
    conf = os.environ.get("CLAUDE_CONFIG_DIR")
    if conf:
        d = os.path.join(conf, "projects", "chaos")
        os.makedirs(d, exist_ok=True)
        open(os.path.join(d, sid + ".jsonl"), "a").close()
def finish():
    ok()
    for _ in sys.stdin:
        pass
first = sys.stdin.readline()
mode = mode_of(first)
if mode == "crash_early":
    sys.stderr.write("fatal: chaos crash before any output\n"); sys.stderr.flush()
    sys.exit(3)
if mode == "hang_ignore_term":
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
init()
if mode == "ok":
    text("reply ok")
    finish()
elif mode == "crash_partial":
    text("partial answer")
    emit({"type": "assistant", "session_id": sid, "message": {"content": [
        {"type": "tool_use", "id": "toolu_crash", "name": "Bash", "input": {"command": "make"}}]}})
    sys.stderr.write("fatal: chaos crash mid-stream\n"); sys.stderr.flush()
    sys.exit(1)
elif mode in ("hang_progress", "hang_ignore_term"):
    text("thinking hard")
    hang()
elif mode == "silent":
    hang()
elif mode == "garbage":
    out = sys.stdout.buffer
    for raw in [b"not json at all", b'{"type": "assistant", "message": {"content": [{"type": "te',
                b"\xff\xfe\x00 binary \xc3", b"[1, 2, 3]", b'"just a string"', b"null",
                b'{"type": "from_the_future", "x": 1}', b"", b"   "]:
        out.write(raw + b"\n")
    out.flush()
    text("survived garbage")
    finish()
elif mode == "oversized":
    sys.stdout.write("x" * (64 * 1024 * 1024 + 16) + "\n"); sys.stdout.flush()
    text("big " + "y" * 1_000_000)
    text("after huge line")
    finish()
elif mode == "error_slow":
    text("trying")
    emit({"type": "result", "subtype": "error_during_execution", "is_error": True,
          "session_id": sid, "result": "chaos boom"})
    hang()
elif mode == "perm":
    emit({"type": "assistant", "session_id": sid, "message": {"content": [
        {"type": "tool_use", "id": "toolu_perm", "name": "Bash", "input": {"command": "rm -rf build"}}]}})
    emit({"type": "control_request", "request_id": "cli-perm-1", "request": {
        "subtype": "can_use_tool", "tool_name": "Bash", "input": {"command": "rm -rf build"},
        "tool_use_id": "toolu_perm"}})
    for line in sys.stdin:
        m = json.loads(line)
        if m.get("type") == "control_response":
            text("permission answered")
            finish()
            break
elif mode == "steer":
    text("working")
    for line in sys.stdin:
        m = json.loads(line)
        if m.get("type") == "user":
            c = m["message"]["content"]
            if isinstance(c, list):
                c = " ".join(p.get("text", "") for p in c if isinstance(p, dict))
            text("steered: " + c)
            finish()
            break
elif mode == "wait_file":
    text("waiting for release")
    end = time.time() + 30
    while not os.path.exists(os.path.join(here, "release")) and time.time() < end:
        time.sleep(0.05)
    text("released")
    finish()
"#;

/// Fake `codex app-server` (JSON-RPC over stdio).
pub const FAKE_CODEX: &str = r#"#!/usr/bin/env python3
import json, os, re, sys, time
here = os.path.dirname(os.path.abspath(__file__))
if sys.argv[1:3] == ["debug", "models"]:
    sys.exit(0)
def send(o):
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
def mode_of(s):
    found = re.findall(r"MODE=([a-z_]+)", s)
    return found[-1] if found else "ok"
def delta(t, item="m1"):
    send({"jsonrpc": "2.0", "method": "item/agentMessage/delta",
          "params": {"threadId": "cx-1", "turnId": "turn-1", "itemId": item, "delta": t}})
def msg_done(t, item="m1"):
    send({"jsonrpc": "2.0", "method": "item/completed", "params": {"threadId": "cx-1", "turnId": "turn-1",
          "item": {"type": "agentMessage", "id": item, "text": t}}})
def done(status="completed", error=None):
    send({"jsonrpc": "2.0", "method": "turn/completed",
          "params": {"threadId": "cx-1", "turn": {"id": "turn-1", "status": status, "error": error, "items": []}}})
def reply(t, item="m1"):
    delta(t, item)
    msg_done(t, item)
    done()
mode = "ok"
linger = False
for line in sys.stdin:
    try:
        m = json.loads(line)
    except Exception:
        continue
    meth, i = m.get("method"), m.get("id")
    if meth == "initialize":
        send({"jsonrpc": "2.0", "id": i, "result": {}})
    elif meth in ("thread/start", "thread/resume"):
        send({"jsonrpc": "2.0", "id": i, "result": {"thread": {"id": "cx-1"}}})
    elif meth == "turn/start":
        mode = mode_of(json.dumps(m.get("params")))
        if mode == "crash_early":
            sys.stderr.write("fatal: chaos crash before any output\n"); sys.stderr.flush()
            sys.exit(3)
        send({"jsonrpc": "2.0", "id": i, "result": {"turn": {"id": "turn-1", "status": "inProgress"}}})
        send({"jsonrpc": "2.0", "method": "turn/started", "params": {"threadId": "cx-1", "turn": {"id": "turn-1"}}})
        if mode == "ok":
            reply("reply ok")
        elif mode == "crash_partial":
            delta("partial answer")
            send({"jsonrpc": "2.0", "method": "item/started", "params": {"threadId": "cx-1", "turnId": "turn-1",
                  "item": {"type": "commandExecution", "id": "c1", "command": "make", "status": "inProgress"}}})
            sys.stderr.write("fatal: chaos crash mid-stream\n"); sys.stderr.flush()
            sys.exit(1)
        elif mode == "hang_progress":
            delta("thinking hard")
        elif mode == "silent":
            pass
        elif mode == "garbage":
            out = sys.stdout.buffer
            for raw in [b"not json at all", b'{"jsonrpc": "2.0", "method": "item/agentMess',
                        b"\xff\xfe\x00 binary \xc3", b"[1, 2, 3]", b"null",
                        b'{"jsonrpc": "2.0", "method": "from/the/future", "params": {}}', b""]:
                out.write(raw + b"\n")
            out.flush()
            reply("survived garbage")
        elif mode == "oversized":
            sys.stdout.write("x" * (64 * 1024 * 1024 + 16) + "\n"); sys.stdout.flush()
            delta("big " + "y" * 1_000_000, "m0")
            msg_done("big " + "y" * 1_000_000, "m0")
            reply("after huge line")
        elif mode == "error_slow":
            delta("trying")
            send({"jsonrpc": "2.0", "method": "error", "params": {"threadId": "cx-1", "turnId": "turn-1",
                  "willRetry": False, "error": {"message": "chaos boom"}}})
            done("failed", {"message": "chaos boom"})
            linger = True
        elif mode == "perm":
            send({"jsonrpc": "2.0", "id": 50, "method": "item/commandExecution/requestApproval",
                  "params": {"threadId": "cx-1", "turnId": "turn-1", "itemId": "c1", "command": "rm -rf build"}})
        elif mode == "steer":
            delta("working ")
        elif mode == "wait_file":
            delta("waiting for release")
            end = time.time() + 30
            while not os.path.exists(os.path.join(here, "release")) and time.time() < end:
                time.sleep(0.05)
            reply("released", "m2")
    elif meth == "turn/steer":
        send({"jsonrpc": "2.0", "id": i, "result": {"turnId": "turn-1"}})
        t = m["params"]["input"][0]["text"]
        msg_done("working ")
        reply("steered: " + t, "m2")
    elif meth is None and i == 50:
        reply("permission answered", "m2")
    elif i is not None and meth is not None:
        send({"jsonrpc": "2.0", "id": i, "result": {}})
if linger:
    time.sleep(60)
"#;

/// Fake ACP agent (JSON-RPC over stdio).
pub const FAKE_ACP: &str = r#"#!/usr/bin/env python3
import json, os, re, sys, time
here = os.path.dirname(os.path.abspath(__file__))
def send(o):
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
def mode_of(s):
    found = re.findall(r"MODE=([a-z_]+)", s)
    return found[-1] if found else "ok"
def chunk(t):
    send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "ses_1", "update": {
        "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": t}}}})
prompt_id = None
linger = False
for line in sys.stdin:
    try:
        m = json.loads(line)
    except Exception:
        continue
    meth, i = m.get("method"), m.get("id")
    if meth == "initialize":
        send({"jsonrpc": "2.0", "id": i, "result": {"protocolVersion": 1, "agentCapabilities": {}}})
    elif meth in ("session/new", "session/load", "session/resume"):
        send({"jsonrpc": "2.0", "id": i, "result": {"sessionId": "ses_1"}})
    elif meth == "session/prompt":
        prompt_id = i
        mode = mode_of(json.dumps(m.get("params")))
        def end():
            send({"jsonrpc": "2.0", "id": prompt_id, "result": {"stopReason": "end_turn"}})
        if mode == "ok":
            chunk("reply ok"); end()
        elif mode == "crash_early":
            sys.stderr.write("fatal: chaos crash before any output\n"); sys.stderr.flush()
            sys.exit(3)
        elif mode == "crash_partial":
            chunk("partial answer")
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "ses_1", "update": {
                "sessionUpdate": "tool_call", "toolCallId": "tc1", "title": "make", "kind": "execute",
                "status": "in_progress"}}})
            sys.stderr.write("fatal: chaos crash mid-stream\n"); sys.stderr.flush()
            sys.exit(1)
        elif mode == "hang_progress":
            chunk("thinking hard")
        elif mode == "silent":
            pass
        elif mode == "garbage":
            out = sys.stdout.buffer
            for raw in [b"not json at all", b'{"jsonrpc": "2.0", "method": "session/upd',
                        b"\xff\xfe\x00 binary \xc3", b"[1, 2, 3]", b"null",
                        b'{"jsonrpc": "2.0", "method": "from/the/future", "params": {}}', b""]:
                out.write(raw + b"\n")
            out.flush()
            chunk("survived garbage"); end()
        elif mode == "oversized":
            sys.stdout.write("x" * (64 * 1024 * 1024 + 16) + "\n"); sys.stdout.flush()
            chunk("after huge line"); end()
        elif mode == "error_slow":
            chunk("trying")
            send({"jsonrpc": "2.0", "id": i, "error": {"code": -32603, "message": "chaos boom"}})
            linger = True
        elif mode == "perm":
            send({"jsonrpc": "2.0", "id": 99, "method": "session/request_permission", "params": {
                "sessionId": "ses_1", "toolCall": {"toolCallId": "c1", "title": "rm -rf build"},
                "options": [{"optionId": "yes", "name": "Allow", "kind": "allow_once"},
                            {"optionId": "no", "name": "Reject", "kind": "reject_once"}]}})
        elif mode == "wait_file":
            chunk("waiting for release")
            end_at = time.time() + 30
            while not os.path.exists(os.path.join(here, "release")) and time.time() < end_at:
                time.sleep(0.05)
            chunk(" released"); end()
    elif meth is None and i == 99:
        chunk("permission answered")
        send({"jsonrpc": "2.0", "id": prompt_id, "result": {"stopReason": "end_turn"}})
    elif i is not None and meth is not None:
        send({"jsonrpc": "2.0", "id": i, "result": {}})
if linger:
    time.sleep(60)
"#;
