# /// script
# requires-python = ">=3.11"
# ///
"""Measure zdit on real screen output.

Runs `zdit <dir> <file> --measure` several times and joins its timings with
ScreenCaptureKit frame display times from build/frame-observer:

  launch: process fork -> first frame whose centered screen region shows the
          zdit background and text (center observer, started before launch)
  keys:   key posted -> first new window frame after it (window observer)

Usage: uv run tools/measure.py <dir> <repo-relative-file> [runs]
Needs: ./build.sh && ./build.sh observer, an awake
display, and the Screen Recording permission for the calling terminal.
"""

import os
import statistics
import subprocess
import sys
import time
import threading
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BUILD = ROOT / "build"


def start_observer(*args):
    p = subprocess.Popen(
        [str(BUILD / "frame-observer"), *args],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        text=True,
    )
    frames = []
    ready = threading.Event()

    def pump():
        for line in p.stdout:
            parts = line.split()
            if parts[0] == "READY":
                ready.set()
            elif parts[0] == "FRAME":
                frames.append((float(parts[1]), int(parts[2]), int(parts[3]), int(parts[4]), parts[5]))
            elif parts[0] == "ERROR":
                print("observer:", line.strip(), file=sys.stderr)
                ready.set()

    t = threading.Thread(target=pump, daemon=True)
    t.start()
    if not ready.wait(10):
        raise SystemExit("frame-observer did not start (Screen Recording permission?)")
    return p, frames, t


def stop_observer(obs):
    p, _, t = obs
    p.stdin.close()
    p.wait(5)
    t.join(2)


def shows_nav(frame):
    _, n, bg, fg, _ = frame
    return bg > 0.4 * n and fg > 0.002 * n


def run_once(directory, file):
    cmd = [str(BUILD / "zdit"), directory, file, "--measure"]
    center = start_observer("center", "600", "300")
    env = {"ZDIT_KEY_LINES": "1", "ZDIT_WAIT_GO": "1"}
    app = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, env={**os.environ, **env})
    window = None
    keys = []
    launch = None
    report = []
    for line in app.stdout:
        parts = line.split()
        if not parts:
            continue
        if parts[0] == "WINDOW":
            # Wait until the center observer has seen the window, then stop it:
            # two capture streams at once made the system stop one of them.
            deadline = time.monotonic() + 3
            while time.monotonic() < deadline and not any(shows_nav(f) for f in center[1]):
                time.sleep(0.02)
            time.sleep(0.1)
            stop_observer(center)
            window = start_observer("window", parts[1])
            app.stdin.write("GO\n")
            app.stdin.flush()
        elif parts[0] == "KEY":
            keys.append((float(parts[2]), float(parts[3]), float(parts[4])))
        elif parts[0] == "LAUNCH":
            launch = (float(parts[1]), float(parts[2]))
        else:
            report.append(line.rstrip())
    app.wait()
    if window:
        stop_observer(window)
    if center[0].poll() is None:
        stop_observer(center)

    res = {"report": report}
    start, first_submit = launch
    res["launch_submit"] = (first_submit - start) * 1000
    res["launch_glass"] = None
    for f in center[1]:
        t = f[0]
        if t > start and shows_nav(f):
            res["launch_glass"] = (t - start) * 1000
            break

    frames = window[1] if window else []
    submit, glass, presented, gap = [], [], [], []
    for posted, sub, pres in keys:
        if sub > 0:
            submit.append((sub - posted) * 1000)
        if pres > 0:
            presented.append((pres - posted) * 1000)
        before = [f for f in frames if f[0] <= posted]
        prev_hash = before[-1][4] if before else None
        after = next((f for f in frames if f[0] > posted and f[4] != prev_hash), None)
        if after:
            glass.append((after[0] - posted) * 1000)
            if pres > 0:
                gap.append((after[0] - pres) * 1000)
    res.update(submit=submit, glass=glass, presented=presented, gap=gap, keys=len(keys))
    res["window_frames"] = len(frames)
    if os.environ.get("MEASURE_DUMP"):
        with open(os.environ["MEASURE_DUMP"], "w") as f:
            for posted, sub, pres in keys:
                f.write(f"KEY {posted:.6f} {sub:.6f} {pres:.6f}\n")
            for fr in frames:
                f.write(f"FRAME {fr[0]:.6f} {fr[4]}\n")
    res["center_frames"] = len(center[1])
    return res


def fmt(v):
    if not v:
        return "n/a"
    q = sorted(v)
    return f"median {statistics.median(q):6.1f}  p95 {q[min(len(q) - 1, int(len(q) * 0.95))]:6.1f}  max {q[-1]:6.1f} ms (n={len(q)})"


def main():
    if len(sys.argv) < 3:
        raise SystemExit(__doc__)
    directory, file = sys.argv[1], sys.argv[2]
    runs = int(sys.argv[3]) if len(sys.argv) > 3 else 3
    rs = []
    for i in range(runs):
        r = run_once(directory, file)
        rs.append(r)
        lg = f"{r['launch_glass']:.0f}" if r["launch_glass"] else "n/a"
        print(f"run {i + 1}: launch submit {r['launch_submit']:.0f} ms, on screen {lg} ms; "
              f"key->screen {fmt(r['glass'])}; frames center {r['center_frames']} window {r['window_frames']}", flush=True)
    print()
    print("  " + "\n  ".join(l for l in rs[-1]["report"] if l.startswith("zdit ")))
    print(f"  launch -> first text submitted (CPU)       {fmt([r['launch_submit'] for r in rs])}")
    print(f"  launch -> first text on screen (SCK)       {fmt([r['launch_glass'] for r in rs if r['launch_glass']])}")
    print(f"  key -> frame submitted (CPU)               {fmt([x for r in rs for x in r['submit']])}")
    print(f"  key -> new window frame on screen (SCK)    {fmt([x for r in rs for x in r['glass']])}")
    print(f"  key -> presentedTime (Metal)               {fmt([x for r in rs for x in r['presented']])}")
    print(f"  SCK frame time - presentedTime             {fmt([x for r in rs for x in r['gap']])}")


if __name__ == "__main__":
    main()
