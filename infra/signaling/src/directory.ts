// The open tables of one app key (env.DIRECTORY.idFromName(app)). Memory only: listed hosts beat every
// 5 s, so an evicted or redeployed Directory refills within one beat. One request at a time and no
// awaits inside a request, so a pick never races a put. There are no seat holds; the Room's capacity
// check is authoritative and a lost last seat costs /quick one strict 409 and a retry.
//   POST /put   {row, beat}   upsert; beat only from a create and a host listing
//   POST /drop  {code}
//   POST /pick  {pools, avoid, follow?, merge?, peek?, geo, slept} -> {code} | {wait_ms} | {}
import type { Env } from "./index";

export interface Row {
  code: string; pool: string; max: number; peers: number;    // peers = the Room's own sockets (humans)
  open: boolean; stage: string; plat: "web" | "desk"; geo: string;
  from?: string; created: number; beat: number;              // ms; beat = create or host listing
}

interface Pick {
  pools: string[]; avoid: string[]; follow?: string; merge?: string; peek?: boolean; geo: string; slept: number;
}

// Score weights, tuned later from quick_end.rtt_ms and quick.phase.
const PER_PEER = 100;             // fill the busiest table...
const PEER_CAP = 3;               // ...capped, so idle sockets cannot buy rank
const SAME_GEO = 150;             // same continent beats one more human
const FIRST_POOL = 50;
const DESK = 15;                  // no hidden-tab freeze
const STAGE: Record<string, number> = { warmup: 40, end: 30, break: 20, round: 10, countdown: 5 };

const FOLLOW_WAIT_MS = 1000;      // while the successor's table is not up yet...
const FOLLOW_MAX_MS = 2000;       // ...for at most this long in all
const NONE_MEMORY_MS = 3000;      // a "none" answered this recently makes the next presser wait...
const NONE_WAIT_MS = 500;
const NONE_MAX_MS = 2500;         // ...for at most this long in all

export class Directory {
  private rows = new Map<string, Row>();
  private nones: { pools: string[]; at: number }[] = [];
  private env: Env;

  constructor(_state: DurableObjectState, env: Env) {
    this.env = env;
  }

  async fetch(req: Request): Promise<Response> {
    const path = new URL(req.url).pathname;
    const body = (await req.json()) as any;
    const now = Date.now();
    this.prune(now);
    if (path === "/put") {
      const row = body.row as Row;
      const old = this.rows.get(row.code);
      // A put without a beat (a join or leave) for a row this Directory lost is ignored; the next beat restores it.
      if (body.beat || old) this.rows.set(row.code, { ...row, beat: body.beat ? now : old!.beat });
      return json({});
    }
    if (path === "/drop") {
      this.rows.delete(String(body.code));
      return json({});
    }
    if (path === "/pick") return json(this.pick(body as Pick, now));
    return new Response("not found", { status: 404 });
  }

  private prune(now: number): void {
    const ttl = Number(this.env.LISTING_TTL_S ?? 12) * 1000;
    for (const [code, row] of this.rows) if (now - row.beat > ttl) this.rows.delete(code);
    this.nones = this.nones.filter((n) => now - n.at < NONE_MEMORY_MS);
  }

  private pick(p: Pick, now: number): { code?: string; wait_ms?: number } {
    const pools = p.pools ?? [];
    const avoid = new Set(p.avoid ?? []);
    const slept = Number(p.slept ?? 0);
    let eligible = [...this.rows.values()].filter((r) =>
      pools.includes(r.pool) && r.open && r.peers < r.max && !avoid.has(r.code));
    const best = (rows: Row[]): string | undefined => rows
      .map((r) => ({ r, s: score(r, p.geo, pools[0]) }))
      .sort((a, b) => b.s - a.s || a.r.created - b.r.created)[0]?.r.code;

    if (p.peek) {
      // The END merge: never the caller's own table, and only a table worth moving to.
      const own = p.merge ? this.rows.get(p.merge) : undefined;
      eligible = eligible.filter((r) => r.code !== p.merge &&
        (!own || r.peers >= 2 || r.pool !== own.pool || r.created < own.created));
      const code = best(eligible);
      return code ? { code } : {};
    }
    if (p.follow) {
      const followed = eligible.filter((r) => r.from === p.follow);
      if (followed.length) return { code: best(followed) };
      if (slept < FOLLOW_MAX_MS) return { wait_ms: FOLLOW_WAIT_MS };
    }
    if (!eligible.length) {
      // Two pressing at once on an empty pool: the second waits for the first one's table.
      if (slept < NONE_MAX_MS && this.nones.some((n) => n.pools.some((x) => pools.includes(x)))) {
        return { wait_ms: NONE_WAIT_MS };
      }
      this.nones.push({ pools, at: now });
      return {};
    }
    return { code: best(eligible) };
  }
}

/** Higher seats first: humans (capped), same continent, the caller's first pool, a desktop host, the stage. */
function score(r: Row, geo: string, firstPool: string): number {
  return PER_PEER * Math.min(r.peers, PEER_CAP)
    + (geo && r.geo === geo ? SAME_GEO : 0)
    + (r.pool === firstPool ? FIRST_POOL : 0)
    + (r.plat === "desk" ? DESK : 0)
    + (STAGE[r.stage] ?? 0);
}

function json(o: unknown): Response {
  return new Response(JSON.stringify(o), { headers: { "Content-Type": "application/json" } });
}
