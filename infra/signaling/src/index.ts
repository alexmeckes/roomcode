// roomcode signaling Worker. Routes:
//   GET  /                      health
//   WS   /create                host opens a room; server replies {t:"created", code, peer:1, ice, peers, listed, relay}
//   WS   /join/<CODE>           guest joins;       server replies {t:"joined",  code, peer:N, ice, peers, listed, relay}
//   WS   /quick?pool=P1[&pool=P2&pool=P3]&avoid=C1,C2&follow=C   seats a guest at the best listed table
//                               (an ordinary "joined"), or refuses no_public_room / quick_off
//   WS   /quick?...&peek=1&merge=<CODE>   takes no seat; refuses seat_found or no_public_room
//   WS   /resume/<CODE>?peer=N&token=T   takes a seat back after a dropped connection; replies {t:"resumed", ...}
//                               with the fields of "created". T is the `resume` field of the peer's
//                               created/joined frame, present when the host created with /create?resume=1
//   WS   /status/<CODE>         refuses host_ok, host_away, host_left or no_such_room
// Then JSON messages: offer/answer/ice relayed by "to" with "from" added; leave; kick (host only); ping;
// listing (host of a listed room). The host hears {t:"peer_joined", peer, ice} with the joiner's ICE list
// (again when that guest resumes), guests hear {t:"host_away"} while a dropped host may still resume and
// {t:"host_back"} when it has. In a resumable room the host answers a peer_left with {t:"gone", peer}
// once that guest has left the game itself; until then its seat stays taken. "resumed" lists such
// guests in `away`.
// Refusals arrive as a message on an accepted socket, {t:"error", reason}, then a close 4004 with the
// same reason: the Godot client cannot read an HTTP status from a failed upgrade, but it can read a reason.
//   reasons: no_such_room, host_left, room_full, rate_limited, banned, no_relay,
//            no_public_room, quick_off, seat_found, host_ok, host_away
// /create?max=N caps the room (default 8, 2..64). /create?pool=P lists it for Quick Play (pool matches
// ^[a-z0-9-]{1,40}$, else 400; max capped at 8), with &plat=web|desk and &from=<old code> (kept only when
// the old room vouches for the caller). Per-address limits a minute: 30 creates, 6 listed creates,
// 120 joins (and /status), 60 /quick; an IPv6 address counts by its /64.
// /create?app=<key> attributes the room to an app key for metering and its Quick Play directory;
// TURN_APPS limits relay credentials to registered keys. GET /usage?app=<key> reads that key's session-hours for the last three months (the key is the only
// credential for now).
import { addrKey } from "./addr";

export { Room } from "./room";
export { Limiter } from "./limiter";
export { Usage } from "./usage";
export { Directory } from "./directory";

export interface Env {
  ROOMS: DurableObjectNamespace;
  LIMITER: DurableObjectNamespace;
  USAGE: DurableObjectNamespace;
  DIRECTORY: DurableObjectNamespace;
  TURN_KEY_ID?: string;
  TURN_KEY_API_TOKEN?: string;
  CREATE_LIMIT_PER_MIN?: string;
  JOIN_LIMIT_PER_MIN?: string;
  QUICK?: string;                       // "on" turns Quick Play on
  QUICK_OFF_POOLS?: string;             // comma-separated pools that stay off
  PUBLIC_RELAY?: string;                // "0" stops forcing relay at open tables
  LISTING_TTL_S?: string;               // a Directory row's lifetime without a beat
  QUICK_LIMIT_PER_MIN?: string;
  PUBLIC_CREATE_LIMIT_PER_MIN?: string;
  TURN_TTL_S?: string;
  TURN_APPS?: string;                   // "key:perDay,...": the app keys that get TURN; empty = every room
  HOST_GRACE_S?: string;                // how long a dropped host may take to resume its room
  TURN_API?: string;                    // tests: where to ask for TURN credentials instead of Cloudflare
}

/** Accept the socket, say why, close. */
export function wsError(reason: string): Response {
  const pair = new WebSocketPair();
  const [client, server] = [pair[0], pair[1]];
  server.accept();
  try { server.send(JSON.stringify({ t: "error", reason })); } catch {}
  try { server.close(4004, reason); } catch {}
  return new Response(null, { status: 101, webSocket: client });
}

/** Quick Play is on for this pool: QUICK=on and the pool is not in QUICK_OFF_POOLS. */
export function quickOn(env: Env, pool: string): boolean {
  return env.QUICK === "on" && !(env.QUICK_OFF_POOLS ?? "").split(",").map((s) => s.trim()).includes(pool);
}

export function directory(env: Env, app: string): DurableObjectStub {
  return env.DIRECTORY.get(env.DIRECTORY.idFromName(app));
}

async function limited(env: Env, req: Request, what: string, limit: number): Promise<boolean> {
  const ip = addrKey(req.headers.get("CF-Connecting-IP") ?? "local");
  const stub = env.LIMITER.get(env.LIMITER.idFromName(ip));
  const res = await stub.fetch(`https://limiter/hit?key=${what}&limit=${limit}&window=60`);
  return res.status === 429;
}

const ALPHABET = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ"; // no 0/O/1/I
const CODE_LEN = 6;
const POOL_RE = /^[a-z0-9-]{1,40}$/;
const LISTED_MAX = 8;
const MAX_POOLS = 3;
const MAX_AVOID = 8;
const MAX_TRIES = 3;

function randomCode(): string {
  const bytes = new Uint8Array(CODE_LEN);
  crypto.getRandomValues(bytes);
  let s = "";
  for (const b of bytes) s += ALPHABET[b % ALPHABET.length];
  return s;
}

function normalizeCode(raw: string): string | null {
  const c = raw.toUpperCase().replace(/O/g, "0").replace(/I/g, "1");
  const fixed = c.replace(/0/g, "O").replace(/1/g, "I"); // not in alphabet; reject below
  if (fixed.length !== CODE_LEN) return null;
  for (const ch of c) if (!ALPHABET.includes(ch)) return null;
  return c;
}

/** The caller's continent from the edge, passed on explicitly so the Room never depends on
 * request.cf surviving a forward. */
function continent(req: Request): string {
  const c = String((req as any).cf?.continent ?? "");
  return /^[A-Z]{2}$/.test(c) ? c : "";
}

async function post(stub: DurableObjectStub, path: string, body: unknown): Promise<any> {
  const res = await stub.fetch(`https://directory${path}`, { method: "POST", body: JSON.stringify(body) });
  return res.json();
}

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

export default {
  async fetch(req: Request, env: Env): Promise<Response> {
    const url = new URL(req.url);
    const q = url.searchParams;
    if (url.pathname === "/") return new Response("roomcode signaling ok\n");
    if (url.pathname === "/usage") {
      const app = (q.get("app") ?? "").slice(0, 64);
      if (!app) return new Response("app key required", { status: 400 });
      const stub = env.USAGE.get(env.USAGE.idFromName(app));
      return stub.fetch("https://usage/get");
    }

    const upgrade = req.headers.get("Upgrade");
    if (url.pathname === "/create") {
      if (upgrade !== "websocket") return new Response("expected websocket", { status: 426 });
      const pool = q.get("pool") ?? "";
      if (pool && !POOL_RE.test(pool)) return new Response("bad pool", { status: 400 });
      if (await limited(env, req, "create", Number(env.CREATE_LIMIT_PER_MIN ?? 30))) return wsError("rate_limited");
      // QUICK=off, or the pool switched off: the room is created unlisted.
      const listed = pool !== "" && quickOn(env, pool);
      if (listed && await limited(env, req, "public", Number(env.PUBLIC_CREATE_LIMIT_PER_MIN ?? 6))) return wsError("rate_limited");
      let max = Math.min(64, Math.max(2, Number(q.get("max") ?? 8) || 8));
      if (listed) max = Math.min(max, LISTED_MAX);
      const app = encodeURIComponent((q.get("app") ?? "anonymous").slice(0, 64));
      let extra = q.get("resume") === "1" ? "&resume=1" : "";
      if (listed) {
        const plat = q.get("plat") === "web" ? "web" : "desk";
        extra += `&pool=${pool}&plat=${plat}&geo=${continent(req)}`;
        // `from` regroups the old table's followers here, so only a member of that table may claim it.
        const from = normalizeCode(q.get("from") ?? "");
        if (from) {
          const old = env.ROOMS.get(env.ROOMS.idFromName(from));
          const vouch = await old.fetch(new Request(`https://room/vouch?code=${from}`, req));
          if (vouch.status === 200) extra += `&from=${from}`;
        }
      }
      // Pick a code whose room is not currently open. Collisions are rare (32^6); retry a few times.
      for (let attempt = 0; attempt < 5; attempt++) {
        const code = randomCode();
        const stub = env.ROOMS.get(env.ROOMS.idFromName(code));
        const res = await stub.fetch(new Request(`https://room/create?code=${code}&max=${max}&app=${app}${extra}`, req));
        if (res.status !== 409) return res;
      }
      return new Response("could not allocate a room code", { status: 503 });
    }

    if (url.pathname === "/quick") {
      if (upgrade !== "websocket") return new Response("expected websocket", { status: 426 });
      const asked = q.getAll("pool").slice(0, MAX_POOLS);
      if (!asked.length || !asked.every((p) => POOL_RE.test(p))) return new Response("bad pool", { status: 400 });
      if (await limited(env, req, "quick", Number(env.QUICK_LIMIT_PER_MIN ?? 60))) return wsError("rate_limited");
      const pools = asked.filter((p) => quickOn(env, p));
      if (!pools.length) return wsError("quick_off");
      const app = (q.get("app") ?? "anonymous").slice(0, 64);
      const dir = directory(env, app);
      const geo = continent(req);
      const avoid = (q.get("avoid") ?? "").split(",").slice(0, MAX_AVOID)
        .map(normalizeCode).filter((c): c is string => !!c);
      if (q.get("peek") === "1") {
        const merge = normalizeCode(q.get("merge") ?? "") ?? undefined;
        const r = await post(dir, "/pick", { pools, avoid, merge, peek: true, geo, slept: 0 });
        return wsError(r.code ? "seat_found" : "no_public_room");
      }
      const follow = normalizeCode(q.get("follow") ?? "") ?? undefined;
      let slept = 0;
      let tries = 0;
      while (tries < MAX_TRIES) {
        const r = await post(dir, "/pick", { pools, avoid, follow, geo, slept });
        if (r.wait_ms) { await sleep(r.wait_ms); slept += r.wait_ms; continue; }   // the Directory stops at 3 s in all
        if (!r.code) break;
        tries++;
        const room = env.ROOMS.get(env.ROOMS.idFromName(r.code));
        const res = await room.fetch(new Request(`https://room/join?code=${r.code}&strict=1`, req));
        if (res.status === 101) return res;                                         // the client reads an ordinary "joined"
        avoid.push(r.code);
        const why = await res.text();
        if (why === "host_left" || why === "no_such_room" || why === "host_away") await post(dir, "/drop", { code: r.code });
      }
      return wsError("no_public_room");
    }

    const m = url.pathname.match(/^\/join\/([A-Za-z0-9]+)$/);
    if (m) {
      if (upgrade !== "websocket") return new Response("expected websocket", { status: 426 });
      const code = normalizeCode(m[1]);
      if (!code) return new Response("bad room code", { status: 400 });
      if (await limited(env, req, "join", Number(env.JOIN_LIMIT_PER_MIN ?? 120))) return wsError("rate_limited");
      const stub = env.ROOMS.get(env.ROOMS.idFromName(code));
      return stub.fetch(new Request(`https://room/join?code=${code}`, req));
    }

    const r = url.pathname.match(/^\/resume\/([A-Za-z0-9]+)$/);
    if (r) {
      if (upgrade !== "websocket") return new Response("expected websocket", { status: 426 });
      const code = normalizeCode(r[1]);
      if (!code) return new Response("bad room code", { status: 400 });
      if (await limited(env, req, "join", Number(env.JOIN_LIMIT_PER_MIN ?? 120))) return wsError("rate_limited");
      const stub = env.ROOMS.get(env.ROOMS.idFromName(code));
      const token = encodeURIComponent(q.get("token") ?? "");
      return stub.fetch(new Request(`https://room/resume?code=${code}&peer=${Number(q.get("peer"))}&token=${token}`, req));
    }

    const s = url.pathname.match(/^\/status\/([A-Za-z0-9]+)$/);
    if (s) {
      if (upgrade !== "websocket") return new Response("expected websocket", { status: 426 });
      const code = normalizeCode(s[1]);
      if (!code) return new Response("bad room code", { status: 400 });
      if (await limited(env, req, "join", Number(env.JOIN_LIMIT_PER_MIN ?? 120))) return wsError("rate_limited");
      const stub = env.ROOMS.get(env.ROOMS.idFromName(code));
      return wsError(await (await stub.fetch(`https://room/status?code=${code}`)).text());
    }

    return new Response("not found", { status: 404 });
  },
};
