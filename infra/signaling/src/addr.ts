// Client addresses for per-address limits and bans. Pure, with no Worker imports, so
// test/quick.test.mjs imports it directly.

/** The key for limits and bans: an IPv4 address as is, an IPv6 address by its /64 (its first four
 * groups, lowercase, no leading zeros). Moving inside one's own /64 then neither resets a limit
 * nor escapes a ban. An IPv4-mapped IPv6 address keys as its IPv4. Anything else is returned
 * lowercased. */
export function addrKey(ip: string): string {
  let s = ip.trim().toLowerCase();
  if (!s.includes(":")) return s;
  const zone = s.indexOf("%");
  if (zone >= 0) s = s.slice(0, zone);
  const mapped = s.match(/^::ffff:(\d+\.\d+\.\d+\.\d+)$/);
  if (mapped) return mapped[1];
  const halves = s.split("::");
  if (halves.length > 2) return s;
  const head = halves[0] ? halves[0].split(":") : [];
  const tail = halves.length === 2 && halves[1] ? halves[1].split(":") : [];
  const last = tail.length ? tail[tail.length - 1] : head[head.length - 1];
  const groups = (last ?? "").includes(".") ? 7 : 8;   // a trailing dotted quad fills two groups
  const fill = groups - head.length - tail.length;
  if (halves.length === 2 ? fill < 1 : fill !== 0) return s;
  const full = [...head, ...Array(Math.max(0, fill)).fill("0"), ...tail];
  const top = full.slice(0, 4);
  if (!top.every((g) => /^[0-9a-f]{1,4}$/.test(g))) return s;
  return top.map((g) => parseInt(g, 16).toString(16)).join(":");
}

/** The first 16 bytes of SHA-256(salt + addrKey(ip)), in hex. A listed room's members and bans. */
export async function addrHash(salt: string, ip: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(salt + addrKey(ip)));
  return [...new Uint8Array(digest).slice(0, 16)].map((b) => b.toString(16).padStart(2, "0")).join("");
}
