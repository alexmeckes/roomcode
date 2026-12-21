// One Durable Object per room code. Uses the WebSocket Hibernation API so an idle room costs nothing.
// Peer ids follow Godot's MultiplayerPeer convention: the host is 1, guests are 2, 3, ...
// A room created with a pool is an open table (Quick Play): the Directory lists it while its host
// beats, joins are checked against bans, relay and (for /quick's strict joins) the host's beat and
// pending sockets, and addresses are kept only as salted hashes that die with the room.
// A room whose host asked for it (/create?resume=1) outlives a dropped signaling connection: every
// peer gets a token with its created/joined frame, /resume takes its seat back with it, and a host
// that vanished without closing its socket has HOST_GRACE_S to do so before the room closes. A guest
// without a socket may still be in the game, so it keeps its seat until the host says {t:"gone", peer}.
import { wsError, quickOn, directory, type Env } from "./index";
import { addrHash } from "./addr";
import { turnCap } from "./turn";
import { monthKey } from "./usage";

interface Meta {
  code: string;
  next: number;
  open: boolean;          // the room is alive; false once the host left
  created: number;
  max: number;
  app: string;            // app key for metering ("anonymous" when none)
  activeSince?: number;   // set while two or more peers are connected
  accum: number;          // seconds with two or more peers, not yet reported
  secret?: string;        // set when the host can resume: peers' resume tokens derive from it
  hostGoneAt?: number;    // set while a dropped host may still come back
  kicked?: number[];      // peer ids whose token no longer works, at most MAX_KICKED
  away?: Record<string, string>;   // resumable rooms: guests without a socket whose seat the host has not
                                   // released with "gone" (they may still be playing): peer -> address hash
  // Open tables. `salt` is set when the room was created listed and stays when two timeout leaves
  // delist it, so its bans, relay and host checks hold while it plays on as a private room.
  listed?: boolean;       // in the Directory
  pool?: string;
  from?: string;          // the old table this one regroups (vouched at create)
  plat?: "web" | "desk";
  geo?: string;           // the host's continent
  listingOpen?: boolean;  // the host's listing: may strangers come in now
  stage?: string;
  relay?: boolean;        // set once at create: guests must relay
  salt?: string;
  bans?: string[];        // address hashes, at most MAX_BANS
  members?: string[];     // address hashes that ever joined, at most MAX_MEMBERS
  timeouts?: [string, number][];   // [hash, ms] of guests' leave{why:"timeout"}
}

interface Attachment {
  peer: number;
  gone?: boolean;
  ih?: string;            // open tables: the address hash
  at?: number;            // open tables: the join time
  beat?: number;          // open tables, host: the last listing (or the create)
}

const EMPTY_ROOM_TTL_MS = 5 * 60 * 1000;
const MAX_MESSAGE_BYTES = 16 * 1024;   // an SDP offer is a few KB
const MAX_MESSAGES_PER_S = 60;         // ICE trickle is a burst of a dozen; this is a flood
const HOST_AWAY_MS = 7000;             // a strict join and /status call a host away past this beat age
const PENDING_MS = 20000;              // one address, one socket still connecting at a time
const TIMEOUT_WINDOW_MS = 5 * 60 * 1000;
const FORWARD_MS = 1000;               // at most one Directory beat a second
const MAX_BANS = 32;
const TURN_FETCH_TIMEOUT_MS = 3000;   // the TURN credential request; past it, STUN only
const MAX_MEMBERS = 16;
const MAX_KICKED = 64;
const STAGE_RE = /^[a-z_]{1,12}$/;

export class Room {
  private rate = new Map<number, { s: number; n: number }>();   // per peer, this second
  private lastFwd = 0;   // the last Directory beat; memory is enough (an evicted room has been idle far longer)

  constructor(private state: DurableObjectState, private env: Env) {}

  private async meta(): Promise<Meta | undefined> {
    return this.state.storage.get<Meta>("meta");
  }

  private sockets(): Attachment[] {
    return this.state
      .getWebSockets()
      .map((ws) => ws.deserializeAttachment() as Attachment | null)
      .filter((a): a is Attachment => !!a && !a.gone);
  }

  /** Players in the game as far as this room knows: connected here, or only cut off from here. */
  private seated(meta: Meta): number {
    return this.peerIds().length + Object.keys(meta.away ?? {}).length + (meta.hostGoneAt ? 1 : 0);
  }

  private peerIds(): number[] {
    return this.sockets().map((a) => a.peer).sort((a, b) => a - b);
  }

  private send(peer: number, msg: unknown): void {
    const data = JSON.stringify(msg);
    for (const ws of this.state.getWebSockets(`peer:${peer}`)) {
      try { ws.send(data); } catch {}
    }
  }

  private broadcast(msg: unknown, except?: number): void {
    const data = JSON.stringify(msg);
    for (const ws of this.state.getWebSockets()) {
      const p = (ws.deserializeAttachment() as Attachment | null)?.peer;
      if (p === except) continue;
      try { ws.send(data); } catch {}
    }
  }

  // A stalled credential request falls back to STUN: a listed room is then created relay:false, and a join
  // at a relay table is refused no_relay, instead of every create and join waiting on the API.
  private async iceServers(app: string): Promise<unknown[]> {
    const stun = [{ urls: ["stun:stun.cloudflare.com:3478"] }];
    const id = this.env.TURN_KEY_ID;
    const token = this.env.TURN_KEY_API_TOKEN;
    if (!id || !token) return stun;
    try {
      if (!(await this.mayRelay(app))) return stun;
      const res = await fetch(`${this.env.TURN_API ?? "https://rtc.live.cloudflare.com"}/v1/turn/keys/${id}/credentials/generate-ice-servers`, {
        method: "POST",
        headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
        body: JSON.stringify({ ttl: Number(this.env.TURN_TTL_S ?? 14400) }),
        signal: AbortSignal.timeout(TURN_FETCH_TIMEOUT_MS),   // a slow API must not stall creates and joins
      });
      if (!res.ok) return stun;
      const json = (await res.json()) as { iceServers?: unknown[] };
      return json.iceServers ?? stun;
    } catch {
      return stun;
    }
  }

  /** Relayed traffic is billed to this deployment, so TURN_APPS says whose rooms get credentials. */
  private async mayRelay(app: string): Promise<boolean> {
    const cap = turnCap(this.env.TURN_APPS, app);
    if (cap === Infinity) return true;
    if (cap <= 0) return false;
    const usage = this.env.USAGE.get(this.env.USAGE.idFromName(app));
    if ((await usage.fetch(`https://usage/turn?cap=${cap}`, { method: "POST" })).ok) return true;
    console.warn(`TURN credentials for app "${app}" passed ${cap} today; STUN only until midnight UTC (TURN_APPS)`);
    return false;
  }

  async fetch(req: Request): Promise<Response> {
    const url = new URL(req.url);
    const q = url.searchParams;
    const code = q.get("code") ?? "";
    let meta = await this.meta();
    let peer: number;
    let ice: unknown[];
    let att: Attachment;
    let pair: WebSocket[];

    if (url.pathname === "/vouch") {
      // A /create with from=<this code> asks whether the caller sat at this table and was not removed.
      const ih = meta?.salt ? await addrHash(meta.salt, clientIp(req)) : "";
      const yes = !!ih && !!meta?.members?.includes(ih) && !meta?.bans?.includes(ih);
      return new Response(yes ? "yes" : "no", { status: yes ? 200 : 403 });
    }
    if (url.pathname === "/status") {
      if (!meta) return new Response("no_such_room");
      if (!meta.open) return new Response("host_left");
      if (!this.host()) return new Response(meta.hostGoneAt ? "host_away" : "host_left");
      return new Response(meta.salt && this.hostAway(meta) ? "host_away" : "host_ok");
    }

    if (url.pathname === "/create") {
      if (meta?.open && (meta.hostGoneAt || this.state.getWebSockets("host").length > 0)) {
        return new Response("room code in use", { status: 409 });
      }
      // Fresh room (or reuse of a dead one): close any stragglers.
      for (const ws of this.state.getWebSockets()) { try { ws.close(4001, "room reset"); } catch {} }
      const max = Math.min(64, Math.max(2, Number(q.get("max") ?? 8) || 8));
      const app = decodeURIComponent(q.get("app") ?? "anonymous");
      const now = Date.now();
      meta = { code, next: 2, open: true, created: now, max, app, accum: 0 };
      if (q.get("resume") === "1") meta.secret = randomHex(16);
      att = { peer: 1 };
      const pool = q.get("pool");
      if (pool) {
        // The front Worker passes a pool only when the room is listed.
        const salt = randomHex(16);
        const ih = await addrHash(salt, clientIp(req));
        Object.assign(meta, {
          listed: true, pool, from: q.get("from") || undefined, plat: q.get("plat") === "web" ? "web" : "desk",
          geo: q.get("geo") ?? "", listingOpen: true, stage: "warmup", relay: false, salt,
          bans: [], members: [ih], timeouts: [],
        });
        att = { peer: 1, ih, at: now, beat: now };
      }
      await this.state.storage.put("meta", meta);
      await this.state.storage.deleteAlarm();
      peer = 1;
      pair = this.accept(peer, att);
      ice = await this.iceServers(app);
      if (pool) {
        meta = (await this.meta())!;
        meta.relay = this.env.PUBLIC_RELAY !== "0" && hasTurn(ice);
        await this.state.storage.put("meta", meta);
        await this.putRow(meta, true);   // before "created", so a second presser finds this table
      }
    } else if (url.pathname === "/join") {
      const strict = q.get("strict") === "1";   // /quick: every refusal is a 409 with the reason
      const ih = meta?.salt ? await addrHash(meta.salt, clientIp(req)) : undefined;
      let why = this.refusal(meta, ih, strict);
      if (!why) {
        // An open table relays, so the joiner's ICE list decides whether it may come in.
        ice = await this.iceServers(meta!.app);
        meta = await this.meta();   // another join may have landed during the fetch
        why = this.refusal(meta, ih, strict, ice);
      }
      if (why) return strict ? new Response(why, { status: 409 }) : wsError(why);
      peer = meta!.next++;
      att = ih ? { peer, ih, at: Date.now() } : { peer };
      pair = this.accept(peer, att);
      if (ih) this.addMember(meta!, ih);
      await this.state.storage.put("meta", meta);
    } else if (url.pathname === "/resume") {
      peer = Number(q.get("peer"));
      const given = q.get("token") ?? "";
      const token = meta?.secret ? await resumeToken(meta.secret, peer) : "";
      const ih = meta?.salt ? await addrHash(meta.salt, clientIp(req)) : undefined;
      let ok = !!token && given === token && this.mayResume(meta, peer);
      if (ok) {
        ice = await this.iceServers(meta!.app);
        meta = await this.meta();   // the room may have closed, or this peer been kicked, during the fetch
        ok = this.mayResume(meta, peer);
      }
      if (!ok || !meta) return wsError("no_such_room");
      // After a network change the old socket can still look open from here: this one replaces it.
      for (const ws of this.state.getWebSockets(`peer:${peer}`)) {
        const a = ws.deserializeAttachment() as Attachment | null;
        if (a) ws.serializeAttachment({ ...a, gone: true } as Attachment);
        try { ws.close(4006, "resumed"); } catch {}
      }
      const now = Date.now();
      att = { peer, ...(ih && { ih, at: 0 }), ...(peer === 1 && { beat: now }) };   // at 0: not a new arrival
      pair = this.accept(peer, att);
      if (ih) this.addMember(meta, ih);
      if (meta.away) delete meta.away[peer];
      if (peer === 1) {
        meta.hostGoneAt = undefined;
        await this.state.storage.deleteAlarm();
      }
      await this.state.storage.put("meta", meta);
      if (peer === 1) {
        this.broadcast({ t: "host_back" }, 1);
        await this.putRow(meta, true);
      }
    } else {
      return new Response("not found", { status: 404 });
    }

    const peers = this.peerIds();
    const listed = !!meta!.listed;
    const relay = !!meta!.relay;
    const [client, server] = pair!;
    const t = url.pathname === "/resume" ? "resumed" : peer === 1 ? "created" : "joined";
    const resume = meta!.secret ? await resumeToken(meta!.secret, peer) : undefined;
    const away = t === "resumed" ? Object.keys(meta!.away ?? {}).map(Number) : undefined;
    server.send(JSON.stringify({ t, code, peer, ice: ice!, peers, listed, relay, resume, away }));
    if (peer !== 1) {
      // The joiner's own list: the host builds that guest's connection from it, so a table older
      // than the TURN credential lifetime still relays new guests.
      this.send(1, { t: "peer_joined", peer, ice: ice! });
      if (listed) this.state.waitUntil(this.putRow(meta!, false));
    }
    await this.account();

    return new Response(null, { status: 101, webSocket: client });
  }

  /** A new peer's socket pair, the server end accepted for hibernation. */
  private accept(peer: number, att: Attachment): WebSocket[] {
    const pair = new WebSocketPair();
    const [client, server] = [pair[0], pair[1]];
    this.state.acceptWebSocket(server, [`peer:${peer}`, peer === 1 ? "host" : "guest"]);
    server.serializeAttachment(att);
    return [client, server];
  }

  private host(): Attachment | undefined {
    return this.sockets().find((a) => a.peer === 1);
  }

  /** An open table's host closed its listing, or its game loop stopped beating. */
  private hostAway(meta: Meta): boolean {
    return !meta.listingOpen || Date.now() - (this.host()?.beat ?? 0) > HOST_AWAY_MS;
  }

  /** Why this join is refused, in order, or null. Without `ice` (before the fetch) the relay check waits. */
  private refusal(meta: Meta | undefined, ih: string | undefined, strict: boolean, ice?: unknown[]): string | null {
    if (!meta || !meta.open) return "no_such_room";
    if (!this.host()) return meta.hostGoneAt ? "host_away" : "host_left";
    if (strict && !meta.listed) return "no_such_room";   // not an open table (any more)
    if (meta.salt) {
      if (ih && meta.bans?.includes(ih)) return "banned";
      if (ice && meta.relay && !hasTurn(ice)) return "no_relay";
      if (strict && this.hostAway(meta)) return "host_away";
      const now = Date.now();
      if (strict && this.sockets().some((a) => a.peer !== 1 && a.ih === ih && now - (a.at ?? 0) < PENDING_MS)) return "pending";
    }
    if (this.seated(meta) >= (meta.max ?? 8)) return "room_full";
    return null;
  }

  /** A peer with the right token may have its seat back: the room is open and nobody removed it. An
   * address ban is for arrivals; somebody else behind that address (the host, even) keeps their seat. */
  private mayResume(meta: Meta | undefined, peer: number): boolean {
    return !!meta?.open && !meta.kicked?.includes(peer);
  }

  private addMember(meta: Meta, ih: string): void {
    const members = meta.members ?? [];
    if (!members.includes(ih)) {
      if (members.length >= MAX_MEMBERS) {
        // Forget the oldest address no longer at the table; the table seats at most 8.
        const here = new Set(this.sockets().map((a) => a.ih));
        members.splice(Math.max(0, members.findIndex((h) => !here.has(h))), 1);
      }
      members.push(ih);
    }
    meta.members = members;
  }

  /** Upsert this table's Directory row. `beat` only from the create and the host's listing. */
  private async putRow(meta: Meta, beat: boolean): Promise<void> {
    if (!meta.listed || !quickOn(this.env, meta.pool ?? "")) return;
    if (beat) this.lastFwd = Date.now();
    const row = {
      code: meta.code, pool: meta.pool, max: meta.max, peers: this.seated(meta), open: !!meta.listingOpen,
      stage: meta.stage, plat: meta.plat, geo: meta.geo, from: meta.from, created: meta.created,
    };
    try {
      await directory(this.env, meta.app).fetch("https://directory/put", { method: "POST", body: JSON.stringify({ row, beat }) });
    } catch {}
  }

  private async dropRow(meta: Meta): Promise<void> {
    try {
      await directory(this.env, meta.app).fetch("https://directory/drop", { method: "POST", body: JSON.stringify({ code: meta.code }) });
    } catch {}
  }

  /** A session-hour is a room with at least two peers connected, prorated by the second. */
  private async account(closing = false): Promise<void> {
    const meta = await this.meta();
    if (!meta) return;
    const n = this.seated(meta);
    const now = Date.now();
    if (n >= 2 && !meta.activeSince) meta.activeSince = now;
    if ((n < 2 || closing) && meta.activeSince) { meta.accum += (now - meta.activeSince) / 1000; meta.activeSince = undefined; }
    if (closing) {
      const stub = this.env.USAGE.get(this.env.USAGE.idFromName(meta.app ?? "anonymous"));
      try { await stub.fetch(`https://usage/add?month=${monthKey()}&seconds=${Math.round(meta.accum)}&rooms=1`, { method: "POST" }); } catch {}
      meta.accum = 0;
    }
    await this.state.storage.put("meta", meta);
  }

  async webSocketMessage(ws: WebSocket, message: string | ArrayBuffer): Promise<void> {
    if (typeof message !== "string" || message.length > MAX_MESSAGE_BYTES) return;
    const att = ws.deserializeAttachment() as Attachment | null;
    const from = att?.peer;
    if (!att || from === undefined) return;
    if (this.flooding(from)) {
      try { ws.send(JSON.stringify({ t: "kicked", reason: "flood" })); } catch {}
      await this.revoke(from);
      await this.onGone(ws);
      try { ws.close(4005, "flood"); } catch {}
      return;
    }
    let d: any;
    try { d = JSON.parse(message); } catch { return; }
    switch (d?.t) {
      case "offer":
      case "answer":
      case "ice": {
        const to = Number(d.to);
        if (!Number.isInteger(to) || to === from) return;
        this.send(to, { ...d, from });
        return;
      }
      case "ping":
        ws.send(JSON.stringify({ t: "pong", peers: this.peerIds() }));
        return;
      case "listing": {
        // The host's beat: may strangers come in now, and the table's stage. A private room ignores it.
        if (from !== 1 || typeof d.open !== "boolean" || typeof d.stage !== "string" || !STAGE_RE.test(d.stage)) return;
        const meta = await this.meta();
        if (!meta?.salt) return;
        const now = Date.now();
        ws.serializeAttachment({ ...(ws.deserializeAttachment() as Attachment), beat: now });
        if (meta.listingOpen !== d.open || meta.stage !== d.stage) {
          meta.listingOpen = d.open;
          meta.stage = d.stage;
          await this.state.storage.put("meta", meta);
        }
        // A change inside the second rides on the next beat; the Room's own join checks read Meta meanwhile.
        if (now - this.lastFwd >= FORWARD_MS) await this.putRow(meta, true);
        return;
      }
      case "leave":
        if (d.why === "timeout" && from !== 1) await this.timedOut(att);
        ws.close(1000, "leave");
        return;
      case "kick": {
        if (from !== 1) return;
        const target = Number(d.peer);
        const targets = this.state.getWebSockets(`peer:${target}`);
        if (d.ban === true) {
          // Open tables only: the address hash cannot come back to this table until it closes.
          const meta = await this.meta();
          if (meta?.salt) {
            const hashes = targets.map((s) => (s.deserializeAttachment() as Attachment | null)?.ih);
            for (const ih of [...hashes, meta.away?.[target]]) {
              if (!ih) continue;
              meta.bans = [...(meta.bans ?? []).filter((h) => h !== ih), ih].slice(-MAX_BANS);
              meta.members = (meta.members ?? []).filter((h) => h !== ih);
            }
            await this.state.storage.put("meta", meta);
          }
        }
        await this.revoke(target);
        for (const s of targets) {
          // Clients close themselves on "kicked"; a server-initiated close alone does not complete the
          // handshake reliably in the local runtime, so the message is the contract.
          try { s.send(JSON.stringify({ t: "kicked" })); } catch {}
          await this.onGone(s);
          try { s.close(4000, "kicked"); } catch {}
        }
        return;
      }
      case "gone": {
        // The host's word that a guest without a socket has left the game too: its seat is free.
        if (from !== 1) return;
        const meta = await this.meta();
        if (!meta?.away || !(Number(d.peer) in meta.away)) return;
        delete meta.away[Number(d.peer)];
        await this.state.storage.put("meta", meta);
        if (meta.listed) this.state.waitUntil(this.putRow(meta, false));
        await this.account();
        return;
      }
      default:
        return;
    }
  }

  /** This peer was removed: its resume token stops working. */
  private async revoke(peer: number): Promise<void> {
    const meta = await this.meta();
    if (!meta?.secret) return;
    meta.kicked = [...(meta.kicked ?? []).filter((p) => p !== peer), peer].slice(-MAX_KICKED);
    if (meta.away) delete meta.away[peer];
    await this.state.storage.put("meta", meta);
  }

  /** A guest gave up connecting. Two such guests from different addresses within 5 minutes delist the
   * table for good; it plays on as a private room. */
  private async timedOut(att: Attachment): Promise<void> {
    const meta = await this.meta();
    if (!meta?.salt || !att.ih) return;
    const now = Date.now();
    meta.timeouts = (meta.timeouts ?? []).filter(([, t]) => now - t < TIMEOUT_WINDOW_MS);
    meta.timeouts.push([att.ih, now]);
    const delist = !!meta.listed && new Set(meta.timeouts.map(([h]) => h)).size >= 2;
    if (delist) meta.listed = false;
    await this.state.storage.put("meta", meta);
    if (delist) await this.dropRow(meta);
  }

  private flooding(peer: number): boolean {
    const s = Math.floor(Date.now() / 1000);
    const r = this.rate.get(peer);
    if (!r || r.s !== s) { this.rate.set(peer, { s, n: 1 }); return false; }
    r.n++;
    return r.n > MAX_MESSAGES_PER_S;
  }

  async webSocketClose(ws: WebSocket, code: number, _reason: string, wasClean: boolean): Promise<void> {
    await this.onGone(ws, !wasClean || code === 1006);
  }

  async webSocketError(ws: WebSocket, _error: unknown): Promise<void> {
    await this.onGone(ws, true);
  }

  /** `dropped`: the connection was lost, rather than closed by the peer or by us. */
  private async onGone(ws: WebSocket, dropped = false): Promise<void> {
    const att = ws.deserializeAttachment() as Attachment | null;
    const peer = att?.peer;
    if (peer === undefined || att?.gone) return;  // announce a departure exactly once
    ws.serializeAttachment({ ...att, gone: true } as Attachment);
    const meta = await this.meta();
    if (peer === 1 && dropped && meta?.open && meta.secret) {
      // The game itself is peer to peer and may well be running: hold the room for the host.
      meta.hostGoneAt = Date.now();
      await this.state.storage.put("meta", meta);
      await this.state.storage.setAlarm(meta.hostGoneAt + Number(this.env.HOST_GRACE_S ?? 30) * 1000);
      if (meta.pool) await this.dropRow(meta);   // its first beat after resuming lists it again
      this.broadcast({ t: "host_away" }, 1);
      await this.account();
    } else if (peer === 1) {
      await this.closeRoom(meta);
    } else {
      if (meta?.open && meta.secret && !meta.kicked?.includes(peer)) {
        meta.away = { ...meta.away, [peer]: att?.ih ?? "" };
        await this.state.storage.put("meta", meta);
      }
      this.broadcast({ t: "peer_left", peer }, peer);
      if (meta?.listed) this.state.waitUntil(this.putRow(meta, false));
      await this.account();
    }
  }

  /** Host gone: the session is over for everyone. Close the room first so a join that races the
   * cleanup below is refused, delist it, then tell everyone, then report usage. */
  private async closeRoom(meta: Meta | undefined): Promise<void> {
    if (meta) { meta.open = false; meta.hostGoneAt = undefined; await this.state.storage.put("meta", meta); }
    if (meta?.pool) await this.dropRow(meta);
    this.broadcast({ t: "closed", reason: "host_left" }, 1);
    for (const s of this.state.getWebSockets()) {
      const a = s.deserializeAttachment() as Attachment | null;
      if (a && a.peer !== 1) s.serializeAttachment({ ...a, gone: true } as Attachment);
      try { s.close(4002, "host left"); } catch {}
    }
    await this.account(true);
    await this.state.storage.setAlarm(Date.now() + EMPTY_ROOM_TTL_MS);
  }

  async alarm(): Promise<void> {
    const meta = await this.meta();
    if (meta?.open && meta.hostGoneAt) return this.closeRoom(meta);   // the grace ran out
    if (this.state.getWebSockets().length === 0) {
      await this.state.storage.deleteAll();
    }
  }
}

function clientIp(req: Request): string {
  return req.headers.get("CF-Connecting-IP") ?? "local";
}

function hasTurn(ice: unknown[]): boolean {
  return ice.some((s: any) => [s?.urls].flat().some((u: unknown) => typeof u === "string" && /^turns?:/.test(u)));
}

/** What /resume must present for `peer`'s seat. Derived, so the room stores one secret, not one per join. */
async function resumeToken(secret: string, peer: number): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(`${secret}:${peer}`));
  return [...new Uint8Array(digest).slice(0, 16)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

function randomHex(bytes: number): string {
  const b = new Uint8Array(bytes);
  crypto.getRandomValues(b);
  return [...b].map((x) => x.toString(16).padStart(2, "0")).join("");
}
