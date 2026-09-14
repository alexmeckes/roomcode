// One Durable Object per room code. Uses the WebSocket Hibernation API so an idle room costs nothing.
// Peer ids follow Godot's MultiplayerPeer convention: the host is 1, guests are 2, 3, ...
import type { Env } from "./index";

interface Meta {
  code: string;
  next: number;
  open: boolean;
  created: number;
}

interface Attachment {
  peer: number;
  gone?: boolean;
}

const EMPTY_ROOM_TTL_MS = 5 * 60 * 1000;
const TURN_TTL_S = 4 * 60 * 60;

export class Room {
  constructor(private state: DurableObjectState, private env: Env) {}

  private async meta(): Promise<Meta | undefined> {
    return this.state.storage.get<Meta>("meta");
  }

  private peerIds(): number[] {
    return this.state
      .getWebSockets()
      .map((ws) => ws.deserializeAttachment() as Attachment | null)
      .filter((a): a is Attachment => !!a && !a.gone)
      .map((a) => a.peer)
      .sort((a, b) => a - b);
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

  private async iceServers(): Promise<unknown[]> {
    const stun = [{ urls: ["stun:stun.cloudflare.com:3478"] }];
    const id = this.env.TURN_KEY_ID;
    const token = this.env.TURN_KEY_API_TOKEN;
    if (!id || !token) return stun;
    try {
      const res = await fetch(`https://rtc.live.cloudflare.com/v1/turn/keys/${id}/credentials/generate-ice-servers`, {
        method: "POST",
        headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
        body: JSON.stringify({ ttl: TURN_TTL_S }),
      });
      if (!res.ok) return stun;
      const json = (await res.json()) as { iceServers?: unknown[] };
      return json.iceServers ?? stun;
    } catch {
      return stun;
    }
  }

  async fetch(req: Request): Promise<Response> {
    const url = new URL(req.url);
    const code = url.searchParams.get("code") ?? "";
    let meta = await this.meta();
    let peer: number;

    if (url.pathname === "/create") {
      if (meta?.open && this.state.getWebSockets("host").length > 0) {
        return new Response("room code in use", { status: 409 });
      }
      // Fresh room (or reuse of a dead one): close any stragglers.
      for (const ws of this.state.getWebSockets()) { try { ws.close(4001, "room reset"); } catch {} }
      meta = { code, next: 2, open: true, created: Date.now() };
      await this.state.storage.put("meta", meta);
      await this.state.storage.deleteAlarm();
      peer = 1;
    } else if (url.pathname === "/join") {
      if (!meta || !meta.open) return new Response("no such room", { status: 404 });
      if (this.state.getWebSockets("host").length === 0) return new Response("host has left", { status: 410 });
      peer = meta.next++;
      await this.state.storage.put("meta", meta);
    } else {
      return new Response("not found", { status: 404 });
    }

    const pair = new WebSocketPair();
    const [client, server] = [pair[0], pair[1]];
    this.state.acceptWebSocket(server, [`peer:${peer}`, peer === 1 ? "host" : "guest"]);
    server.serializeAttachment({ peer } as Attachment);

    const ice = await this.iceServers();
    const peers = this.peerIds();
    server.send(JSON.stringify({ t: peer === 1 ? "created" : "joined", code, peer, ice, peers }));
    if (peer !== 1) this.send(1, { t: "peer_joined", peer });

    return new Response(null, { status: 101, webSocket: client });
  }

  async webSocketMessage(ws: WebSocket, message: string | ArrayBuffer): Promise<void> {
    if (typeof message !== "string") return;
    const from = (ws.deserializeAttachment() as Attachment | null)?.peer;
    if (from === undefined) return;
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
      case "leave":
        ws.close(1000, "leave");
        return;
      case "kick": {
        if (from !== 1) return;
        const target = Number(d.peer);
        for (const s of this.state.getWebSockets(`peer:${target}`)) {
          // Clients close themselves on "kicked"; a server-initiated close alone does not complete the
          // handshake reliably in the local runtime, so the message is the contract.
          try { s.send(JSON.stringify({ t: "kicked" })); } catch {}
          await this.onGone(s);
          try { s.close(4000, "kicked"); } catch {}
        }
        return;
      }
      default:
        return;
    }
  }

  async webSocketClose(ws: WebSocket, _code: number, _reason: string, _wasClean: boolean): Promise<void> {
    await this.onGone(ws);
  }

  async webSocketError(ws: WebSocket, _error: unknown): Promise<void> {
    await this.onGone(ws);
  }

  private async onGone(ws: WebSocket): Promise<void> {
    const att = ws.deserializeAttachment() as Attachment | null;
    const peer = att?.peer;
    if (peer === undefined || att?.gone) return;  // announce a departure exactly once
    ws.serializeAttachment({ ...att, gone: true } as Attachment);
    if (peer === 1) {
      // Host gone: the session is over for everyone.
      this.broadcast({ t: "closed", reason: "host_left" }, 1);
      for (const s of this.state.getWebSockets()) {
        const a = s.deserializeAttachment() as Attachment | null;
        if (a && a.peer !== 1) s.serializeAttachment({ ...a, gone: true } as Attachment);
        try { s.close(4002, "host left"); } catch {}
      }
      const meta = await this.meta();
      if (meta) { meta.open = false; await this.state.storage.put("meta", meta); }
      await this.state.storage.setAlarm(Date.now() + EMPTY_ROOM_TTL_MS);
    } else {
      this.broadcast({ t: "peer_left", peer }, peer);
    }
  }

  async alarm(): Promise<void> {
    if (this.state.getWebSockets().length === 0) {
      await this.state.storage.deleteAll();
    }
  }
}
