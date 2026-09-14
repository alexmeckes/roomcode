#!/usr/bin/env python3
"""Compares host and client bot logs from the grab/throw scenario. Exit 0 = pass."""
import json, sys, math

def load(path):
    rows, events = [], []
    for line in open(path):
        line = line.strip()
        if not line:
            continue
        d = json.loads(line)
        (events if "event" in d else rows).append(d)
    return rows, events

def dist(a, b):
    return math.sqrt(sum((x - y) ** 2 for x, y in zip(a, b)))

host_rows, host_ev = load(sys.argv[1])
cli_rows, cli_ev = load(sys.argv[2])
fail = []
thrown = [e for e in cli_ev if e.get("event") == "thrown"]
grabbed = [e for e in cli_ev if e.get("event") == "grabbed"]
if not grabbed: fail.append("client never grabbed the prop")
if not thrown: fail.append("client never threw the prop")
if host_rows and cli_rows:
    h0 = host_rows[0]["pos"]; hN = host_rows[-1]["pos"]; cN = cli_rows[-1]["pos"]
    moved = dist(h0, hN)
    final_err = dist(hN, cN)
    print(f"prop moved {moved:.2f} m on host; final host/client error {final_err:.3f} m; host final state {host_rows[-1]['state']} client final state {cli_rows[-1]['state']}")
    if moved < 1.0: fail.append(f"prop barely moved on host ({moved:.2f} m)")
    if final_err > 0.05: fail.append(f"final divergence {final_err:.3f} m > 0.05")
    if host_rows[-1]["state"] != 0: fail.append(f"host prop not AT_REST at end (state {host_rows[-1]['state']})")
    if cli_rows[-1]["state"] != 0: fail.append(f"client prop not AT_REST at end (state {cli_rows[-1]['state']})")
    # Divergence over the last 2 seconds of the client log (after settle).
    t_end = cli_rows[-1]["t"]
    tail = [r for r in cli_rows if r["t"] >= t_end - 2.0]
    worst = 0.0
    for r in tail:
        hr = min(host_rows, key=lambda h: abs(h["t"] - r["t"]))
        worst = max(worst, dist(hr["pos"], r["pos"]))
    print(f"worst divergence over last 2 s: {worst:.3f} m; client rtt ~{cli_rows[-1].get('rtt')} ms")
    if worst > 0.05: fail.append(f"tail divergence {worst:.3f} m > 0.05")
    # Was it ever held on the host by the client, and released by the host after?
    held_on_host = any(r["state"] == 2 and r["holder"] > 1 for r in host_rows)
    if not held_on_host: fail.append("host never saw the prop as HELD by the client")
else:
    fail.append("empty logs")
if fail:
    print("FAIL:\n  " + "\n  ".join(fail)); sys.exit(1)
print("PASS")
