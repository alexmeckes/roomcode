// roomcode signaling Worker. Routes:
//   GET  /                      health
//   WS   /create                host opens a room; server replies {t:"created", code, peer:1, ice, peers}
//   WS   /join/<CODE>           guest joins;       server replies {t:"joined",  code, peer:N, ice, peers}
// Then JSON messages: offer/answer/ice relayed by "to" with "from" added; leave; kick (host only); ping.
// Refusals arrive as a message on an accepted socket, {t:"error", reason}, then a close: the Godot
// client cannot read an HTTP status from a failed upgrade, but it can read a reason.
//   reasons: no_such_room, host_left, room_full, rate_limited
// /create?max=N caps the room (default 8, 2..64). Per-IP limits: 30 creates and 120 joins a minute.
// /create?app=<key> attributes the room to an app key for metering; GET /usage?app=<key> reads
// that key's session-hours for the last three months (the key is the only credential for now).
export { Room } from "./room";
export { Limiter } from "./limiter";
export { Usage } from "./usage";

export interface Env {
  ROOMS: DurableObjectNamespace;
  LIMITER: DurableObjectNamespace;
  USAGE: DurableObjectNamespace;
  TURN_KEY_ID?: string;
  TURN_KEY_API_TOKEN?: string;
  CREATE_LIMIT_PER_MIN?: string;
  JOIN_LIMIT_PER_MIN?: string;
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

async function limited(env: Env, req: Request, what: string, limit: number): Promise<boolean> {
  const ip = req.headers.get("CF-Connecting-IP") ?? "local";
  const stub = env.LIMITER.get(env.LIMITER.idFromName(ip));
  const res = await stub.fetch(`https://limiter/hit?key=${what}&limit=${limit}&window=60`);
  return res.status === 429;
}

const ALPHABET = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ"; // no 0/O/1/I
const CODE_LEN = 6;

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

export default {
  async fetch(req: Request, env: Env): Promise<Response> {
    const url = new URL(req.url);
    if (url.pathname === "/") return new Response("roomcode signaling ok\n");
    if (url.pathname === "/usage") {
      const app = (url.searchParams.get("app") ?? "").slice(0, 64);
      if (!app) return new Response("app key required", { status: 400 });
      const stub = env.USAGE.get(env.USAGE.idFromName(app));
      return stub.fetch("https://usage/get");
    }

    const upgrade = req.headers.get("Upgrade");
    if (url.pathname === "/create") {
      if (upgrade !== "websocket") return new Response("expected websocket", { status: 426 });
      if (await limited(env, req, "create", Number(env.CREATE_LIMIT_PER_MIN ?? 30))) return wsError("rate_limited");
      const max = Math.min(64, Math.max(2, Number(url.searchParams.get("max") ?? 8) || 8));
      const app = encodeURIComponent((url.searchParams.get("app") ?? "anonymous").slice(0, 64));
      // Pick a code whose room is not currently open. Collisions are rare (32^6); retry a few times.
      for (let attempt = 0; attempt < 5; attempt++) {
        const code = randomCode();
        const stub = env.ROOMS.get(env.ROOMS.idFromName(code));
        const res = await stub.fetch(new Request(`https://room/create?code=${code}&max=${max}&app=${app}`, req));
        if (res.status !== 409) return res;
      }
      return new Response("could not allocate a room code", { status: 503 });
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

    return new Response("not found", { status: 404 });
  },
};
