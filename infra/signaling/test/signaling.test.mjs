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
  const rejected = await expectRejected(`/join/${code}`);
  ok(rejected, "joining a closed room is rejected");
  ok(await expectRejected("/join/ZZZZZZ"), "unknown code rejected");
  ok(await expectRejected("/join/bad!"), "malformed code rejected");

  console.log(failures ? `---- ${failures} failures` : "---- all passed");
  return failures ? 1 : 0;
}

let dev = null;
let out = "";
if (!REMOTE) {
  dev = spawn("npx", ["wrangler", "dev", "--port", String(PORT), "--ip", "127.0.0.1"], { cwd: new URL("..", import.meta.url).pathname, stdio: ["ignore", "pipe", "pipe"] });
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
