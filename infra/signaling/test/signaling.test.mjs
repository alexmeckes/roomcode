// Drives the Worker in local mode: create, join, relay, kick, leave, host-left, stale code.
// Run: node test/signaling.test.mjs   (starts `wrangler dev` itself on port 8799)
import { spawn } from "node:child_process";
import http from "node:http";
import net from "node:net";
import { turnCap } from "../src/turn.ts";

const PORT = 8799;
// SIGNAL_BASE=wss://your-worker.workers.dev runs the same checks against a deployed Worker.
const REMOTE = process.env.SIGNAL_BASE;
const BASE = REMOTE ? REMOTE.replace(/\/$/, "") : `ws://127.0.0.1:${PORT}`;
let failures = 0;
const ok = (cond, msg) => { if (!cond) { failures++; console.log("  FAIL", msg); } else console.log("  ok  ", msg); };

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// A TCP hop whose cut() resets its connections: a client whose network dropped, with no close frame.
async function lossyHop() {
  const socks = new Set();
  const server = net.createServer((c) => {
    const u = net.connect(PORT, "127.0.0.1");
    for (const s of [c, u]) { socks.add(s); s.on("error", () => {}); }
    c.pipe(u); u.pipe(c);
  });
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  return { base: `ws://127.0.0.1:${server.address().port}`, cut: () => { for (const s of socks) s.resetAndDestroy(); server.close(); } };
}

function connect(path, base = BASE) {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(base + path);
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

// Local only: it cuts connections and needs the short create limit left alone. `next` skips nothing, so
// every frame each side hears is accounted for.
async function resuming() {
  console.log("== resume after a dropped connection");
  let hop = await lossyHop();
  let h = await connect("/create?resume=1&app=resumeapp", hop.base);
  const created = await h.next();
  const code = created.code;
  ok(/^[0-9a-f]{32}$/.test(created.resume), "a resumable room hands its host a token");
  const guestHop = await lossyHop();
  let g = await connect(`/join/${code}`, guestHop.base);
  const joined = await g.next();
  ok(/^[0-9a-f]{32}$/.test(joined.resume) && joined.resume !== created.resume, "...and its guest another");
  await h.next();   // peer_joined

  hop.cut();
  ok((await g.next()).t === "host_away", "the host's connection drops: guests hear host_away, not closed");
  ok(await expectError(`/status/${code}`, "host_away"), "/status: host_away");
  ok(await expectError(`/join/${code}`, "host_away"), "a join meanwhile: host_away");
  ok(await expectError(`/resume/${code}?peer=1&token=${joined.resume}`, "no_such_room"), "a guest's token does not open the host's seat");
  h = await connect(`/resume/${code}?peer=1&token=${created.resume}`);
  const resumed = await h.next();
  ok(resumed.t === "resumed" && resumed.code === code && resumed.peer === 1 && resumed.peers.join() === "1,2" && resumed.ice.length > 0,
    `the host resumes the same room (${JSON.stringify(resumed.peers)})`);
  const late = await connect(`/join/${code}`);
  ok((await late.next()).t === "joined" && (await h.next()).peer === 3, "the code takes new guests again");

  guestHop.cut();
  ok((await h.next()).t === "peer_left", "a guest's connection drops: peer_left");
  g = await connect(`/resume/${code}?peer=2&token=${joined.resume}`);
  const back = await g.next();
  const again = await h.next();
  ok(back.t === "resumed" && back.peer === 2 && again.t === "peer_joined" && again.peer === 2, "the guest resumes as peer 2 and the host hears peer_joined");
  const g2 = await connect(`/resume/${code}?peer=2&token=${joined.resume}`);
  ok((await g2.next()).peers.join() === "1,2,3", "a second resume replaces the socket: no peer counted twice");
  await h.next();   // peer_joined 2 again

  // Cut off from the Worker is not out of the game: the seat is the host's to release.
  g2.ws.close();
  late.ws.close();
  await h.next(); await h.next();   // peer_left, twice
  hop = await lossyHop();
  h = await connect(`/resume/${code}?peer=1&token=${created.resume}`, hop.base);
  ok((await h.next()).away.join() === "2,3", "the resumed frame lists guests without a socket");
  h.send({ t: "gone", peer: 3 });
  const g3 = await connect(`/resume/${code}?peer=2&token=${joined.resume}`);
  ok((await g3.next()).away.length === 0, "gone releases one seat, a resume takes the other back");
  await h.next();   // peer_joined 2
  hop.cut();
  ok((await g3.next()).t === "host_away", "host_away again");
  h = await connect(`/resume/${code}?peer=1&token=${created.resume}`);
  await h.next();
  ok((await g3.next()).t === "host_back", "guests hear host_back");

  h.send({ t: "kick", peer: 2 });
  await g3.next();
  ok(await expectError(`/resume/${code}?peer=2&token=${joined.resume}`, "no_such_room"), "a kicked guest cannot resume");
  h.ws.close();
  await sleep(300);
  ok(await expectError(`/status/${code}`, "host_left"), "a host that closes its socket ends the room at once");
  ok(await expectError(`/resume/${code}?peer=1&token=${created.resume}`, "no_such_room"), "...and cannot resume it");

  // A host that does not ask (a build from before /resume) keeps the old behaviour.
  hop = await lossyHop();
  h = await connect("/create", hop.base);
  const plain = await h.next();
  g = await connect(`/join/${plain.code}`);
  ok(plain.resume === undefined && (await g.next()).resume === undefined, "without resume=1: no tokens");
  hop.cut();
  const closed = await g.next();
  ok(closed.t === "closed" && closed.reason === "host_left", "...and a dropped host closes the room");
}

async function seatsStayTaken() {
  console.log("== a guest without a socket keeps its seat");
  const h = await connect("/create?resume=1&max=2");
  const { code } = await h.next();
  const hop = await lossyHop();
  const g = await connect(`/join/${code}`, hop.base);
  const { resume } = await g.next();
  await h.next();
  hop.cut();
  await h.next();   // peer_left
  ok(await expectError(`/join/${code}`, "room_full"), "nobody takes it meanwhile");
  const back = await connect(`/resume/${code}?peer=2&token=${resume}`);
  ok((await back.next()).peers.join() === "1,2", "it has it back");
  await h.next();   // peer_joined
  back.ws.close();
  await h.next();
  h.send({ t: "gone", peer: 2 });
  await sleep(200);
  const n = await connect(`/join/${code}`);
  ok((await n.next()).t === "joined", "the host says it has gone: free");
}

async function relayCredentials() {
  console.log("== relay credentials (TURN_APPS)");
  ok(turnCap(undefined, "x") === Infinity && turnCap("", "x") === Infinity, "unset: every room");
  ok(turnCap("a:5, b:7", "b") === 7 && turnCap("a:5,b:7", "c") === 0 && turnCap("a", "a") === 0, "a listed key has its cap, another key none");
  const ice = async (app) => {
    const c = await connect(`/create${app ? `?app=${app}` : ""}`);
    const m = await c.next();
    c.ws.close();
    return m.ice.flatMap((s) => s.urls).some((u) => u.startsWith("turn:"));
  };
  ok(!(await ice("")) && !(await ice("stranger")), "no key or an unknown key: STUN only");
  ok(await ice("paying"), "a registered key: TURN");
  ok(await ice("paying"), "...up to its cap (2 a day here)");
  ok(!(await ice("paying")), "past the cap: STUN only");
}

async function graceRunsOut() {
  console.log("== a dropped host that never comes back (HOST_GRACE_S 1 here)");
  const hop = await lossyHop();
  const h = await connect("/create?resume=1", hop.base);
  const created = await h.next();
  const g = await connect(`/join/${created.code}`);
  await g.next();
  hop.cut();
  ok((await g.next()).t === "host_away", "host_away first");
  const closed = await g.next();
  ok(closed.t === "closed" && closed.reason === "host_left", "then closed, host_left");
  ok(await expectError(`/resume/${created.code}?peer=1&token=${created.resume}`, "no_such_room"), "too late to resume");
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

  if (!REMOTE) await resuming();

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
    // wrangler dev runs with CREATE_LIMIT_PER_MIN=8; five rooms were created above.
    let limitedAt = -1;
    for (let i = 0; i < 8; i++) {
      const c = await connect("/create");
      const m = await c.next();
      if (m.t === "error" && m.reason === "rate_limited") { limitedAt = i; break; }
    }
    ok(limitedAt >= 3 && limitedAt <= 5, `create rate limit kicks in (after ${limitedAt + 1} more creates)`);
  }

  return failures ? 1 : 0;
}

async function startDev(vars) {
  // Fresh state every run: the Limiter and Usage objects would otherwise remember the last run.
  const state = new URL("../.wrangler/test-state", import.meta.url).pathname;
  await import("node:fs/promises").then((fs) => fs.rm(state, { recursive: true, force: true }));
  const args = ["wrangler", "dev", "--port", String(PORT), "--ip", "127.0.0.1", "--inspector-port", "0", "--persist-to", state];
  for (const [k, v] of Object.entries(vars)) args.push("--var", `${k}:${v}`);
  const dev = spawn("npx", args, { cwd: new URL("..", import.meta.url).pathname, stdio: ["ignore", "pipe", "pipe"], detached: true });
  dev.out = "";
  const ready = await new Promise((resolve) => {
    dev.stdout.on("data", (d) => { dev.out += d; if (/Ready on/.test(dev.out)) resolve(true); });
    dev.stderr.on("data", (d) => { dev.out += d; });
    setTimeout(() => resolve(false), 40000);
  });
  if (!ready) { console.log("wrangler dev did not start:\n" + dev.out.slice(-2000)); await stopDev(dev); process.exit(1); }
  return dev;
}

function stopDev(dev) {
  try { process.kill(-dev.pid, "SIGTERM"); } catch {}
  return new Promise((r) => { if (dev.exitCode !== null) return r(); dev.on("exit", r); setTimeout(r, 5000); });
}

let code = 1;
let dev = null;
if (REMOTE) console.log("testing against " + BASE);
else dev = await startDev({ CREATE_LIMIT_PER_MIN: "8" });
try { code = await main(); } catch (e) { console.log("ERROR", e); if (dev) console.log("--- wrangler output tail ---\n" + dev.out.slice(-1500)); }
if (dev) {
  await stopDev(dev);
  await sleep(500);
  // Stands in for Cloudflare's credential API, so rooms can get TURN servers without the secrets.
  const api = http.createServer((_req, res) => res.end(JSON.stringify({ iceServers: [{ urls: ["turn:turn.example:3478"], username: "u", credential: "c" }] })));
  await new Promise((r) => api.listen(0, "127.0.0.1", r));
  dev = await startDev({ CREATE_LIMIT_PER_MIN: "30", TURN_KEY_ID: "test", TURN_KEY_API_TOKEN: "test", TURN_API: `http://127.0.0.1:${api.address().port}`, TURN_APPS: "paying:2", HOST_GRACE_S: "1" });
  try { await relayCredentials(); await graceRunsOut(); await seatsStayTaken(); } catch (e) { failures++; console.log("ERROR", e); }
  await stopDev(dev);
  api.close();
  if (failures) code = 1;
}
console.log(failures ? `---- ${failures} failures` : "---- all passed");
setTimeout(() => process.exit(code), 300);
