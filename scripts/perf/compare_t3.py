#!/usr/bin/env python3
"""Server-to-server resource bench: fondationd against the T3 Code server, same Mac, same run.

Usage:
    scripts/perf/compare_t3.py [--fondationd PATH] [--idle 60] [--runs 5] [--out results.json]

Both servers start as throwaway processes: a fresh temp data dir, a free loopback port, no
browser, no project. Nothing touches the installed apps' data, their running processes, or the
reserved ports (7433, 3999, 4021, 50338, 3773).

Per server it measures:
  - startup: spawn to first HTTP answer, first run on an empty data dir then warm runs;
  - idle: over --idle seconds, CPU time used, threads, RSS and physical footprint
    (the number Activity Monitor shows), summed over the process tree;
  - latency: p50/p95/p99 of a cheap GET, 1000 sequential requests on a keep-alive connection;
  - disk: binary or bundle size, data dir size after startup.
"""

import argparse
import http.client
import json
import os
import re
import shutil
import signal
import socket
import statistics
import subprocess
import sys
import tempfile
import time

RESERVED_PORTS = {7433, 3999, 4021, 50338, 3773}
T3_APP = "/Applications/T3 Code (Beta).app"
T3_BIN = f"{T3_APP}/Contents/MacOS/T3 Code (Beta)"
T3_SERVER = f"{T3_APP}/Contents/Resources/app.asar/apps/server/dist/bin.mjs"


def free_port():
    while True:
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            port = s.getsockname()[1]
        if port not in RESERVED_PORTS:
            return port


def du(path):
    out = subprocess.run(["du", "-sk", path], capture_output=True, text=True).stdout.split()
    return int(out[0]) * 1024 if out else 0


def tree(pid):
    pids, todo = [], [pid]
    while todo:
        p = todo.pop()
        pids.append(p)
        out = subprocess.run(["pgrep", "-P", str(p)], capture_output=True, text=True).stdout
        todo += [int(x) for x in out.split()]
    return pids


def cpu_seconds(pids):
    total = 0.0
    out = subprocess.run(["ps", "-o", "time=", "-p", ",".join(map(str, pids))], capture_output=True, text=True).stdout
    for line in out.split():
        parts = line.split(":")
        secs = float(parts[-1]) + 60 * int(parts[-2])
        if len(parts) == 3:
            secs += 3600 * int(parts[0])
        total += secs
    return total


def rss_threads(pids):
    rss = threads = 0
    out = subprocess.run(["ps", "-o", "rss=", "-p", ",".join(map(str, pids))], capture_output=True, text=True).stdout
    rss = sum(int(x) for x in out.split()) * 1024
    for p in pids:
        out = subprocess.run(["ps", "-M", "-p", str(p)], capture_output=True, text=True).stdout
        threads += max(0, len(out.strip().splitlines()) - 1)
    return rss, threads


UNITS = {"B": 1, "KB": 1024, "MB": 1024**2, "GB": 1024**3}


def footprint(pids):
    total = 0
    for p in pids:
        out = subprocess.run(["footprint", "-p", str(p)], capture_output=True, text=True).stdout
        m = re.search(r"Footprint:\s*([\d.]+)\s*(B|KB|MB|GB)", out)
        if m:
            total += float(m.group(1)) * UNITS[m.group(2)]
    return int(total)


def wait_ready(port, path, proc, timeout=60):
    t0 = time.perf_counter()
    while time.perf_counter() - t0 < timeout:
        if proc.poll() is not None:
            raise RuntimeError(f"server exited with {proc.returncode}")
        try:
            c = http.client.HTTPConnection("127.0.0.1", port, timeout=1)
            c.request("GET", path)
            c.getresponse().read()
            return time.perf_counter() - t0
        except OSError:
            time.sleep(0.002)
    raise RuntimeError("server not ready")


def latency(port, path, n=1000):
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    xs = []
    for _ in range(n):
        t = time.perf_counter()
        c.request("GET", path)
        r = c.getresponse()
        r.read()
        xs.append((time.perf_counter() - t) * 1000)
    xs.sort()
    return {
        "status": r.status,
        "p50_ms": round(xs[len(xs) // 2], 3),
        "p95_ms": round(xs[int(len(xs) * 0.95)], 3),
        "p99_ms": round(xs[int(len(xs) * 0.99)], 3),
    }


def stop(proc):
    try:
        os.killpg(proc.pid, signal.SIGTERM)
        proc.wait(timeout=10)
    except Exception:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except Exception:
            pass


class Server:
    def __init__(self, name, argv, env, ready_path, size_path):
        self.name, self.argv, self.env, self.ready_path, self.size_path = name, argv, env, ready_path, size_path

    def spawn(self, data_dir, port):
        argv = [a.replace("{data}", data_dir).replace("{port}", str(port)) for a in self.argv]
        env = dict(os.environ, **self.env)
        env["HOME"] = data_dir + "-home"
        os.makedirs(env["HOME"], exist_ok=True)
        return subprocess.Popen(argv, env=env, cwd=env["HOME"], stdout=subprocess.DEVNULL,
                                stderr=subprocess.DEVNULL, start_new_session=True)


def bench(server, runs, idle):
    root = tempfile.mkdtemp(prefix=f"cmp-{server.name}-")
    data = os.path.join(root, "data")
    res = {"name": server.name, "size_bytes": du(server.size_path)}
    starts = []
    for i in range(runs):
        port = free_port()
        proc = server.spawn(data, port)
        try:
            starts.append(round(wait_ready(port, server.ready_path, proc) * 1000, 1))
        finally:
            stop(proc)
        time.sleep(0.5)
    res["startup_ms_first"] = starts[0]
    res["startup_ms_warm_median"] = statistics.median(starts[1:]) if len(starts) > 1 else None
    res["startup_ms_all"] = starts

    port = free_port()
    proc = server.spawn(data, port)
    try:
        wait_ready(port, server.ready_path, proc)
        time.sleep(10)  # let startup work settle (migrations, probes, caches)
        pids = tree(proc.pid)
        res["processes"] = len(pids)
        cpu0 = cpu_seconds(pids)
        time.sleep(idle)
        pids = tree(proc.pid)
        cpu1 = cpu_seconds(pids)
        res["idle_cpu_seconds"] = round(cpu1 - cpu0, 2)
        res["idle_cpu_pct_of_core"] = round(100 * (cpu1 - cpu0) / idle, 2)
        rss, threads = rss_threads(pids)
        res["rss_bytes"] = rss
        res["footprint_bytes"] = footprint(pids)
        res["threads"] = threads
        res["latency"] = latency(port, server.ready_path)
        rss2, _ = rss_threads(tree(proc.pid))
        res["rss_after_1000_req_bytes"] = rss2
        res["data_dir_bytes"] = du(root)
    finally:
        stop(proc)
        shutil.rmtree(root, ignore_errors=True)
    return res


def mb(x):
    return f"{x / 1024 / 1024:.1f} MB"


def main():
    ap = argparse.ArgumentParser()
    here = os.path.dirname(os.path.abspath(__file__))
    ap.add_argument("--fondationd", default=os.path.join(here, "../../target/release/fondationd"))
    ap.add_argument("--idle", type=int, default=60)
    ap.add_argument("--runs", type=int, default=5)
    ap.add_argument("--only", choices=["t3", "fondation"])
    ap.add_argument("--out")
    a = ap.parse_args()

    servers = []
    if a.only in (None, "fondation"):
        servers.append(Server("fondationd", [os.path.abspath(a.fondationd), "up", "--port", "{port}", "--data-dir", "{data}"],
                              {}, "/api/health", os.path.abspath(a.fondationd)))
    if a.only in (None, "t3") and os.path.exists(T3_BIN):
        servers.append(Server("t3-server", [T3_BIN, T3_SERVER, "serve", "--base-dir", "{data}", "--port", "{port}",
                                            "--host", "127.0.0.1", "--no-browser", "--log-level", "warn"],
                              {"ELECTRON_RUN_AS_NODE": "1"}, "/", T3_APP))
    results = [bench(s, a.runs, a.idle) for s in servers]
    for r in results:
        print(f"\n== {r['name']}")
        print(f"  size            {mb(r['size_bytes'])}")
        print(f"  startup first   {r['startup_ms_first']} ms, warm median {r['startup_ms_warm_median']} ms")
        print(f"  processes       {r['processes']}, threads {r['threads']}")
        print(f"  RSS             {mb(r['rss_bytes'])} (after 1000 req {mb(r['rss_after_1000_req_bytes'])})")
        print(f"  footprint       {mb(r['footprint_bytes'])}")
        print(f"  idle CPU        {r['idle_cpu_seconds']} s over {a.idle} s ({r['idle_cpu_pct_of_core']} % of a core)")
        print(f"  GET latency     {r['latency']}")
        print(f"  data dir        {mb(r['data_dir_bytes'])}")
    if a.out:
        with open(a.out, "w") as f:
            json.dump(results, f, indent=2)


if __name__ == "__main__":
    sys.exit(main())
