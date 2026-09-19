# The sample in a browser

The WebRTC transport needs no extension on the web (the browser provides WebRTC), so the sample
exports as a static site and joins the same rooms as desktop builds. Verified: a browser tab
hosting through the deployed Worker, a native headless client joining by code, grabbing and
throwing a box, the host's HUD showing two players and the prop coming to rest.

## Export

```sh
godot --headless --path . --export-release Web build/web/index.html
node tools/serve_web.mjs 8765 build/web      # then open http://127.0.0.1:8765/
```

The preset (`export_presets.cfg`) is the single-threaded web build (`variant/thread_support=false`),
so any static host works, no cross-origin isolation headers needed. First export on a machine needs
the web templates: Godot's Editor > Manage Export Templates, or copy `web_nothreads_release.zip`
and `web_nothreads_debug.zip` from the official template bundle into
`~/Library/Application Support/Godot/export_templates/4.7.stable/` (Linux: `~/.local/share/godot/...`).

## URL parameters

The harness reads the query string the way it reads the command line:

- `index.html?host&transport=webrtc` hosts and prints the room code to the browser console
  (and the HUD)
- `index.html?join&transport=webrtc&code=ABC123` joins that room
- `&name=Alex`, `&lag=100&loss=0.05` (lag simulator), `&log-hud` (HUD lines to the console every
  second, handy because the canvas text cannot be read by tools), `&bot=observer` all work
- with no parameters the menu shows

## What is different in a browser

- No voice: TwoVoIP is a GDExtension and the export is built without extension support.
- No Steam, for the same reason. The transport dropdown greys it out.
- Mouse capture needs a click on the canvas first (browsers require a gesture); the console
  shows one harmless pointer-lock error at startup.
- Physics is Jolt as on desktop; the tick, snapshots and prop state machine are byte-identical,
  which is why a browser host and a native client agree.

## Hosting the demo publicly

`infra/demo/wrangler.jsonc` serves `build/web` as static assets from a Cloudflare Worker
(free tier). From the repo root, after an export:

```sh
cd infra/demo && npx wrangler deploy
```

Anyone with the link can then host a room from their browser and share the code. Not deployed by
default: a public link is a decision, not a build step.
