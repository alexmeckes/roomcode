// Drives the Worker in local mode: create, join, relay, kick, leave, host-left, stale code.
// Run: node test/signaling.test.mjs   (starts `wrangler dev` itself on port 8799)
import { spawn } from "node:child_process";

const PORT = 8799;
// SIGNAL_BASE=wss://your-worker.workers.dev runs the same checks against a deployed Worker.
const REMOTE = process.env.SIGNAL_BASE;
const BASE = REMOTE ? REMOTE.replace(/\/$/, "") : `ws://127.0.0.1:${PORT}`;
let failures = 0;
const ok = (cond, msg) => { if (!cond) { failures++; console.log("  FAIL", msg); } else console.log("  ok  ", msg); };

function connect(path) {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(BASE + path);
    const inbox = [];
    const waiters = [];
    ws.onmessage = (e) => { const d = JSON.parse(e.data); const w = waiters.shift(); w ? w(d) : inbox.push(d); };
    ws.onerror = (e) => reject(new Error("ws error " + path));
    ws.onclose = (e) => { ws.closedWith = e.code; const w = waiters.shift(); if (w) w({ t: "__closed", code: e.code }); };
    ws.onopen = () => resolve({
      ws,
      next: (timeout = 3000) => new Promise((res, rej) => {
        if (inbox.length) return res(inbox.shift());
        const t = setTimeout(() => rej(new Error("timeout waiting for message on " + path)), timeout);
        waiters.push((d) => { clearTimeout(t); res(d); });
      }),
      send: (o) => ws.send(JSON.stringify(o)),
    });
  });
}

// A refusal is an accepted socket that says why, then closes.
async function expectError(path, reason) {
  try {
    const c = await connect(path);
    const m = await c.next();
    return m.t === "error" && m.reason === reason;
  } catch { return false; }
}

async function expectRejected(path) {
  return new Promise((resolve) => {
    const ws = new WebSocket(BASE + path);
    ws.onerror = () => resolve(true);
    ws.onclose = () => resolve(true);
    ws.onopen = () => { ws.close(); resolve(false); };
  });
}

async function main() {
  console.log("== create / join / relay");
  const host = await connect("/create");
  const created = await host.next();
  ok(created.t === "created" && created.peer === 1 && /^[A-Z0-9]{6}$/.test(created.code), `created ${created.code}`);
  ok(Array.isArray(created.ice) && created.ice.length > 0 && String(created.ice[0].urls[0]).startsWith("stun:"), "ice servers present (STUN without TURN secrets)");
  const code = created.code;

  const a = await connect(`/join/${code}`);
  const joinedA = await a.next();
  ok(joinedA.t === "joined" && joinedA.peer === 2, "guest A joined as peer 2");
  const pj = await host.next();
  ok(pj.t === "peer_joined" && pj.peer === 2, "host notified peer_joined 2");

  a.send({ t: "offer", to: 1, sdp: "v=0 A" });
  const offer = await host.next();
  ok(offer.t === "offer" && offer.from === 2 && offer.sdp === "v=0 A", "offer relayed to host with from");
  host.send({ t: "answer", to: 2, sdp: "v=0 H" });
  const answer = await a.next();
  ok(answer.t === "answer" && answer.from === 1, "answer relayed to guest");
  host.send({ t: "ice", to: 2, cand: { mid: "0", idx: 0, sdp: "candidate:1" } });
  const ice = await a.next();
  ok(ice.t === "ice" && ice.cand.sdp === "candidate:1", "ice relayed");

  const b = await connect(`/join/${code.toLowerCase()}`);
  const joinedB = await b.next();
  ok(joinedB.t === "joined" && joinedB.peer === 3 && joinedB.peers.includes(2), "guest B joined via lowercase code as peer 3 and sees peer 2");
  ok((await host.next()).peer === 3, "host notified of peer 3");

  console.log("== kick / leave / host left");
  a.send({ t: "kick", peer: 3 });
  await new Promise((r) => setTimeout(r, 200));
  ok(b.ws.readyState === WebSocket.OPEN, "guest cannot kick");
  host.send({ t: "kick", peer: 3 });
  const bKicked = await b.next();
  ok(bKicked.t === "kicked", "host kicked peer 3 (kicked message)");
  b.ws.close();
  const left3 = await host.next();
  ok(left3.t === "peer_left" && left3.peer === 3, "host notified peer_left 3");
  await a.next(); // peer_left 3 also reaches A

  a.send({ t: "leave" });
  const left2 = await host.next();
  ok(left2.t === "peer_left" && left2.peer === 2, "leave produces peer_left");

  const c = await connect(`/join/${code}`);
  await c.next();
  await host.next();
  host.ws.close();
  const closed = await c.next();
  ok(closed.t === "closed" && closed.reason === "host_left", "guest told the host left");
  ok(await expectError(`/join/${code}`, "no_such_room"), "joining a closed room: error no_such_room");
  ok(await expectError("/join/ZZZZZZ", "no_such_room"), "unknown code: error no_such_room");
  ok(await expectRejected("/join/bad!"), "malformed code rejected");

  console.log("== metering");
  const mh = await connect("/create?app=testapp");
  const mc = await mh.next();
  const mg = await connect(`/join/${mc.code}`);
  await mg.next(); await mh.next();
  await new Promise((r) => setTimeout(r, 2200));
  mh.ws.close();                                   // host leaves: the room closes and reports
  await new Promise((r) => setTimeout(r, 800));
  const httpBase = BASE.replace(/^ws/, "http");
  const usage = await (await fetch(`${httpBase}/usage?app=testapp`)).json();
  const month = Object.keys(usage)[0];
  ok(month && usage[month].rooms >= 1 && usage[month].seconds >= 2, `usage for testapp: ${JSON.stringify(usage)}`);
  ok((await fetch(`${httpBase}/usage`)).status === 400, "usage without an app key is refused");

  console.log("== room cap / flood / rate limit");
  const h2 = await connect("/create?max=2");
  const c2 = await h2.next();
  const g1 = await connect(`/join/${c2.code}`);
  ok((await g1.next()).t === "joined", "guest fits in a 2-player room");
  await h2.next();
  ok(await expectError(`/join/${c2.code}`, "room_full"), "third peer: error room_full");
  // 300 back to back: even a slow CI runner delivers more than 60 of them inside one server second.
  for (let i = 0; i < 300; i++) g1.send({ t: "ping" });
  let kicked = false;
  for (let i = 0; i < 300; i++) { const m = await g1.next(5000).catch(() => ({ t: "__closed" })); if (m.t === "kicked" && m.reason === "flood") { kicked = true; break; } if (m.t === "__closed") break; }
  ok(kicked, "300 messages back to back: kicked for flooding");
  if (!REMOTE) {
    // wrangler dev runs with CREATE_LIMIT_PER_MIN=6; two rooms were created above.
    let limitedAt = -1;
    for (let i = 0; i < 8; i++) {
      const c = await connect("/create");
      const m = await c.next();
      if (m.t === "error" && m.reason === "rate_limited") { limitedAt = i; break; }
    }
    ok(limitedAt >= 3 && limitedAt <= 5, `create rate limit kicks in (after ${limitedAt + 1} more creates)`);
  }

  console.log(failures ? `---- ${failures} failures` : "---- all passed");
  return failures ? 1 : 0;
}

let dev = null;
let out = "";
if (!REMOTE) {
  // Fresh state every run: the Limiter and Usage objects would otherwise remember the last run.
  const state = new URL("../.wrangler/test-state", import.meta.url).pathname;
  await import("node:fs/promises").then((fs) => fs.rm(state, { recursive: true, force: true }));
  dev = spawn("npx", ["wrangler", "dev", "--port", String(PORT), "--var", "CREATE_LIMIT_PER_MIN:6", "--ip", "127.0.0.1", "--persist-to", state], { cwd: new URL("..", import.meta.url).pathname, stdio: ["ignore", "pipe", "pipe"] });
  const ready = new Promise((resolve) => {
    dev.stdout.on("data", (d) => { out += d; if (/Ready on/.test(out)) resolve(true); });
    dev.stderr.on("data", (d) => { out += d; });
    setTimeout(() => resolve(false), 40000);
  });
  const isReady = await ready;
  if (!isReady) { console.log("wrangler dev did not start:\n" + out.slice(-2000)); dev.kill("SIGTERM"); process.exit(1); }
} else {
  console.log("testing against " + BASE);
}
let code = 1;
try { code = await main(); } catch (e) { console.log("ERROR", e); if (!REMOTE) console.log("--- wrangler output tail ---\n" + out.slice(-1500)); }
if (dev) dev.kill("SIGTERM");
setTimeout(() => process.exit(code), 500);
