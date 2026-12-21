// Quick Play in the Worker, in local mode: listing, picking, freshness, races and moves, merge and status,
// credentials and joins, bans and limits, the off switches, and the address key.
// Run: node test/quick.test.mjs   (starts `wrangler dev` itself on port 8797: Quick Play on, then off)
//
// Every client has its own address and continent. wrangler dev passes a client's CF-Connecting-IP through
// to the Room (the step 1 probe), and Miniflare's MF-CF-Blob header sets request.cf, so per-address limits,
// bans and the continent score are exercised for real. Each section has its own pools, so sections never
// see each other's tables.
import { spawn } from "node:child_process";
import http from "node:http";
import { rm } from "node:fs/promises";
import { addrKey } from "../src/addr.ts";

const PORT = 8797;
const BASE = `ws://127.0.0.1:${PORT}`;
const APP = "quicktest";
const TTL_S = 9;   // above the Room's 7 s host-away age, so a stale host is still listed when /quick meets it
let failures = 0;
const ok = (cond, msg) => { if (!cond) { failures++; console.log("  FAIL", msg); } else console.log("  ok  ", msg); };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const settle = () => sleep(300);   // a join's peers count reaches the Directory without being awaited
const heard = () => sleep(250);    // the Room has handled a message the test just sent

let ipCount = 0;
const freshIp = () => { ipCount++; return `10.${(ipCount >> 16) & 255}.${(ipCount >> 8) & 255}.${ipCount & 255}`; };
let open = [];   // every socket a section opened, closed at its end

function connect(path, { ip = freshIp(), geo = "NA" } = {}) {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(BASE + path, { headers: { "CF-Connecting-IP": ip, "MF-CF-Blob": JSON.stringify({ continent: geo }) } });
    const inbox = [];
    const waiters = [];
    const deliver = (d) => { const w = waiters.shift(); w ? w(d) : inbox.push(d); };
    ws.onmessage = (e) => deliver(JSON.parse(e.data));
    ws.onerror = () => reject(new Error("ws error " + path));
    ws.onclose = (e) => deliver({ t: "__closed", code: e.code, reason: e.reason });
    ws.onopen = () => {
      const c = {
        ws, ip, inbox,
        next: (timeout = 4000) => new Promise((res, rej) => {
          if (inbox.length) return res(inbox.shift());
          const t = setTimeout(() => rej(new Error("timeout waiting for message on " + path)), timeout);
          waiters.push((d) => { clearTimeout(t); res(d); });
        }),
        send: (o) => ws.send(JSON.stringify(o)),
        close: () => { try { ws.close(); } catch {} },
      };
      open.push(c);
      resolve(c);
    };
  });
}

const poolArgs = (pools) => pools.map((p) => `pool=${p}`).join("&");

/** A host of a listed table (or a private room without `pool`). */
async function host(pool, { max = 8, plat = "desk", from = "", ip, geo } = {}) {
  const path = pool ? `/create?app=${APP}&max=${max}&pool=${pool}&plat=${plat}${from ? `&from=${from}` : ""}` : `/create?app=${APP}&max=${max}`;
  const c = await connect(path, { ip, geo });
  const m = await c.next();
  c.code = m.code;
  c.created = m;
  c.listing = (open = true, stage = "warmup") => c.send({ t: "listing", open, stage });
  return c;
}

/** Ask for a seat; the first frame is "joined" or an error. */
async function quick(pools, { avoid = [], follow = "", ip, geo } = {}) {
  const t0 = Date.now();
  const c = await connect(`/quick?app=${APP}&${poolArgs(pools)}${avoid.length ? `&avoid=${avoid.join(",")}` : ""}${follow ? `&follow=${follow}` : ""}`, { ip, geo });
  const m = await c.next(8000);
  return { c, m, ms: Date.now() - t0, code: m.t === "joined" ? m.code : null, reason: m.t === "error" ? m.reason : null };
}

async function joinCode(code, opts = {}) {
  const c = await connect(`/join/${code}`, opts);
  return { c, m: await c.next() };
}

async function refusal(path, opts = {}) {
  const c = await connect(path, opts);
  const m = await c.next();
  return m.t === "error" ? m.reason : `(${m.t})`;
}
const peek = (pools, merge = "", opts = {}) => refusal(`/quick?app=${APP}&${poolArgs(pools)}&peek=1${merge ? `&merge=${merge}` : ""}`, opts);
const status = (code) => refusal(`/status/${code}`);

/** The HTTP status of an upgrade attempt (101, or the refusal before the upgrade). */
function upgradeStatus(path) {
  return new Promise((resolve) => {
    const req = http.request({ host: "127.0.0.1", port: PORT, path, headers: {
      Connection: "Upgrade", Upgrade: "websocket", "Sec-WebSocket-Version": "13",
      "Sec-WebSocket-Key": "dGhlIHNhbXBsZSBub25jZQ==", "CF-Connecting-IP": freshIp() } });
    req.on("response", (res) => { res.resume(); resolve(res.statusCode); });
    req.on("upgrade", (_res, socket) => { socket.destroy(); resolve(101); });
    req.on("error", () => resolve(-1));
    req.end();
  });
}

async function closeAll() {
  for (const c of open) c.close();
  open = [];
  await heard();
}

function unitAddrKey() {
  console.log("== address key (pure)");
  const cases = [
    ["203.0.113.7", "203.0.113.7"],
    ["2001:db8:1:2:3:4:5:6", "2001:db8:1:2"],
    ["2001:DB8:0001:0002::1", "2001:db8:1:2"],
    ["2001:db8:1:2::", "2001:db8:1:2"],
    ["2001:db8:1:2:ffff::9", "2001:db8:1:2"],
    ["2001:db8::1", "2001:db8:0:0"],
    ["::1", "0:0:0:0"],
    ["::ffff:203.0.113.7", "203.0.113.7"],
    ["fe80::1%en0", "fe80:0:0:0"],
    ["2001:db8:1:2:3:4:192.0.2.1", "2001:db8:1:2"],
  ];
  for (const [ip, want] of cases) ok(addrKey(ip) === want, `addrKey(${ip}) = ${addrKey(ip)}`);
  ok(addrKey("2001:db8:1:3::1") !== addrKey("2001:db8:1:2::1"), "a neighbouring /64 is another key");
}

async function listing() {
  console.log("== listing");
  const h = await host("t-list-r6");
  ok(h.created.t === "created" && h.created.listed === true && h.created.relay === false, `listed create: listed true, relay false without TURN secrets (${h.code})`);
  const g = await quick(["t-list-r6"]);
  ok(g.code === h.code && g.m.listed === true && g.m.relay === false, `/quick lands in it with listed true, relay false (${g.m.t} ${g.code ?? g.reason})`);
  const pj = await h.next();
  ok(pj.t === "peer_joined" && pj.peer === g.m.peer && Array.isArray(pj.ice) && pj.ice.length > 0, "peer_joined carries the joiner's ice (listed room)");
  ok((await quick(["t-list2-r6"])).reason === "no_public_room", "pools never mix: another pool finds nothing");

  const p = await host("");
  ok(p.created.listed === false && p.created.relay === false, "a private create: listed false, relay false");
  const pg = await joinCode(p.code);
  ok(pg.m.t === "joined" && pg.m.listed === false, "a code join to a private room: listed false");
  const ppj = await p.next();
  ok(ppj.t === "peer_joined" && Array.isArray(ppj.ice) && ppj.ice.length > 0, "peer_joined carries ice (private room)");
  await closeAll();
}

async function picking() {
  console.log("== picking");
  // The last seat: both searchers pick the older table, one of them meets a full room (strict 409) or
  // the Directory already knows it, and either way it ends at the next table.
  const a = await host("t-full-r6", { max: 2 });
  const b = await host("t-full-r6", { max: 4 });
  const [q1, q2] = await Promise.all([quick(["t-full-r6"]), quick(["t-full-r6"])]);
  ok([q1.code, q2.code].sort().join() === [a.code, b.code].sort().join(), `a full room is skipped: one in each table (${q1.code ?? q1.reason}, ${q2.code ?? q2.reason})`);

  await host("t-rank1-r6");
  const r1b = await host("t-rank1-r6");
  await joinCode(r1b.code);
  await settle();
  ok((await quick(["t-rank1-r6"])).code === r1b.code, "more humans first (a younger table with 2 beats an older one with 1)");

  const r2three = await host("t-rank2-r6");
  for (let i = 0; i < 2; i++) await joinCode(r2three.code);
  const r2five = await host("t-rank2-r6");
  for (let i = 0; i < 4; i++) await joinCode(r2five.code);
  await settle();
  ok((await quick(["t-rank2-r6"])).code === r2three.code, "the peers cap: 5 humans rank like 3, so the older table wins");

  const r3na = await host("t-rank3-r6", { geo: "NA" });
  for (let i = 0; i < 2; i++) await joinCode(r3na.code);
  const r3eu = await host("t-rank3-r6", { geo: "EU" });
  await joinCode(r3eu.code);
  await settle();
  ok((await quick(["t-rank3-r6"], { geo: "EU" })).code === r3eu.code, "same continent beats one more human");

  const r4second = await host("t-rank4b-r6");
  const r4first = await host("t-rank4a-r6");
  ok((await quick(["t-rank4a-r6", "t-rank4b-r6"])).code === r4first.code, "the caller's first pool first (over an older table in its second)");

  const r5best = await host("t-avoid-r6");
  await joinCode(r5best.code);
  await settle();
  const r5other = await host("t-avoid-r6");
  ok((await quick(["t-avoid-r6"], { avoid: [r5best.code] })).code === r5other.code, "avoid skips the best table");
  await closeAll();
}

async function freshness() {
  console.log("== freshness");
  // listing{open:false} right after the create rides on the next beat, so the Directory still lists the
  // table; the strict join meets host_away and /quick drops the row.
  const k = await host("t-closed-r6");
  k.listing(false, "round");
  await heard();
  ok(await status(k.code) === "host_away", "/status: a closed listing is host_away");
  ok((await quick(["t-closed-r6"])).reason === "no_public_room", "listing{open:false}: strict host_away, next table (none)");
  ok(await peek(["t-closed-r6"]) === "no_public_room", "...and the row was dropped");
  await sleep(1100);
  k.listing(true, "warmup");
  await heard();
  ok((await quick(["t-closed-r6"])).code === k.code, "the next open beat relists it");

  // Three hosts at once: one never beats (host_away at 7 s, the Directory still lists it), one never beats
  // until the TTL passed (delisted, then relisted by a beat), one beats every second.
  const stale = await host("t-stale-r6");
  const ttl = await host("t-ttl-r6");
  const alive = await host("t-alive-r6");
  const beat = setInterval(() => alive.listing(true, "round"), 1000);
  const t0 = Date.now();
  await sleep(7600 - (Date.now() - t0));
  ok(await status(stale.code) === "host_away", "/status: a host beat older than 7 s is host_away");
  ok(await peek(["t-stale-r6"]) === "seat_found", "...while the Directory still lists it (TTL not passed)");
  ok((await quick(["t-stale-r6"])).reason === "no_public_room", "a host beat older than 7 s: strict host_away, next table (none)");
  ok(await peek(["t-stale-r6"]) === "no_public_room", "...and the row was dropped");
  await sleep(TTL_S * 1000 + 600 - (Date.now() - t0));
  ok(await peek(["t-ttl-r6"]) === "no_public_room", "a missed beat delists (TTL passed)");
  ttl.listing(true, "warmup");
  await heard();
  ok(await peek(["t-ttl-r6"]) === "seat_found" && await status(ttl.code) === "host_ok", "the next beat relists it, and /status says host_ok");
  ok((await quick(["t-alive-r6"])).code === alive.code && await status(alive.code) === "host_ok", "a beating host stays listed past the TTL");
  clearInterval(beat);

  const l = await host("t-gone-r6");
  l.close();
  await sleep(300);
  ok(await peek(["t-gone-r6"]) === "no_public_room", "host leave delists");
  ok(await status(l.code) === "host_left", "/status: host_left");
  ok(await status("QQQQQQ") === "no_such_room", "/status: no_such_room");
  await closeAll();
}

async function racesAndMoves() {
  console.log("== races and moves");
  // Two press 1.5 s apart on an empty pool; the first one's table comes up half a second later.
  const first = await quick(["t-race-r6"]);
  ok(first.reason === "no_public_room", "the first presser finds nothing");
  const t0 = Date.now();
  const second = (async () => { await sleep(1500); return quick(["t-race-r6"]); })();
  await sleep(2000 - (Date.now() - t0));
  const table = await host("t-race-r6");
  const s = await second;
  ok(s.code === table.code, `the race: the second presser waits and joins the first one's table (${s.code ?? s.reason}, ${s.ms} ms)`);

  const decoy = await host("t-follow-r6");
  const f = await quick(["t-follow-r6"], { follow: "QQQQQQ" });
  ok(f.code === decoy.code && f.ms >= 1800, `follow waits, then falls back (${f.ms} ms)`);

  // The old table: a host, a guest who will host the new one, and a guest removed with a ban.
  const old = await host("t-old-r6");
  const successorIp = freshIp();
  const bannedIp = freshIp();
  await joinCode(old.code, { ip: successorIp });
  const removed = await joinCode(old.code, { ip: bannedIp });
  await old.next(); await old.next();
  old.send({ t: "kick", peer: removed.m.peer, ban: true });
  ok((await removed.c.next()).t === "kicked", "the old host removes a guest with a ban");
  old.close();
  await sleep(300);
  await host("t-vouch-r6", { from: old.code });                     // a stranger
  await host("t-vouch-r6", { from: old.code, ip: bannedIp });       // the removed guest
  const f1 = await quick(["t-vouch-r6"], { follow: old.code, avoid: [old.code] });
  ok(f1.code && f1.ms >= 1800, `from is dropped for a stranger and a banned address: the follower waited (${f1.ms} ms)`);
  const successor = await host("t-vouch-r6", { from: old.code, ip: successorIp });
  const f2 = await quick(["t-vouch-r6"], { follow: old.code, avoid: [old.code] });
  ok(f2.code === successor.code && f2.ms < 1500, `from is kept with the old room's vouch: follow first (${f2.ms} ms)`);
  await closeAll();
}

async function mergeAndStatus() {
  console.log("== merge and status");
  const l1 = await host("t-merge-r6");
  const l2 = await host("t-merge-r6");
  ok(await peek(["t-merge-r6"], l2.code) === "seat_found", "peek: an older lone table qualifies");
  ok(await peek(["t-merge-r6"], l1.code) === "no_public_room", "peek: a younger lone table in the same pool does not");
  await sleep(200);
  ok(l1.inbox.length === 0 && l2.inbox.length === 0, "the peek takes no seat");
  const m2 = await host("t-merge2-r6");
  ok(await peek(["t-merge-r6", "t-merge2-r6"], l1.code) === "seat_found", "peek: a lone table in another pool qualifies");
  m2.close();
  await sleep(200);
  const l3 = await host("t-merge-r6");
  await joinCode(l3.code);
  await settle();
  ok(await peek(["t-merge-r6"], l1.code) === "seat_found", "peek: a younger table with 2 humans qualifies");
  const unlisted = await host("");
  ok(await peek(["t-merge-r6"], unlisted.code) === "seat_found", "peek from an unlisted table: every eligible row qualifies");
  ok(await status(l1.code) === "host_ok", "/status: host_ok");
  await closeAll();
}

async function credentialsAndJoins() {
  console.log("== credentials and joins");
  const t = await host("t-timeout-r6");
  const sameIp = freshIp();
  for (const ip of [sameIp, sameIp]) {
    const g = await quick(["t-timeout-r6"], { ip });
    ok(g.code === t.code, "a guest joins, then gives up connecting");
    g.c.send({ t: "leave", why: "timeout" });
    await sleep(200);
  }
  ok(await peek(["t-timeout-r6"]) === "seat_found", "two timeout leaves from one address do not delist");
  const g2 = await quick(["t-timeout-r6"]);
  g2.c.send({ t: "leave", why: "timeout" });
  await sleep(300);
  ok(await peek(["t-timeout-r6"]) === "no_public_room", "two leave{why:\"timeout\"} from different addresses delist the table");
  const byCode = await joinCode(t.code);
  ok(byCode.m.t === "joined" && byCode.m.listed === false, "it plays on as a private room (a code join, listed false)");
  await sleep(1100);
  t.listing(true, "warmup");
  await heard();
  ok(await peek(["t-timeout-r6"]) === "no_public_room", "a delisted table's beats do not relist it");

  const p = await host("t-pending-r6");
  const squatter = freshIp();
  const y1 = await quick(["t-pending-r6"], { ip: squatter });
  ok(y1.code === p.code, "a first socket from an address takes a seat");
  ok((await quick(["t-pending-r6"], { ip: squatter })).reason === "no_public_room", "a second pending socket from that address is refused (pending)");
  ok((await quick(["t-pending-r6"])).code === p.code, "another address still gets the seat");
  await closeAll();
}

async function bansAndLimits() {
  console.log("== bans and limits");
  const b = await host("t-ban-r6");
  const griefer = "2001:db8:aa:1::5";
  const x = await quick(["t-ban-r6"], { ip: griefer });
  await b.next();
  b.send({ t: "kick", peer: x.m.peer, ban: true });
  ok((await x.c.next()).t === "kicked", "the host removes a guest with a ban");
  ok((await joinCode(b.code, { ip: griefer })).m.reason === "banned", "a ban refuses /join");
  ok((await joinCode(b.code, { ip: "2001:db8:aa:1:ffff::9" })).m.reason === "banned", "...from anywhere in the banned address's /64");
  ok((await quick(["t-ban-r6"], { ip: griefer })).reason === "no_public_room", "/quick skips the table that banned you");
  ok((await joinCode(b.code, { ip: "2001:db8:aa:2::5" })).m.t === "joined", "the neighbouring /64 may join");

  // A resumable table: a ban reaches a guest that has no socket, and spares the host behind its address.
  const shared = "198.51.100.7";
  const rh = await connect(`/create?app=${APP}&max=8&pool=t-ban2-r6&plat=desk&resume=1`, { ip: shared });
  const rm = await rh.next();
  const rg = await joinCode(rm.code, { ip: shared });
  const other = await joinCode(rm.code);
  await rh.next(); await rh.next();
  for (const c of [rg.c, other.c]) { c.close(); await rh.next(); }
  rh.send({ t: "kick", peer: rg.m.peer, ban: true });
  rh.send({ t: "kick", peer: other.m.peer, ban: true });
  await heard();
  ok((await joinCode(rm.code, { ip: other.c.ip })).m.reason === "banned", "a ban reaches a guest whose socket is gone");
  ok(await refusal(`/resume/${rm.code}?peer=${other.m.peer}&token=${other.m.resume}`, { ip: freshIp() }) === "no_such_room", "...and its token is dead from any address");
  const rh2 = await connect(`/resume/${rm.code}?peer=1&token=${rm.resume}`, { ip: shared });
  ok((await rh2.next()).t === "resumed", "the host resumes from an address it banned");

  const pv = await host("");
  const w = await joinCode(pv.code);
  await pv.next();
  pv.send({ t: "kick", peer: w.m.peer, ban: true });
  await w.c.next();
  ok((await joinCode(pv.code, { ip: w.c.ip })).m.t === "joined", "a private room ignores ban");
  pv.listing(false, "round");
  await heard();
  ok(await status(pv.code) === "host_ok", "a private room ignores listing");
  await closeAll();

  // 6 listed creates a minute per address, an IPv6 address by its /64; a private create is not one.
  const created = [];
  for (let i = 1; i <= 7; i++) created.push((await host("t-limit-r6", { ip: `2001:db8:bb:1::${i}` })).created);
  ok(created.slice(0, 6).every((m) => m.t === "created" && m.listed) && created[6].t === "error" && created[6].reason === "rate_limited",
    `the public create limit: the 7th listed create from one /64 is rate_limited (${created.map((m) => m.t).join(",")})`);
  ok((await host("", { ip: "2001:db8:bb:1::8" })).created.t === "created", "...and a private create from that /64 still works");
  await closeAll();

  const cap = await host("t-cap-r6", { max: 16 });
  const seats = [];
  for (let i = 0; i < 8; i++) seats.push((await joinCode(cap.code)).m);
  ok(seats.slice(0, 7).every((m) => m.t === "joined") && seats[7].reason === "room_full", "a listed table's max is capped at 8");
  await closeAll();

  const quickIp = freshIp();
  let limitedAt = -1;
  for (let i = 0; i < 62; i++) {
    if (await peek(["t-qlimit-r6"], "", { ip: quickIp }) === "rate_limited") { limitedAt = i; break; }
  }
  ok(limitedAt === 60, `the quick limit: 60 a minute per address (the peek spends it; limited at ${limitedAt + 1})`);
  await closeAll();

  ok(await upgradeStatus(`/create?app=${APP}&pool=Bad!`) === 400, "a bad pool gets 400 (create)");
  ok(await upgradeStatus(`/create?app=${APP}&pool=${"a".repeat(41)}`) === 400, "a 41-character pool gets 400");
  ok(await upgradeStatus(`/quick?app=${APP}&pool=t-x-r6&pool=UPPER`) === 400, "a bad pool gets 400 (quick)");
  ok(await upgradeStatus(`/quick?app=${APP}`) === 400, "/quick without a pool gets 400");
}

async function poolOff() {
  console.log("== a pool switched off (QUICK_OFF_POOLS)");
  ok((await quick(["t-off-r6"])).reason === "quick_off", "/quick in an off pool: quick_off");
  ok((await quick(["t-off-r6", "t-on-r6"])).reason === "no_public_room", "/quick with one pool still on searches it");
  ok((await host("t-off-r6")).created.listed === false, "a create in an off pool comes out unlisted");
  await closeAll();
}

async function quickOff() {
  console.log("== QUICK=off (a second instance)");
  ok((await quick(["t-list-r6"])).reason === "quick_off", "/quick answers quick_off");
  ok(await peek(["t-list-r6"]) === "quick_off", "the peek answers quick_off");
  const h = await host("t-list-r6");
  ok(h.created.t === "created" && h.created.listed === false && h.created.relay === false, "a create with a pool comes out unlisted");
  ok((await joinCode(h.code)).m.t === "joined", "it is an ordinary room (a code join works)");
  await closeAll();
}

async function startDev(name, vars) {
  // Fresh state every run: the Limiter would otherwise remember the last one.
  const state = new URL(`../.wrangler/${name}`, import.meta.url).pathname;
  await rm(state, { recursive: true, force: true });
  const args = ["wrangler", "dev", "--port", String(PORT), "--ip", "127.0.0.1", "--inspector-port", "0", "--persist-to", state];
  for (const [k, v] of Object.entries(vars)) args.push("--var", `${k}:${v}`);
  const dev = spawn("npx", args, { cwd: new URL("..", import.meta.url).pathname, stdio: ["ignore", "pipe", "pipe"], detached: true });
  dev.out = "";
  const ready = await new Promise((resolve) => {
    dev.stdout.on("data", (d) => { dev.out += d; if (/Ready on/.test(dev.out)) resolve(true); });
    dev.stderr.on("data", (d) => { dev.out += d; });
    setTimeout(() => resolve(false), 40000);
  });
  if (!ready) { console.log("wrangler dev did not start:\n" + dev.out.slice(-2000)); stopDev(dev); process.exit(1); }
  return dev;
}

function stopDev(dev) {
  try { process.kill(-dev.pid, "SIGTERM"); } catch {}
  return new Promise((r) => { if (dev.exitCode !== null) return r(); dev.on("exit", r); setTimeout(r, 5000); });
}

unitAddrKey();
let dev = await startDev("quick-state", {
  QUICK: "on", CREATE_LIMIT_PER_MIN: "200", LISTING_TTL_S: String(TTL_S), QUICK_OFF_POOLS: "t-off-r6",
});
try {
  for (const section of [listing, picking, freshness, racesAndMoves, mergeAndStatus, credentialsAndJoins, bansAndLimits, poolOff]) {
    await section();
  }
} catch (e) { failures++; console.log("ERROR", e); console.log("--- wrangler output tail ---\n" + dev.out.slice(-1500)); }
await stopDev(dev);
await sleep(500);
dev = await startDev("quick-state-off", { QUICK: "off", CREATE_LIMIT_PER_MIN: "200" });
try { await quickOff(); } catch (e) { failures++; console.log("ERROR", e); console.log("--- wrangler output tail ---\n" + dev.out.slice(-1500)); }
await stopDev(dev);
console.log(failures ? `---- ${failures} failures` : "---- all passed");
setTimeout(() => process.exit(failures ? 1 : 0), 300);
