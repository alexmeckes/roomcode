#!/usr/bin/env python3
"""Checks the bodies scenario. Usage: compare_bodies.py host.jsonl a.jsonl b.jsonl [--check]
Agreement: every frame a client draws a NetBody, it must stand where the host's body was at the
client's drawn tick (host truth interpolated between the two ticks around it): 99% of frames within
2 cm (the wire rounds positions to 1 cm per axis). Late join: B's first drawn frame of every body
within 2 cm of a state the host had within a few ticks of it. Bandwidth per guest: A's download
(median of its per-second samples once B is in) must stay under what the snapshots can carry,
tick_rate x (7 + bodies x (4 + bytes per entry)), plus 1 kB/s for pings, pongs and the rest.
Prints bytes per body entry (host), per guest (A, B) and A's download per body entry sent."""
import json, math, statistics, sys

def load(path):
    rows, events = [], []
    for line in open(path):
        line = line.strip()
        if line:
            d = json.loads(line)
            (events if "event" in d else rows).append(d)
    return rows, events

def dist(a, b):
    return math.sqrt(sum((x - y) ** 2 for x, y in zip(a, b)))

args = [a for a in sys.argv[1:] if not a.startswith("--")]
check = "--check" in sys.argv
host_rows, host_ev = load(args[0])
truth = {}   # id -> {tick: pos}
for r in host_rows:
    if "pos" in r:
        truth.setdefault(r["id"], {})[r["tick"]] = r["pos"]
fail = []

def agreement(name, rows):
    errs, modes = [], {}
    for r in rows:
        if "pos" not in r or "rt" not in r:
            continue
        tr = truth.get(r["id"], {})
        t0 = math.floor(r["rt"])
        if t0 not in tr or t0 + 1 not in tr:
            continue
        f = r["rt"] - t0
        want = [a + (b - a) * f for a, b in zip(tr[t0], tr[t0 + 1])]
        e = dist(r["pos"], want)
        errs.append(e)
        modes[r["m"]] = modes.get(r["m"], 0) + 1
    if not errs:
        fail.append(f"{name}: no frame could be compared")
        return
    errs.sort()
    within = sum(1 for e in errs if e <= 0.02) / len(errs)
    p99 = errs[int(0.99 * (len(errs) - 1))]
    print(f"{name}: {len(errs)} body-frames, {within * 100:.2f}% within 2 cm, p99 {p99 * 100:.2f} cm, worst {errs[-1] * 100:.1f} cm, modes {modes}")
    if within < 0.99:
        fail.append(f"{name}: only {within * 100:.2f}% of drawn frames within 2 cm of the host at the drawn tick")

def bandwidth(name, events, after_peers=0):
    bw = [e for e in events if e.get("event") == "bw" and e.get("peers", 0) >= after_peers]
    bw = bw[1:]   # the first second is joining
    if not bw:
        return 0.0, 0.0
    return statistics.median(e["in_bps"] for e in bw), statistics.median(e["out_bps"] for e in bw)

a_rows, a_ev = load(args[1])
b_rows, b_ev = load(args[2])
agreement("A", a_rows)
agreement("B (late)", b_rows)
# B's first frame of each body must show a state the host really had around that time (before the
# render clock has a snapshot, a proxy holds its first state, which is newer than the drawn tick).
b_first = {}
for r in b_rows:
    if "rt" in r and r["id"] not in b_first and r["id"] in truth:
        t0 = math.floor(r["rt"])
        near = [dist(r["pos"], truth[r["id"]][k]) for k in range(t0 - 2, t0 + 9) if k in truth[r["id"]]]
        if near:
            b_first[r["id"]] = min(near)
late_bad = {i: e for i, e in b_first.items() if e > 0.02}
print(f"B's first drawn frame per body, distance to the host's nearest state within [-2, +8] ticks: worst {max(b_first.values(), default=-1) * 100:.2f} cm over {len(b_first)} bodies")
if len(b_first) < len(truth):
    fail.append(f"B drew {len(b_first)} of {len(truth)} bodies")
if late_bad:
    fail.append(f"late join: first drawn frames off by {late_bad} m")

ent = [e for e in host_ev if e.get("event") == "entries"]
if not ent:
    fail.append("host logged no entry sizes")
else:
    e = ent[-1]
    per_entry = e["bytes"] / max(e["entries"], 1)
    bodies = max([b.get("bodies", 0) for b in host_ev if b.get("event") == "bw"] + [e["bodies"]])
    budget = e["tick_rate"] * (7 + bodies * (4 + per_entry)) + 1000
    a_in, a_out = bandwidth("A", a_ev, 3)
    b_in, b_out = bandwidth("B", b_ev, 3)
    print(f"bytes: state {e['state_size']} B, {per_entry:.2f} B per body entry (+4 header), {e['entries']} entries, up to {bodies} bodies")
    hb = [b for b in host_ev if b.get("event") == "bw" and b.get("peers", 0) >= 3][1:]
    eps = statistics.median(b["entries_per_s"] for b in hb) if hb else 0
    print(f"per guest with 3 peers in: A down {a_in:.0f} B/s up {a_out:.0f} B/s; B down {b_in:.0f} B/s up {b_out:.0f} B/s (budget {budget:.0f} B/s)")
    if eps > 0:
        print(f"  host sent {eps:.0f} body entries/s: {a_in / eps:.1f} B of A's download per body entry, everything included")
    if a_in <= 0 or a_in > budget:
        fail.append(f"A's download {a_in:.0f} B/s is outside (0, {budget:.0f}]")
if fail:
    print("FAIL:\n  " + "\n  ".join(fail))
    sys.exit(1 if check else 0)
print("PASS")
