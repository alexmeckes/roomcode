// Session-hour metering per app key, one Durable Object per app. Rooms report seconds spent with
// two or more peers connected when they close; totals are kept per calendar month (UTC). Also counts
// the TURN credentials handed to the app's rooms today, for the TURN_APPS cap.
export class Usage {
  constructor(private state: DurableObjectState) {}

  async fetch(req: Request): Promise<Response> {
    const url = new URL(req.url);
    if (url.pathname === "/add" && req.method === "POST") {
      const month = url.searchParams.get("month") ?? monthKey();
      const seconds = Number(url.searchParams.get("seconds") ?? 0);
      const rooms = Number(url.searchParams.get("rooms") ?? 0);
      const cur = (await this.state.storage.get<{ seconds: number; rooms: number }>(month)) ?? { seconds: 0, rooms: 0 };
      cur.seconds += seconds; cur.rooms += rooms;
      await this.state.storage.put(month, cur);
      return new Response("ok");
    }
    if (url.pathname === "/turn" && req.method === "POST") {
      // One more set of TURN credentials today (UTC): 200 up to `cap`, then 429.
      const day = new Date().toISOString().slice(0, 10);
      const cur = await this.state.storage.get<{ day: string; n: number }>("turn");
      const n = cur?.day === day ? cur.n + 1 : 1;
      if (n > Number(url.searchParams.get("cap"))) return new Response("over", { status: 429 });
      await this.state.storage.put("turn", { day, n });
      return new Response("ok");
    }
    if (url.pathname === "/get") {
      const months = await this.state.storage.list<{ seconds: number; rooms: number }>({ prefix: "2", reverse: true, limit: 3 });
      const out: Record<string, { session_hours: number; seconds: number; rooms: number }> = {};
      for (const [k, v] of months) out[k] = { session_hours: Math.round((v.seconds / 3600) * 10000) / 10000, seconds: v.seconds, rooms: v.rooms };
      return new Response(JSON.stringify(out), { headers: { "Content-Type": "application/json" } });
    }
    return new Response("not found", { status: 404 });
  }
}

export function monthKey(d = new Date()): string {
  return `${d.getUTCFullYear()}-${String(d.getUTCMonth() + 1).padStart(2, "0")}`;
}
