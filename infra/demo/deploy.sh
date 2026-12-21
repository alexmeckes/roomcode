#!/bin/sh
# Export the sample for the web and publish it at demo.roomcode.dev.
#   infra/demo/deploy.sh            export + upload + deploy
#   SKIP_EXPORT=1 infra/demo/deploy.sh
set -e
cd "$(dirname "$0")/../.."
GODOT="${GODOT:-godot}"
if [ -z "$SKIP_EXPORT" ]; then
  mkdir -p build/web
  "$GODOT" --headless --path . --export-release Web build/web/index.html
fi
# The engine binary is too big for static assets; it is served from R2 by the Worker instead.
printf 'index.wasm\n' > build/web/.assetsignore
cd infra/demo
npx wrangler r2 object put roomcode-demo/index.wasm --file ../../build/web/index.wasm --content-type application/wasm --remote
npx wrangler deploy
