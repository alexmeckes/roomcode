// Session-hour metering per app key, one Durable Object per app. Rooms report seconds spent with
// two or more peers connected when they close; totals are kept per calendar month (UTC).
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
    if (url.pathname === "/get") {
      const months = await this.state.storage.list<{ seconds: number; rooms: number }>({ reverse: true, limit: 3 });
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
