#!/usr/bin/env python3
"""Compares bot logs. Usage: compare_logs.py MODE host.jsonl client.jsonl
MODE grab_throw: the client grabbed, threw; final positions agree; both at rest.
MODE contest:    first grab denied, second grab succeeded, throw, final positions agree, host at rest.
MODE quick:      compare_logs.py quick A.jsonl B.jsonl C.jsonl D.jsonl E.jsonl (scenario_quick.sh): the five players'
                 tables, moves and the frozen host, from their "table", "session_ended" and "host_silent" events."""
import json, sys, math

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

def check_quick(paths):
    """A hosts t1; B and C land in it; D (t2) finds nothing and hosts its own; A exits and B hosts a new table
    that C follows; B freezes, C hears the silence, and E is not seated at the frozen table."""
    ev = {n: load(p)[1] for n, p in zip("ABCDE", paths)}
    fail = []
    def tables(n):
        return [e for e in ev[n] if e["event"] == "table"]
    def ended(n):
        return [e["reason"] for e in ev[n] if e["event"] == "session_ended"]
    def table(n, i, host, via):
        t = tables(n)
        if len(t) <= i:
            fail.append(f"{n} has {len(t)} tables, expected a table number {i + 1}")
            return {"code": f"?{n}{i}"}
        if t[i]["host"] != host or t[i]["via"] != via or not t[i]["listed"]:
            fail.append(f"{n}'s table {i + 1} should be {'hosted' if host else 'joined'} via {via} and listed: {t[i]}")
        return t[i]
    ca = table("A", 0, True, "public")["code"]
    for n in "BC":
        t = table(n, 0, False, "quick")
        if t["code"] != ca: fail.append(f"{n} landed in {t['code']}, not A's table {ca}")
    if ended("D")[:1] != ["no_public_room"]: fail.append(f"D's search in t2 should end no_public_room, got {ended('D')[:1]}")
    cd = table("D", 0, True, "quick_none")["code"]
    if cd == ca: fail.append("D hosted A's code")
    for n in "BC":
        if "host_left" not in ended(n): fail.append(f"{n} never saw A's table close (session_ended host_left): {ended(n)}")
    cb = table("B", 1, True, "regroup_host")["code"]
    if cb == ca: fail.append("B's new table has A's code")
    c2 = table("C", 1, False, "regroup_follow")
    if c2["code"] != cb: fail.append(f"C followed to {c2['code']}, not B's new table {cb}")
    if not any(e["event"] == "freeze" for e in ev["B"]): fail.append("B never froze")
    follow_at = next((k for k, e in enumerate(ev["C"]) if e["event"] == "table" and e["via"] == "regroup_follow"), len(ev["C"]))
    silent = max([e["s"] for e in ev["C"][follow_at:] if e["event"] == "host_silent"] or [0.0])
    if silent <= 3.0: fail.append(f"C's host_silent_s should pass 3 during B's freeze, peaked at {silent}")
    if ended("E")[:1] != ["no_public_room"]: fail.append(f"E's search in t1 should end no_public_room (the frozen table is refused), got {ended('E')[:1]}")
    if any(t["code"] == cb for t in tables("E")): fail.append(f"E was seated at the frozen table {cb}")
    ce = table("E", 0, True, "quick_none")["code"]
    print(f"A hosted {ca}; B and C joined it; D found no table in t2 and hosted {cd}; A exited, B hosted {cb} and C followed;")
    print(f"B froze, C's host_silent_s peaked at {silent} s; E was refused {cb} and hosted {ce}")
    if fail:
        print("FAIL:\n  " + "\n  ".join(fail)); sys.exit(1)
    print("PASS"); sys.exit(0)

mode = sys.argv[1]
if mode == "quick":
    check_quick(sys.argv[2:])
host_rows, host_ev = load(sys.argv[2])
cli_rows, cli_ev = load(sys.argv[3])
fail = []
if not host_rows or not cli_rows:
    print("FAIL: empty logs"); sys.exit(1)

if mode == "hazard":
    ev = {e["event"] for e in cli_ev}
    for need in ["grabbed", "thrown_into_pit", "prop_home", "fell", "respawned_from_fall", "died", "spectating", "respawned"]:
        if need not in ev: fail.append(f"client never logged {need}")
    spect = [e for e in cli_ev if e.get("event") == "spectating"]
    if spect and spect[0].get("target") != 1: fail.append(f"spectator should follow the host (peer 1), got {spect[0].get('target')}")
    h0 = host_rows[0]["pos"]; hN = host_rows[-1]["pos"]; cN = cli_rows[-1]["pos"]
    print(f"prop: host start {h0} end {hN} (state {host_rows[-1]['state']}); client end {cN} (state {cli_rows[-1]['state']})")
    if dist(h0, hN) > 0.35: fail.append(f"prop did not return home on the host ({dist(h0, hN):.2f} m away)")
    if dist(hN, cN) > 0.05: fail.append(f"host/client prop disagree by {dist(hN, cN):.3f} m")
    if host_rows[-1]["state"] != 0 or cli_rows[-1]["state"] != 0: fail.append("prop not AT_REST at the end")
    left_world = any(r["pos"][1] < -5 for r in host_rows)
    if not left_world: fail.append("host never saw the prop below the floor (was it thrown into the pit?)")
    remote = [r["remote"] for r in host_rows if r.get("remote")]
    if not remote: fail.append("host never saw the remote player")
    else:
        anims = {r[2] for r in remote}
        if "walk" not in anims: fail.append(f"host never saw the remote player walking (anims {anims})")
        if not any(not r[1] for r in remote): fail.append("host never saw the remote player dead")
        if not remote[-1][1]: fail.append("remote player still dead at the end")
    trig = [e for e in host_ev if e.get("event") == "remote_trigger"]
    if not any(e.get("name") == "throw" for e in trig): fail.append("host never received the throw one-shot")
    print(f"host saw remote anims {sorted({r[2] for r in remote})}, dead samples {sum(1 for r in remote if not r[1])}, triggers {[e['name'] for e in trig]}")
    if fail:
        print("FAIL:\n  " + "\n  ".join(fail)); sys.exit(1)
    print("PASS"); sys.exit(0)

thrown = [e for e in cli_ev if e.get("event") == "thrown"]
if not thrown: fail.append("client never threw the prop")
if mode == "grab_throw":
    if not any(e.get("event") == "grabbed" for e in cli_ev): fail.append("client never grabbed")
elif mode == "contest":
    r1 = [e for e in cli_ev if e.get("event") == "grab_result" and e.get("n") == 1]
    r2 = [e for e in cli_ev if e.get("event") == "grab_result" and e.get("n") == 2]
    if not r1 or r1[0]["held"]: fail.append(f"first grab should have been denied: {r1}")
    if not r2 or not r2[0]["held"]: fail.append(f"second grab should have succeeded: {r2}")

h0 = host_rows[0]["pos"]; hN = host_rows[-1]["pos"]; cN = cli_rows[-1]["pos"]
moved = dist(h0, hN); final_err = dist(hN, cN)
print(f"prop moved {moved:.2f} m on host; final host/client error {final_err:.3f} m; host state {host_rows[-1]['state']} client state {cli_rows[-1]['state']}")
if moved < 1.0: fail.append(f"prop barely moved on host ({moved:.2f} m)")
if final_err > 0.05: fail.append(f"final divergence {final_err:.3f} m > 0.05")
if host_rows[-1]["state"] != 0: fail.append(f"host prop not AT_REST at end (state {host_rows[-1]['state']})")
if cli_rows[-1]["state"] != 0: fail.append(f"client prop not AT_REST at end (state {cli_rows[-1]['state']})")

def nearest(rows, t):
    return min(rows, key=lambda h: abs(h["t"] - t))

# Host clock = client clock + base. Derive base from the client's throw vs the host's HELD->free transition.
base = 0.0
rel = [i for i in range(1, len(host_rows)) if host_rows[i - 1]["state"] == 2 and host_rows[i]["state"] != 2]
if thrown and rel:
    base = host_rows[rel[-1]]["t"] - thrown[-1]["t"]
t_end = cli_rows[-1]["t"]
tail = [r for r in cli_rows if r["t"] >= t_end - 1.0]
worst_tail = max(dist(nearest(host_rows, r["t"] + base)["pos"], r["pos"]) for r in tail)
print(f"worst divergence over last 1 s (clock base {base:.2f} s): {worst_tail:.3f} m")
# The host may nudge a handed-back prop a few cm while it settles; the final rest must still agree.
if worst_tail > 0.10: fail.append(f"tail divergence {worst_tail:.3f} m > 0.10")

def interp_pos(rows, t):
    if t <= rows[0]["t"]: return rows[0]["pos"]
    if t >= rows[-1]["t"]: return rows[-1]["pos"]
    for i in range(len(rows) - 1):
        a, b = rows[i], rows[i + 1]
        if a["t"] <= t <= b["t"]:
            f = 0.0 if b["t"] == a["t"] else (t - a["t"]) / (b["t"] - a["t"])
            return [x + (y - x) * f for x, y in zip(a["pos"], b["pos"])]
    return rows[-1]["pos"]

if thrown:
    # The client renders the host's trajectory delayed by (latency + interpolation delay). Find the
    # time shift that best overlays the client's flight on the host's, and report the residual: small
    # residual = faithful smooth replay; the shift itself is the effective view delay.
    t_throw = thrown[-1]["t"]
    flight = [r for r in cli_rows if t_throw + 0.2 <= r["t"] <= t_throw + 2.0]
    rel = [i for i in range(1, len(host_rows)) if host_rows[i - 1]["state"] == 2 and host_rows[i]["state"] != 2]
    if flight and rel:
        best = (1e9, 0.0)
        s_ = -0.3
        while s_ <= 1.5:
            err = sum(dist(interp_pos(host_rows, r["t"] + base - s_), r["pos"]) for r in flight) / len(flight)
            if err < best[0]: best = (err, s_)
            s_ += 0.01
        print(f"in-flight replay: best view delay {best[1]*1000:.0f} ms, mean residual {best[0]:.3f} m over {len(flight)} samples")
        if best[0] > 0.35: fail.append(f"in-flight residual {best[0]:.3f} m > 0.35")
held_on_host = any(r["state"] == 2 and r["holder"] > 1 for r in host_rows)
if not held_on_host: fail.append("host never saw the prop HELD by a client")
bw = [r for r in cli_rows if r.get("in_bps", 0) > 0]
if bw:
    print(f"client bandwidth: in ~{sum(r['in_bps'] for r in bw)//len(bw)} B/s, out ~{sum(r['out_bps'] for r in bw)//len(bw)} B/s; host out ~{sum(r['out_bps'] for r in host_rows)//len(host_rows)} B/s; client rtt ~{cli_rows[-1].get('rtt')} ms")
if fail:
    print("FAIL:\n  " + "\n  ".join(fail)); sys.exit(1)
print("PASS")
