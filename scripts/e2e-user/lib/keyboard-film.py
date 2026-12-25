"""How the message field of a page moves with the keyboard, in each frame of a run film (#24, scenario KB3).

    python3 keyboard-film.py FILM --rect X,Y,W,H [--at S] [--from S] [--to S] [--scale 3] [--json OUT]

--rect is the row of buttons of the field at rest (+ and the model), in points; --at is a time at which the page is at rest,
without a keyboard (default: the end of the film). That row is cut from the film and looked for in every frame. A place held for 0.4 s is a stop: the lowest
is the field at rest, the highest is the field on the keyboard. The film has no fixed rate: its own times are used. The recorder sets its clock
back once near the start: the frames before that are moved to end where the next ones start.

Fails (exit 1) when the field, between two stops:
  leap      goes above its place on the keyboard, or under its place at rest, by more than --slack points (default 6)
  back      turns round by more than --slack points
  jump      moves by more than --step points (default 120) in one refresh of 1/60 s
or when the film never shows the field on the keyboard and back. Frames under the keyboard are counted, not judged.
On the way back from a chat the page of the chat becomes smaller first: its field, at the same place, goes up by 4 to 5 pt.
Needs numpy and ffmpeg.
"""
import argparse, importlib.util, json, pathlib, subprocess, sys
import numpy as np

spec = importlib.util.spec_from_file_location("first_line", pathlib.Path(__file__).with_name("first-line.py"))
film = importlib.util.module_from_spec(spec); spec.loader.exec_module(film)


def stops(rows, hold=0.4):
    """Places held for `hold` seconds: (first row, last row, y). The film leaves out frames that do not change."""
    out, i = [], 0
    while i < len(rows):
        j = i
        while j + 1 < len(rows) and abs(rows[j + 1]["y"] - rows[i]["y"]) <= 1: j += 1
        until = rows[j + 1]["t"] if j + 1 < len(rows) else rows[j]["t"] + hold
        if until - rows[i]["t"] >= hold: out.append((i, j, rows[i]["y"]))
        i = j + 1
    return out


def column(path, x, w, scale):
    """Every frame of the film, but only its columns from x to x + w (points), at two pixels per point: a whole film of
    several minutes would take tens of gigabytes."""
    size = json.loads(subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=height", "-of", "json", path], capture_output=True, check=True).stdout)
    h = int(round(size["streams"][0]["height"] * 2 / scale / 2)) * 2
    vf = f"showinfo,crop={int(w * scale)}:ih:{int(x * scale)}:0,scale={int(w * 2)}:{h}:flags=area,format=gray"
    p = subprocess.run(["ffmpeg", "-v", "info", "-nostats", "-i", path, "-an", "-fps_mode", "passthrough", "-vf", vf, "-f", "rawvideo", "-"], capture_output=True, check=True)
    times = [float(l.split("pts_time:")[1].split()[0]) for l in p.stderr.decode().splitlines() if "pts_time:" in l]
    pix = np.frombuffer(p.stdout, np.uint8).reshape(-1, h, int(w * 2))
    return times[:len(pix)], pix


def one_clock(times):
    out = list(times)
    for i in range(len(out) - 1, 0, -1):
        if out[i - 1] > out[i]:
            shift = out[i - 1] - out[i] + 1 / 60
            out[:i] = [t - shift for t in out[:i]]
    return out


def verdict(rows, step, slack):
    held = stops(rows)
    if not held: return ["the field never stands still"], []
    low, high = max(y for *_, y in held), min(y for *_, y in held)
    if low - high < 100: return [f"no stop on the keyboard: the field stays between {high:.0f} and {low:.0f} pt"], []
    bad, trips = [], []
    for (_, a, y0), (b, _, y1) in zip(held, held[1:]):
        if abs(y1 - y0) < 100: continue
        way = rows[a:b + 1]; sign = 1 if y1 > y0 else -1; name = "down" if sign > 0 else "up"
        trips.append((name, way[0]["t"], way[-1]["t"]))
        top, end = min(r["y"] for r in way), max(r["y"] for r in way)
        if top < high - slack: bad.append(f"leap: {high - top:.0f} pt above its place on the keyboard, on the way {name} at {min(way, key=lambda r: r['y'])['t']:.3f} s")
        if end > low + slack: bad.append(f"leap: {end - low:.0f} pt under its place at rest, on the way {name} at {max(way, key=lambda r: r['y'])['t']:.3f} s")
        for p, q in zip(way, way[1:]):
            d, dt = (q["y"] - p["y"]) * sign, max(q["t"] - p["t"], 1 / 60)
            if d < -slack: bad.append(f"back by {-d:.0f} pt on the way {name} at {q['t']:.3f} s")
            elif d > step * dt * 60: bad.append(f"jump of {d:.0f} pt in {dt * 1000:.0f} ms on the way {name} at {q['t']:.3f} s")
    names = [n for n, *_ in trips]
    if "up" not in names or "down" not in names: bad.append(f"the film shows only: {', '.join(names) or 'no movement'}")
    return bad, trips


def main():
    p = argparse.ArgumentParser()
    p.add_argument("film"); p.add_argument("--rect", required=True); p.add_argument("--at", type=float, default=36000)
    p.add_argument("--from", dest="start", type=float, default=0); p.add_argument("--to", dest="end", type=float, default=36000)
    p.add_argument("--scale", type=float, default=3); p.add_argument("--step", type=float, default=120); p.add_argument("--slack", type=float, default=6); p.add_argument("--json")
    a = p.parse_args()
    x, y, w, h = (float(v) for v in a.rect.split(","))
    times, pix = column(a.film, x, w, a.scale)
    times = one_clock(times)
    keep = [i for i, t in enumerate(times) if a.start <= t <= a.end]
    times, pix = [times[i] for i in keep], pix[keep[0]:keep[-1] + 1]
    Y, H = (int(round(v * 2)) for v in (y, h))
    # The last frame at or before --at: a film has no new frame while nothing moves.
    row = pix[max(i for i, t in enumerate(times) if t <= a.at or i == 0)][Y:Y + H].astype(np.float32)
    if row.std() < 4: sys.exit(f"nothing to follow at {a.rect}")
    seen, hidden = [], []
    for t, f in zip(times, pix):
        top, like, _ = film.search(f.astype(np.float32), row, 0)
        (seen if like > 0.9 else hidden).append({"t": round(t, 4), "y": round(top / 2, 1), "like": round(like, 3)})
    bad, trips = verdict(seen, a.step, a.slack)
    for name, t0, t1 in trips:
        way = [r for r in seen if t0 <= r["t"] <= t1]; gone = sum(t0 <= r["t"] <= t1 for r in hidden)
        print(f"{name:4} {t0:8.3f} to {t1:8.3f} s, {gone} frames not seen (under the keyboard): " + " ".join(f"{r['y']:.0f}" for r in way))
    if a.json: json.dump({"film": a.film, "seen": seen, "hidden": hidden, "faults": bad}, open(a.json, "w"), indent=1)
    print("\n".join(bad) if bad else f"PASS: {len(trips)} movements, no leap, no step back, no jump"); sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
