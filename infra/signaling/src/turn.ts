// Who gets relay credentials. Pure, with no Worker imports, so test/signaling.test.mjs imports it directly.

/** TURN credentials the rooms of app key `app` may take a day, from TURN_APPS ("key:perDay,key:perDay").
 * Infinity when it is not set (a self-hosted Worker serves its owner's games), 0 for a key not in it. */
export function turnCap(apps: string | undefined, app: string): number {
  if (!apps) return Infinity;
  for (const entry of apps.split(",")) {
    const [key, cap] = entry.trim().split(":");
    if (key === app) return Number(cap) || 0;
  }
  return 0;
}
