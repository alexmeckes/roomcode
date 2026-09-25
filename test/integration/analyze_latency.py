#!/usr/bin/env python3
"""Latency probe analyzer (test/integration/scenario_latency.sh, sample/harness/latency_probe.gd).

Usage: analyze_latency.py [--check] [--tick=60] [--lag=40] [--json=out.json] [--label=NAME] RUN_DIR [RUN_DIR ...]

Each RUN_DIR holds host.jsonl, driver.jsonl and observer.jsonl. Several dirs are pooled: medians and
percentiles over every sample of every run, underruns and agreement over every drawn frame.

Reported (ms unless noted):
  i2m        the driver's flip -> the driver's drawn prop turns (the round trip through the host)
  remote     the driver's flip -> the observer's drawn prop turns
  p2p        the driver's flip -> the observer's drawn copy of the driver's player turns
  upload     flip -> the host receives the request
  host       request received -> the first snapshot carrying the new motion goes out (host share)
  step       the physics frame that applied the request -> that snapshot goes out (step to send)
  down       that snapshot goes out -> the driver's drawn prop turns (download and render)
  under      % of the clients' drawn frames of the prop not interpolating (extrapolating or holding)
  agree      % of those frames within 5 cm of the host's carried pose at the same render tick
  age        how far the drawn prop is behind the host's newest snapshot: the host's tick at the
             frame's time minus the render tick, in ms (one-way delay plus render delay)
  delay      the render delay the clients report (ticks)
  back/min   how often a client's render tick stepped back (the drawn prop jumped back in time),
             per client-minute of drawn frames
Flip 1 (the prop starting from rest) is left out, and a turn counts for a flip only within 1 s of it.
With --check the last line is PASS or FAIL: enough samples, i2m at least the round trip and at most
350 ms more, the host's share seen for most flips, under 5 % underruns, at least 90 % agreement.
Rows with "pos" are samples (host rows "k": "host", client rows "k": "draw"); rows with "event" are
events (Roomcode invariant 9).
"""
import bisect
import json
import math
import os
import sys

AGREE_M = 0.05
MATCH_S = 1.0


def load(path):
    rows, events = [], []
    if not os.path.exists(path):
        return rows, events
    with open(path) as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            try:
                d = json.loads(line)
            except ValueError:
                continue
            if "event" in d:
                events.append(d)
            elif "pos" in d:
                rows.append(d)
    return rows, events


def pct(values, p):
    if not values:
        return float("nan")
    s = sorted(values)
    k = max(0, min(len(s) - 1, int(math.ceil(p / 100.0 * len(s))) - 1))
    return s[k]


def median(values):
    if not values:
        return float("nan")
    s = sorted(values)
    n = len(s)
    return s[n // 2] if n % 2 else 0.5 * (s[n // 2 - 1] + s[n // 2])


def dist(a, b):
    return math.sqrt(sum((x - y) ** 2 for x, y in zip(a, b)))


def match_turns(flips, turns, what):
    """flip seq -> (us of the first turn of `what` in the flip's direction within MATCH_S)."""
    ts = sorted((e["us"], e["dir"]) for e in turns if e.get("what") == what)
    out = {}
    for f in flips:
        u0 = f["us"]
        j = bisect.bisect_right(ts, (u0, 99))
        while j < len(ts) and ts[j][0] <= u0 + MATCH_S * 1e6:
            if ts[j][1] == f["dir"]:
                out[f["seq"]] = ts[j][0]
                break
            j += 1
    return out


class Truth:
    """The host's carried poses by tick, and its tick against the system clock."""

    def __init__(self, host_rows):
        self.by_tick = {r["tick"]: r["pos"] for r in host_rows}
        pairs = sorted((r["us"], r["tick"]) for r in host_rows)
        self.us = [p[0] for p in pairs]
        self.ticks = [p[1] for p in pairs]

    def pos_at(self, rt):
        a = math.floor(rt)
        b = a + 1
        if a not in self.by_tick or b not in self.by_tick:
            return None
        f = rt - a
        pa, pb = self.by_tick[a], self.by_tick[b]
        return [x + (y - x) * f for x, y in zip(pa, pb)]

    def tick_at(self, us):
        j = bisect.bisect_left(self.us, us)
        if j <= 0 or j >= len(self.us):
            return None
        u0, u1 = self.us[j - 1], self.us[j]
        if u1 - u0 > 200000:   # a gap in the host's rows
            return None
        t0, t1 = self.ticks[j - 1], self.ticks[j]
        return t0 + (t1 - t0) * (us - u0) / float(u1 - u0) if u1 > u0 else t0


def analyze_run(d, tick_rate):
    host_rows, host_ev = load(os.path.join(d, "host.jsonl"))
    drv_rows, drv_ev = load(os.path.join(d, "driver.jsonl"))
    obs_rows, obs_ev = load(os.path.join(d, "observer.jsonl"))
    flips = sorted((e for e in drv_ev if e.get("event") == "flip"), key=lambda e: e["seq"])
    flips = [f for f in flips if f["seq"] >= 2]
    res = {"dir": d, "flips": len(flips)}
    if not flips:
        return res
    own = match_turns(flips, [e for e in drv_ev if e.get("event") == "turn"], "prop")
    rem = match_turns(flips, [e for e in obs_ev if e.get("event") == "turn"], "prop")
    p2p = match_turns(flips, [e for e in obs_ev if e.get("event") == "turn"], "player")
    hin = {e["seq"]: e["us"] for e in host_ev if e.get("event") == "host_input"}
    happ = {e["seq"]: e["us"] for e in host_ev if e.get("event") == "host_apply"}
    hsent = {e["seq"]: e["us"] for e in host_ev if e.get("event") == "host_sent"}
    ms = lambda a, b: (a - b) / 1000.0
    res["i2m"] = [ms(own[f["seq"]], f["us"]) for f in flips if f["seq"] in own]
    res["remote"] = [ms(rem[f["seq"]], f["us"]) for f in flips if f["seq"] in rem]
    res["p2p"] = [ms(p2p[f["seq"]], f["us"]) for f in flips if f["seq"] in p2p]
    res["upload"], res["host"], res["step"], res["down"] = [], [], [], []
    for f in flips:
        s = f["seq"]
        if s in hin:
            res["upload"].append(ms(hin[s], f["us"]))
        if s in hin and s in hsent:
            res["host"].append(ms(hsent[s], hin[s]))
        if s in happ and s in hsent:
            res["step"].append(ms(hsent[s], happ[s]))
        if s in hsent and s in own:
            res["down"].append(ms(own[s], hsent[s]))
    res["host_seen"] = sum(1 for f in flips if f["seq"] in hin)
    res["host_sent"] = sum(1 for f in flips if f["seq"] in hin and f["seq"] in hsent)
    # Frames: from the first counted flip to half a second after the last.
    lo, hi = flips[0]["us"], flips[-1]["us"] + 500000
    truth = Truth(host_rows)
    frames = under = agree_n = agree_ok = back = 0
    errs, ages, delays = [], [], []
    span_s = 0.0
    for rows in (drv_rows, obs_rows):
        prev = None
        first = last = None
        for r in rows:
            if r.get("k") != "draw" or not (lo <= r["us"] <= hi):
                continue
            if prev is not None and r["rt"] < prev - 1e-6:
                back += 1
            prev = r["rt"]
            first = r["us"] if first is None else first
            last = r["us"]
        if first is not None:
            span_s += (last - first) / 1e6
    for r in drv_rows + obs_rows:
        if r.get("k") != "draw" or not (lo <= r["us"] <= hi):
            continue
        frames += 1
        if r.get("mode") != "interp":
            under += 1
        hp = truth.pos_at(r["rt"])
        if hp is not None:
            e = dist(hp, r["pos"])
            errs.append(e)
            agree_n += 1
            if e <= AGREE_M:
                agree_ok += 1
        ht = truth.tick_at(r["us"])
        if ht is not None:
            ages.append((ht - r["rt"]) * 1000.0 / tick_rate)
        if "d" in r:
            delays.append(r["d"])
    res.update({"frames": frames, "under": under, "agree_n": agree_n, "agree_ok": agree_ok,
                "errs": errs, "ages": ages, "delays": delays, "back": back, "span_s": span_s})
    return res


def pooled(runs):
    keys = ["i2m", "remote", "p2p", "upload", "host", "step", "down", "errs", "ages", "delays"]
    out = {k: [] for k in keys}
    counts = ["flips", "frames", "under", "agree_n", "agree_ok", "host_seen", "host_sent", "back", "span_s"]
    for k in counts:
        out[k] = 0
    for r in runs:
        for k in keys:
            out[k] += r.get(k, [])
        for k in counts:
            out[k] += r.get(k, 0)
    return out


def summary(r):
    s = {}
    for k in ["i2m", "remote", "p2p"]:
        s[k] = {"n": len(r[k]), "median": median(r[k]), "p95": pct(r[k], 95)}
    for k in ["upload", "host", "step", "down"]:
        s[k] = {"n": len(r[k]), "median": median(r[k]), "p95": pct(r[k], 95)}
    s["underrun_pct"] = 100.0 * r["under"] / r["frames"] if r["frames"] else float("nan")
    s["agree_pct"] = 100.0 * r["agree_ok"] / r["agree_n"] if r["agree_n"] else float("nan")
    s["err_p99_cm"] = pct(r["errs"], 99) * 100.0 if r["errs"] else float("nan")
    s["age_ms"] = median(r["ages"])
    s["delay_ticks"] = sum(r["delays"]) / len(r["delays"]) if r["delays"] else float("nan")
    s["back_per_min"] = r["back"] * 60.0 / r["span_s"] if r["span_s"] > 0 else float("nan")
    s["frames"] = r["frames"]
    s["flips"] = r["flips"]
    s["host_seen"] = r["host_seen"]
    s["host_sent"] = r["host_sent"]
    return s


def f0(v):
    return "  n/a" if v != v else f"{v:5.0f}"


def f1(v):
    return " n/a" if v != v else f"{v:4.1f}"


def line(name, s):
    return (f"{name:<28} {f0(s['i2m']['median'])}/{f0(s['i2m']['p95']).strip():>3} ({s['i2m']['n']:3d})"
            f" {f0(s['remote']['median'])}/{f0(s['remote']['p95']).strip():>3}"
            f" {f0(s['p2p']['median'])}/{f0(s['p2p']['p95']).strip():>3} ({s['p2p']['n']:3d}) |"
            f" {f1(s['upload']['median'])} {f1(s['host']['median'])} {f1(s['step']['median'])} {f1(s['down']['median'])} |"
            f" {s['underrun_pct']:5.2f}% {s['agree_pct']:5.1f}% {f0(s['age_ms'])} {s['delay_ticks']:4.2f} {s['back_per_min']:5.1f}")


def main(argv):
    check = "--check" in argv
    tick = 60
    lag = 40.0
    jpath = ""
    label = ""
    dirs = []
    for a in argv:
        if a.startswith("--tick="):
            tick = int(a.split("=", 1)[1])
        elif a.startswith("--lag="):
            lag = float(a.split("=", 1)[1])
        elif a.startswith("--json="):
            jpath = a.split("=", 1)[1]
        elif a.startswith("--label="):
            label = a.split("=", 1)[1]
        elif not a.startswith("--"):
            dirs.append(a)
    if not dirs:
        print(__doc__)
        return 2
    runs = [analyze_run(d, tick) for d in dirs]
    print(f"{'run':<28} {'i2m med/p95 (n)':>17} {'remote':>9} {'p2p med/p95 (n)':>15} |"
          f" {'up':>4} {'host':>4} {'step':>4} {'down':>4} | {'under':>6} {'agree':>6} {'age':>5} {'delay':>5} {'back':>5}")
    sums = []
    for r in runs:
        if r.get("flips", 0) == 0:
            print(f"{r['dir']:<28} no flips logged")
            continue
        s = summary(r)
        sums.append(s)
        print(line(os.path.basename(os.path.normpath(r["dir"])) or r["dir"], s))
    p = summary(pooled([r for r in runs if r.get("flips", 0)])) if sums else None
    if p and len(runs) > 1:
        print(line(f"pooled ({len(sums)} runs)" + (f" {label}" if label else ""), p))
    if jpath and p:
        with open(jpath, "w") as f:
            json.dump({"label": label, "tick": tick, "lag": lag, "runs": sums, "pooled": p}, f, indent=1)
    if not check:
        return 0
    if not p:
        print("FAIL: no flips logged")
        return 1
    fails = []
    if p["i2m"]["n"] < 8:
        fails.append(f"too few i2m samples ({p['i2m']['n']})")
    elif not (2 * lag <= p["i2m"]["median"] <= 2 * lag + 350):
        fails.append(f"i2m median {p['i2m']['median']:.0f} ms outside [{2 * lag:.0f}, {2 * lag + 350:.0f}]")
    if p["p2p"]["n"] < 8:
        fails.append(f"too few p2p samples ({p['p2p']['n']})")
    if p["host_seen"] == 0 or p["host_sent"] < 0.8 * p["host_seen"]:
        fails.append(f"host share seen for {p['host_sent']} of {p['host_seen']} requests")
    if not p["underrun_pct"] < 5.0:
        fails.append(f"underruns {p['underrun_pct']:.2f}% >= 5%")
    if not p["agree_pct"] >= 90.0:
        fails.append(f"agreement {p['agree_pct']:.1f}% < 90%")
    if fails:
        print("FAIL: " + "; ".join(fails))
        return 1
    print("PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
