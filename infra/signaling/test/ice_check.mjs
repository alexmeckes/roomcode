// Reports which ICE servers the Worker hands to a new room. Credentials are never printed.
// Usage: node test/ice_check.mjs [wss://host] [--app=key] [--expect-turn]
//   --app          the app key to ask as (default roomcode-sample; TURN_APPS decides which keys get TURN)
//   --expect-turn  exit 1 unless at least one turn:/turns: url is present (i.e. the TURN secrets are set)
const args = process.argv.slice(2);
const expectTurn = args.includes("--expect-turn");
const base = (args.find((a) => !a.startsWith("--")) || process.env.SIGNAL_BASE || "wss://signal.roomcode.dev").replace(/\/$/, "");

const app = (args.find((a) => a.startsWith("--app=")) ?? "--app=roomcode-sample").slice(6);

const ws = new WebSocket(`${base}/create?app=${encodeURIComponent(app)}`);
const timer = setTimeout(() => { console.log("timeout waiting for 'created' from " + base); process.exit(2); }, 8000);
ws.onerror = () => { console.log("websocket error connecting to " + base); process.exit(2); };
ws.onmessage = (e) => {
  const d = JSON.parse(e.data);
  if (d.t !== "created") return;
  clearTimeout(timer);
  const servers = Array.isArray(d.ice) ? d.ice : [];
  const urls = servers.flatMap((s) => (Array.isArray(s.urls) ? s.urls : [s.urls])).filter(Boolean).map(String);
  const withCreds = servers.filter((s) => s.username && s.credential).length;
  console.log(`${base}: room ${d.code}, ${servers.length} ice entries, ${withCreds} carrying credentials`);
  for (const u of urls) console.log("  " + u);
  const hasTurn = urls.some((u) => /^turns?:/.test(u));
  console.log(hasTurn ? "TURN: yes" : "TURN: no (STUN only; run setup_turn.sh)");
  try { ws.send(JSON.stringify({ t: "leave" })); ws.close(); } catch {}
  process.exit(expectTurn && !hasTurn ? 1 : 0);
};
