#!/usr/bin/env bash
# One-time TURN setup for the deployed signaling Worker.
#
# Stores a Cloudflare Realtime TURN key as the two Worker secrets the Worker reads
# (TURN_KEY_ID, TURN_KEY_API_TOKEN), then checks the live Worker now hands out TURN servers.
# The token is read with echo off and piped straight into wrangler: never printed, never written to disk.
#
#   cd infra/signaling && ./setup_turn.sh
#
# Modes:
#   default                          prompts for a key you created in the dashboard:
#                                    Cloudflare dashboard > Realtime > TURN Server > Create
#                                    https://dash.cloudflare.com/?to=/:account/realtime/turn
#   CLOUDFLARE_API_TOKEN=<token>     creates the key for you. The API token needs the
#                                    "Realtime (Calls): Edit" permission on the account.
#   TURN_KEY_NAME=<name>             name for a key created in API mode (default roomcode-signaling)
#   WORKER=<name> SIGNAL_BASE=<wss url>  another Worker, e.g. staging: WORKER=roomcode-signaling-staging
#                                    SIGNAL_BASE=wss://roomcode-signaling-staging.<account>.workers.dev
set -euo pipefail
cd "$(dirname "$0")"

WORKER=${WORKER:-roomcode-signaling}
KEY_NAME=${TURN_KEY_NAME:-roomcode-signaling}

json_field() { # json_field <field>  (reads the JSON document from stdin, prints result.<field>)
  node -e '
    let s = ""; process.stdin.on("data", (d) => (s += d)).on("end", () => {
      const r = JSON.parse(s);
      if (!r.success) { console.error("Cloudflare API error:", JSON.stringify(r.errors)); process.exit(1); }
      process.stdout.write(String(r.result[process.argv[1]] ?? ""));
    });' "$1"
}

if [[ -n "${CLOUDFLARE_API_TOKEN:-}" ]]; then
  ACCOUNT_ID=${CLOUDFLARE_ACCOUNT_ID:-$(npx wrangler whoami 2>/dev/null | grep -Eo '\b[0-9a-f]{32}\b' | head -1 || true)}
  [[ -n "$ACCOUNT_ID" ]] || { echo "Could not determine the account id; set CLOUDFLARE_ACCOUNT_ID"; exit 1; }
  echo "Creating TURN key '$KEY_NAME' in account $ACCOUNT_ID ..."
  RESP=$(curl -fsS -X POST "https://api.cloudflare.com/client/v4/accounts/$ACCOUNT_ID/calls/turn_keys" \
    -H "Authorization: Bearer $CLOUDFLARE_API_TOKEN" -H "Content-Type: application/json" \
    --data "{\"name\":\"$KEY_NAME\"}")
  TURN_ID=$(printf '%s' "$RESP" | json_field uid)
  TURN_TOKEN=$(printf '%s' "$RESP" | json_field secret)
  unset RESP
  echo "Created TURN key $TURN_ID"
else
  echo "Create a TURN key in the Cloudflare dashboard (Realtime > TURN Server > Create), then paste it here."
  echo "The token is not echoed."
  read -r -p "TURN key ID (32 hex chars): " TURN_ID
  read -r -s -p "TURN key API token: " TURN_TOKEN; echo
fi

[[ "$TURN_ID" =~ ^[0-9a-f]{32}$ ]] || { echo "Key id should be 32 hex characters, got '${TURN_ID}'"; exit 1; }
[[ -n "$TURN_TOKEN" ]] || { echo "Empty token"; exit 1; }

printf '%s' "$TURN_ID"    | npx wrangler secret put TURN_KEY_ID --name "$WORKER"
printf '%s' "$TURN_TOKEN" | npx wrangler secret put TURN_KEY_API_TOKEN --name "$WORKER"
unset TURN_TOKEN

echo
echo "Checking the live Worker now hands out TURN servers ..."
node test/ice_check.mjs --expect-turn
echo
echo "Done. Optional end-to-end check from the repo root:"
echo "  test/integration/scenario_webrtc.sh"
