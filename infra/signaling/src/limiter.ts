// Fixed-window counter per key (one Durable Object per client IP). Cheap and good enough to stop
// a script from minting thousands of rooms; not a fairness system.
export class Limiter {
  constructor(private state: DurableObjectState) {}

  async fetch(req: Request): Promise<Response> {
    const url = new URL(req.url);
    const key = url.searchParams.get("key") ?? "";
    const limit = Number(url.searchParams.get("limit") ?? 30);
    const windowMs = Number(url.searchParams.get("window") ?? 60) * 1000;
    const now = Date.now();
    const cur = (await this.state.storage.get<{ start: number; n: number }>(key)) ?? { start: now, n: 0 };
    if (now - cur.start >= windowMs) { cur.start = now; cur.n = 0; }
    cur.n++;
    await this.state.storage.put(key, cur);
    await this.state.storage.setAlarm(now + windowMs * 2);
    return new Response(cur.n <= limit ? "ok" : "limited", { status: cur.n <= limit ? 200 : 429 });
  }

  async alarm(): Promise<void> {
    await this.state.storage.deleteAll();
  }
}
