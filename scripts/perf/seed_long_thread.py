#!/usr/bin/env python3
"""Seed a throwaway Fondation daemon with a long chat thread for performance benches.

Usage:
    scripts/perf/seed_long_thread.py --port 7610 [--turns 2000]

Only talks to the daemon on --port (never 7433, 3999, 4021, 50338). It creates one project and
one long thread ("Perf: long thread") with, per turn: a user message, a reasoning item, a
command run, a file change every 3rd turn, an MCP tool call every 7th turn, and a long Markdown
answer (headings, lists, a code block, a table every 4th turn, an inline image every 25th turn).
It also creates "Perf: short thread" for thread switch timings. Prints the thread ids as JSON.
"""

import argparse
import base64
import http.client
import json
import os
import struct
import subprocess
import sys
import tempfile
import time
import uuid
import zlib

FORBIDDEN_PORTS = {7433, 3999, 4021, 50338}


def png(width, height):
    """A small gradient PNG, base64, for Markdown images."""
    raw = b""
    for y in range(height):
        raw += b"\x00" + bytes(
            v for x in range(width) for v in ((x * 255) // width, (y * 255) // height, 160)
        )

    def chunk(tag, data):
        c = struct.pack(">I", len(data)) + tag + data
        return c + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    body = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
    body += chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b"")
    return base64.b64encode(body).decode()


IMAGE = png(240, 120)

CODE_SWIFT = """```swift
struct TimelineRow: View {
    let item: TurnItem
    var body: some View {
        switch item.kind {
        case .assistantMessage(let text, _):
            MarkdownView(text)
        default:
            EmptyView()
        }
    }
}
```"""

CODE_RUST = """```rust
pub fn get_thread_page(&self, thread_id: &str, limit: u32) -> Result<TimelinePage, StoreError> {
    let conn = self.conn.lock();
    let cap = limit.clamp(1, 200) as i64;
    let mut stmt = conn.prepare("SELECT payload FROM proj_turn_items WHERE thread_id = ?1 ORDER BY ordinal DESC LIMIT ?2")?;
    let items = stmt.query_map(params![thread_id, cap], |r| r.get::<_, Vec<u8>>(0))?;
    Ok(TimelinePage { thread, items: items.collect(), has_earlier: true, gap_before_ordinal: None, total_items: 0 })
}
```"""

TABLE = """| Metric | Before | After | Target |
|:--|--:|--:|--:|
| Open thread | 412 ms | 96 ms | 150 ms |
| Scroll hitches | 37 | 0 | 0 |
| Stream main thread | 21.4 ms | 1.8 ms | 4 ms |
| Typing latency | 48 ms | 6 ms | 16 ms |"""


def answer(turn):
    parts = [
        f"## Turn {turn}: what changed",
        "",
        f"I looked at the timeline code for step **{turn}** and found the hot path. "
        "The view rebuilt every row on each token, parsed the Markdown again, and decoded the whole page "
        "on the main thread. Here is the summary, with `inline code`, a [link](https://example.com/docs) "
        "and *emphasis* so the inline renderer has work to do.",
        "",
        "- Rows keep a stable identity, so SwiftUI diffs only the row that changed.",
        "- Parsed Markdown is cached per message id and source hash.",
        "- Stream updates are applied in place from the event, not refetched.",
        "  - Nested point: the page request stays for reconnects only.",
        "",
        CODE_SWIFT if turn % 2 == 0 else CODE_RUST,
        "",
        "1. Measure first.",
        "2. Fix the biggest cost.",
        "3. Measure again.",
        "",
    ]
    if turn % 4 == 0:
        parts += [TABLE, ""]
    if turn % 25 == 0:
        parts += [f"![Latency chart](data:image/png;base64,{IMAGE})", ""]
    parts.append(
        "> Note: numbers above are from the seeded perf thread. "
        "A long closing paragraph follows so the row wraps over several lines at the default column width, "
        "which is the common case for real answers from coding agents that explain their reasoning."
    )
    return "\n".join(parts)


class Client:
    def __init__(self, port, token):
        self.port = port
        # Local writes need the daemon's API token (SEC1).
        self.token = token
        self.conn = http.client.HTTPConnection("127.0.0.1", port, timeout=30)

    def request(self, method, path, body=None):
        data = json.dumps(body).encode() if body is not None else None
        headers = {"Content-Type": "application/json"} if data else {}
        headers["Authorization"] = f"Bearer {self.token}"
        for attempt in range(3):
            try:
                self.conn.request(method, path, body=data, headers=headers)
                resp = self.conn.getresponse()
                raw = resp.read()
                if resp.status >= 300:
                    raise RuntimeError(f"{method} {path}: HTTP {resp.status}: {raw[:300]!r}")
                return json.loads(raw) if raw else None
            except (http.client.HTTPException, ConnectionError):
                if attempt == 2:
                    raise
                self.conn.close()
                self.conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=30)

    def dispatch(self, command):
        return self.request(
            "POST", "/api/dispatch", {"idempotency_key": uuid.uuid4().hex, "command": command}
        )


def item(thread_id, run_id, ordinal, kind, t):
    return {
        "id": f"itm_{uuid.uuid4().hex}",
        "thread_id": thread_id,
        "run_id": run_id,
        "ordinal": ordinal,
        "created_at_ms": t,
        "updated_at_ms": t,
        "kind": kind,
    }


def seed_thread(c, project_id, title, turns, provider):
    thread_id = f"thr_{uuid.uuid4().hex[:12]}"
    c.dispatch(
        {
            "type": "create_thread",
            "thread_id": thread_id,
            "project_id": project_id,
            "title": title,
            "provider_instance_id": provider,
            "model_id": None,
            "runtime_mode": "full_access",
            "interaction_mode": "default",
            "use_worktree": False,
            "base_branch": None,
        }
    )
    page = c.request("GET", f"/api/threads/{thread_id}")
    ordinal = max((i["ordinal"] for i in page["items"]), default=0) + 1
    t0 = int(time.time() * 1000) - turns * 60_000
    for turn in range(1, turns + 1):
        run_id = f"run_{uuid.uuid4().hex[:12]}"
        t = t0 + turn * 60_000
        kinds = [
            {
                "type": "user_message",
                "text": f"Turn {turn}: make the chat faster. Check the timeline, the markdown cache and the stream path.",
                "attachments": [],
                "is_steer": False,
            },
            {"type": "reasoning", "text": f"Thinking about turn {turn}: profile, then fix.", "duration_ms": 1200, "collapsed": True},
            {
                "type": "command_execution",
                "command_id": f"cmd_{uuid.uuid4().hex[:12]}",
                "command": "cargo test -p fondation-store",
                "cwd": "/tmp/perf",
                "exit_code": 0,
                "duration_ms": 840,
            },
        ]
        if turn % 3 == 0:
            kinds.append({"type": "file_change", "path": f"src/timeline_{turn % 17}.rs", "added": 24, "removed": 7, "status": "modified"})
        if turn % 7 == 0:
            kinds.append({"type": "dynamic_tool", "name": "search_docs", "summary": "Searched the docs for LazyVStack", "status": "completed", "server": "docs"})
        kinds.append({"type": "assistant_message", "text": answer(turn), "streaming": False})
        for k in kinds:
            c.dispatch({"type": "provider_item_upserted", "item": item(thread_id, run_id, ordinal, k, t)})
            ordinal += 1
            t += 1
        if turn % 200 == 0:
            print(f"  {title}: {turn}/{turns} turns, {ordinal - 1} items", file=sys.stderr)
    return thread_id, ordinal - 1


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, required=True)
    ap.add_argument("--turns", type=int, default=2000)
    ap.add_argument("--provider", default="replay")
    ap.add_argument("--data-dir", required=True, help="the daemon's data directory (api-token)")
    args = ap.parse_args()
    if args.port in FORBIDDEN_PORTS:
        sys.exit(f"refusing port {args.port}: reserved for a real Fondation or T3 instance")

    root = tempfile.mkdtemp(prefix="fondation-perf-project-")
    subprocess.run(["git", "init", "-q", root], check=True)
    with open(os.path.join(args.data_dir, "api-token")) as f:
        c = Client(args.port, f.read().strip())
    project_id = f"prj_{uuid.uuid4().hex[:10]}"
    c.dispatch({"type": "create_project", "project_id": project_id, "name": "Perf", "root_path": root})
    started = time.time()
    short_id, short_items = seed_thread(c, project_id, "Perf: short thread", 20, args.provider)
    long_id, long_items = seed_thread(c, project_id, "Perf: long thread", args.turns, args.provider)
    print(
        json.dumps(
            {
                "project_id": project_id,
                "project_root": root,
                "long_thread_id": long_id,
                "long_items": long_items,
                "short_thread_id": short_id,
                "short_items": short_items,
                "seconds": round(time.time() - started, 1),
            }
        )
    )


if __name__ == "__main__":
    main()
