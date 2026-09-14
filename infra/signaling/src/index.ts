// netkit signaling Worker. Routes:
//   GET  /                      health
//   WS   /create                host opens a room; server replies {t:"created", code, peer:1, ice, peers}
//   WS   /join/<CODE>           guest joins;       server replies {t:"joined",  code, peer:N, ice, peers}
// Then JSON messages: offer/answer/ice relayed by "to" with "from" added; leave; kick (host only); ping.
export { Room } from "./room";

export interface Env {
  ROOMS: DurableObjectNamespace;
  TURN_KEY_ID?: string;
  TURN_KEY_API_TOKEN?: string;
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
    if (url.pathname === "/") return new Response("netkit signaling ok\n");

    const upgrade = req.headers.get("Upgrade");
    if (url.pathname === "/create") {
      if (upgrade !== "websocket") return new Response("expected websocket", { status: 426 });
      // Pick a code whose room is not currently open. Collisions are rare (32^6); retry a few times.
      for (let attempt = 0; attempt < 5; attempt++) {
        const code = randomCode();
        const stub = env.ROOMS.get(env.ROOMS.idFromName(code));
        const res = await stub.fetch(new Request(`https://room/create?code=${code}`, req));
        if (res.status !== 409) return res;
      }
      return new Response("could not allocate a room code", { status: 503 });
    }

    const m = url.pathname.match(/^\/join\/([A-Za-z0-9]+)$/);
    if (m) {
      if (upgrade !== "websocket") return new Response("expected websocket", { status: 426 });
      const code = normalizeCode(m[1]);
      if (!code) return new Response("bad room code", { status: 400 });
      const stub = env.ROOMS.get(env.ROOMS.idFromName(code));
      return stub.fetch(new Request(`https://room/join?code=${code}`, req));
    }

    return new Response("not found", { status: 404 });
  },
};
