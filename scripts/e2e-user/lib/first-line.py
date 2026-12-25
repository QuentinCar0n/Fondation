"""Where the first line of a message is in each frame of a run film (#26, scenarios FM1 and FM2).

    python3 first-line.py FILM --from S --to S --rect X,Y,W,H [--scale 3] [--fade] [--json OUT] [--strip OUT.png]

--rect is the text of the message at rest, in points, as the `place` step of the scenario gives it. The text is
cut from the last frame of the window and looked for in every frame, at any y and up to 16 pt left or right (the page
grows while it opens), whatever its opacity. The film has no fixed rate: its own times are used. A recorder on a busy
Mac leaves frames out, so a hole while the message moves is said, and nothing is proven then. Needs numpy and ffmpeg.

Fails (exit 1) when, after the first frame that shows the message:
  blank     a frame does not show it
  back      it goes back by more than 1 pt, or passes its place by more than 1 pt
  jump      it moves by more than --step points (default 90) in one refresh of 1/60 s, at any time
  late move it moves after it came to rest
  hole      the film has no frame for more than 50 ms while the message moves
With --fade (Reduce Motion): it must never move, and it must be seen half visible at least once.
"""
import argparse, json, subprocess, sys
import numpy as np


def frames(film, start, end, scale):
    def run(*a): return subprocess.run(a, capture_output=True, check=True).stdout
    size = json.loads(run("ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height", "-of", "json", film))["streams"][0]
    # One pixel per point is enough to see 1 pt; two keep the text sharp.
    w, h = (int(round(size[k] * 2 / scale / 2)) * 2 for k in ("width", "height"))
    vf = f"trim={start}:{end},showinfo,scale={w}:{h}:flags=area,format=gray"
    p = subprocess.run(["ffmpeg", "-v", "info", "-nostats", "-i", film, "-an", "-fps_mode", "passthrough", "-vf", vf, "-f", "rawvideo", "-"], capture_output=True, check=True)
    times = [float(l.split("pts_time:")[1].split()[0]) for l in p.stderr.decode().splitlines() if "pts_time:" in l]
    pix = np.frombuffer(p.stdout, np.uint8).reshape(-1, h, w).astype(np.float32)
    return times[:len(pix)], pix


def search(frame, text, x):
    """The best y of `text` in the column at `x`: its place, how alike (0 to 1) and how opaque (0 to 1) it is."""
    h, w = text.shape
    strip = frame[:, x:x + w]
    t = text - text.mean()
    n = 1 << int(np.ceil(np.log2(strip.shape[0] + h)))
    dot = np.fft.irfft((np.fft.rfft(strip, n, axis=0) * np.conj(np.fft.rfft(t, n, axis=0))).sum(axis=1), n)[:strip.shape[0] - h + 1]
    c1, c2 = (np.concatenate([[0], np.cumsum((strip ** p).sum(axis=1, dtype=np.float64))]) for p in (1, 2))
    var = np.maximum((c2[h:] - c2[:-h]) - (c1[h:] - c1[:-h]) ** 2 / (h * w), 0)
    tt = float((t ** 2).sum())
    like = dot / np.sqrt(var * tt + 1e-3)
    like[var < tt * 0.0004] = 0  # an even background
    y = int(like.argmax())
    part = 0.0
    if 0 < y < len(like) - 1:  # between two rows
        a, b, c = like[y - 1:y + 2]
        part = float((a - c) / (2 * (a - 2 * b + c))) if a - 2 * b + c < 0 else 0.0
    return y + part, float(like[y]), float(dot[y] / tt)


def verdict(rows, rest, step, fade):
    seen = [i for i, r in enumerate(rows) if r["seen"]]
    if not seen: return ["the message is in no frame"]
    bad, shown = [], rows[seen[0]:]
    for r in shown:
        if not r["seen"]: bad.append(f"blank at {r['t']:.3f} s")
    at = [r for r in shown if r["seen"]]
    settled = False
    for a, b in zip(at, at[1:]):
        d, dt = b["y"] - a["y"], max(b["t"] - a["t"], 1 / 60)
        if fade:
            if abs(d) > 1: bad.append(f"moves by {d:.1f} pt at {b['t']:.3f} s under Reduce Motion")
            continue
        if settled and abs(d) > 1: bad.append(f"late move of {d:.1f} pt at {b['t']:.3f} s")
        elif d > 1: bad.append(f"back by {d:.1f} pt at {b['t']:.3f} s")
        elif b["y"] < rest - 1: bad.append(f"{rest - b['y']:.1f} pt past its place at {b['t']:.3f} s")
        elif abs(d) > 1 and dt > 0.05: bad.append(f"hole of {dt * 1000:.0f} ms before {b['t']:.3f} s, {-d:.1f} pt further: not measured")
        elif -d > step * dt * 60: bad.append(f"jump of {-d:.1f} pt in {dt * 1000:.0f} ms at {b['t']:.3f} s")
        settled = settled or abs(b["y"] - rest) <= 0.5
    if fade and abs(at[0]["y"] - rest) > 1: bad.append(f"first seen {at[0]['y'] - rest:.1f} pt from its place under Reduce Motion")
    if fade and not any(0.1 < r["opacity"] < 0.9 for r in at): bad.append("no frame shows it half visible: a cut, not a fade")
    if not fade and at[0]["y"] - rest < 20: bad.append("first seen at its place: no movement from the composer")
    return bad


def main():
    p = argparse.ArgumentParser()
    p.add_argument("film"); p.add_argument("--from", dest="start", type=float, required=True); p.add_argument("--to", dest="end", type=float, required=True)
    p.add_argument("--rect", required=True); p.add_argument("--scale", type=float, default=3); p.add_argument("--step", type=float, default=90)
    p.add_argument("--fade", action="store_true"); p.add_argument("--json"); p.add_argument("--strip")
    a = p.parse_args()
    x, y, w, h = (float(v) for v in a.rect.split(","))
    times, pix = frames(a.film, a.start, a.end, a.scale)
    X, Y, W, H = (int(round(v * 2)) for v in (x, y, w, h))
    text = pix[-1][Y:Y + H, X:X + W]
    if text.std() < 8: sys.exit(f"no text at {a.rect} in the last frame of the window")
    rows = []
    for t, f in zip(times, pix):
        top, like, opacity = search(f, text, X)
        if like < 0.95:
            near = [search(f, text, X + s) for s in range(-32, 33, 2) if 0 <= X + s <= f.shape[1] - W]
            top, like, opacity = max(near, key=lambda n: n[1])
        rows.append({"t": round(t, 4), "y": round(top / 2, 2), "like": round(like, 3), "opacity": round(opacity, 2), "seen": like > 0.7 and opacity > 0.05})
    bad = verdict(rows, y, a.step, a.fade)
    first = next((i for i, r in enumerate(rows) if r["seen"]), 0)
    for r in rows[max(0, first - 3):]: print(f"{r['t']:9.3f} s  y {r['y']:7.1f} pt  alike {r['like']:.2f}  opacity {r['opacity']:.2f}  {'' if r['seen'] else 'not seen'}")
    if a.json: json.dump({"film": a.film, "rect": [x, y, w, h], "fade": a.fade, "frames": rows, "faults": bad}, open(a.json, "w"), indent=1)
    if a.strip:
        end = next((i for i, r in enumerate(rows) if i > first and r["seen"] and abs(r["y"] - y) <= 0.5), len(rows) - 1)
        pick = np.unique(np.linspace(max(0, first - 2), min(len(rows) - 1, end + 2), 12).astype(int))
        img = np.concatenate([pix[i][::2, ::2] for i in pick], axis=1).astype(np.uint8)
        subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "gray", "-s", f"{img.shape[1]}x{img.shape[0]}", "-i", "-", "-frames:v", "1", a.strip], input=img.tobytes(), check=True)
    print("\n".join(bad) if bad else "PASS: no blank frame, no jump"); sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
