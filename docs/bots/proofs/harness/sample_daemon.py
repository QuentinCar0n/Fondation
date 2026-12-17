"""Sample-data server for rendering the Today screen (iPhone simulator and the Mac app). Not a daemon: answers only the
routes the bot page reads, 404 for everything else. Listens on 127.0.0.1:50999."""
import json, time, datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

def ms(h, m, day=0):
    d = datetime.datetime.now().replace(hour=h, minute=m, second=0, microsecond=0) + datetime.timedelta(days=day)
    return int(d.timestamp() * 1000)

def now(): return int(time.time() * 1000)

def bot(i, name, avatar, status):
    return {"id": i, "name": name, "avatar": avatar, "persona": "p",
            "engine": {"kind": "provider", "providerInstanceId": "claude", "model": "opus"},
            "mode": "auto", "workspace": {"kind": "session"},
            "policy": {"allowedApps": [], "allowedFolders": [], "approvalTimeoutSecs": 1800, "autoResume": True},
            "limits": {"maxTurnSecs": 1800, "maxActionsPerTurn": 300, "maxCostUsdPerDay": 5.0},
            "homeThreadId": "thr_" + i, "status": status, "createdAt": 1, "updatedAt": 1}

def shell():
    return {"environment": {"environment_id": "env_sample", "name": "Sample Mac", "hostname": "sample", "os": "macos",
                            "arch": "arm64", "always_on": True, "protocol_version": 1, "daemon_version": "0.0.0",
                            "idle_rss_kb": 1, "routes": []},
            "projects": [], "active_threads": [], "settled_count": 0, "cursor_seq": 0}

def today():
    n = now(); nxt = n + 12 * 60_000 + 20_000
    return {"botId": "bot_a", "generatedAt": n,
            "proactive": {"enabled": True, "heartbeatMinutes": 30, "quietNow": False, "nextCheckAt": nxt},
            "needsYou": [
                {"kind": "approval", "requestId": "req_1", "threadId": "thr_bot_a", "title": "Reply to Marc?",
                 "detail": "“Thursday 14:00 works, I'll bring the deck.”", "openedAt": ms(9, 14)},
                {"kind": "memory", "id": "sug_1", "text": "Meetings after 10:00", "reason": "", "createdAt": ms(10, 2)},
                {"kind": "loop", "id": "loop_1", "title": "Landlord follow-up", "dueAt": ms(17, 0), "status": "open",
                 "createdAt": ms(8, 0, -5)}],
            "done": [
                {"id": "pro_2", "kind": "proactive", "at": ms(10, 42), "title": "iOS build done, 2 flaky tests",
                 "text": "iOS build done, 2 flaky tests", "inboxId": "i2", "deliveredVia": "imessage"},
                {"id": "pro_1", "kind": "briefing", "at": ms(8, 0), "title": "Morning briefing",
                 "text": "3 meetings · 1 conflict", "inboxId": "i1", "deliveredVia": "app"}],
            "quietChecks": {"count": 6, "since": ms(8, 30)},
            "upcoming": {"nextCheckAt": nxt, "morningBriefingAt": ms(8, 0, 1), "eveningBriefingAt": ms(18, 0),
                         "quietHours": {"enabled": True, "start": "22:00", "end": "08:00"}, "schedules": [],
                         "loops": [{"id": "l2", "title": "Passport", "dueAt": ms(9, 0, 1), "status": "open", "createdAt": 1},
                                   {"id": "l3", "title": "Bank", "dueAt": ms(11, 0, 1), "status": "open", "createdAt": 1}]}}

ROUTES = {
    "/api/shell": shell,
    "/api/bots": lambda: [bot("bot_a", "Assistant perso", "🦉", "idle"), bot("bot_b", "Ops la nuit", "🛠️", "working")],
    "/api/bots/state": lambda: {"stopped": False, "screenHolder": None},
    "/api/bots/bot_a/today": today,
    "/api/bots/bot_a/proactive": lambda: {"enabled": True, "heartbeatMinutes": 30},
    "/api/bots/bot_b/proactive": lambda: {"enabled": True, "heartbeatMinutes": 15},
}

class H(BaseHTTPRequestHandler):
    def do_GET(self):
        path = self.path.split("?")[0]
        f = ROUTES.get(path)
        if f is None:
            self.send_response(404); self.end_headers(); return
        body = json.dumps(f()).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers(); self.wfile.write(body)
    def do_POST(self):
        # Actions (approve, keep, loop done/snooze) succeed without changing the sample.
        if self.path.split("?")[0] in ROUTES: return self.do_GET()
        body = b"{}"
        self.send_response(200); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def log_message(self, fmt, *a):
        print(self.command, self.path.split("?")[0], flush=True)

ThreadingHTTPServer(("127.0.0.1", 50999), H).serve_forever()
