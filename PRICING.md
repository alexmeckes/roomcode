# Roomcode pricing and the promise behind it

Free until you ship. Cheaper than Unity, simpler than Photon. Never a CCU cap.

## The promise

- **The addon is MIT, forever.** Everything in `addons/roomcode`: ENet, WebRTC, Steam, physics
  props, voice, state, lobby, reconnect. No feature is held back from the free version.
- **The signaling Worker is open source and self-hostable.** `infra/signaling` deploys to your
  own Cloudflare account in two commands (`docs/getting-started.md`). Self-hosting has no limits and owes us nothing.
- **Roomcode Cloud is the hosted version of that Worker** at `signal.roomcode.dev`, with TURN
  relay for the sessions that cannot connect directly. It is the only thing that costs money.
- **Pro features are paid and never in the free repo**: host migration, console transports,
  the polished lobby kit, priority support. None of them ship yet.
  Moving a public table's players to a new room when its host leaves is not host migration: nothing
  is transferred and scores reset.

## Roomcode Cloud

A **session-hour** is one room with at least two players connected, for one hour, prorated by
the second. ENet and Steam sessions never touch the service and are never counted. Hosting a room
alone while friends are still joining is not counted.

| | Free | Indie | Volume |
|---|---|---|---|
| Price | $0 | $19 / month | usage |
| Session-hours included | 1,000 / month | 10,000 / month | — |
| Additional session-hours | — | $0.005 each to 100,000 | $0.002 each to 1,000,000, then $0.001 |
| Relayed traffic included | 50 GB | 500 GB | 0.05 GB per session-hour |
| Additional relayed traffic | — | $0.08 / GB | $0.08 / GB |
| Players per room | up to 64 | up to 64 | up to 64 |
| Concurrent players | unlimited | unlimited | unlimited |

What that means in games:

- **A small launch** (1,000 copies, a hundred one-hour sessions a day): about 3,000 session-hours
  a month. Indie, $19.
- **A modest hit** (200 players online on average, 36,000 session-hours): about $150 a month.
- **A big hit** (2,000 online, 360,000 session-hours): about $700 a month, under Photon's
  equivalent plan, and only ~15% of your sessions ever cross our relay.

Relayed traffic is the only cost that scales with how chatty your game is. Roomcode's snapshots
are small (a full rigid body is 25 bytes; a four-player warehouse session is about 8 kB/s), and
only sessions that fail direct connection are relayed, so the included allowances cover typical
games with room to spare.

## Public tables

A public table is a room listed under a pool so strangers can find it without a code (Quick Play,
`docs/concepts.md`). It meters like any other room: a session-hour is one room with two or more
players connected, so a table with one human and bots counts nothing, and a table that moves its
players to a new room counts the new room.

One thing differs. Every guest at a public table is relayed through TURN, so strangers never learn
each other's address, and that relayed traffic counts against your allowance and its overage like any
other. The allowances above assume that about 15% of sessions relay, at 0.05 GB per session-hour.
At a public table every guest relays. A game that sends each guest 16 to 17 kB/s draws about 0.1 GB per
guest-hour, so a session-hour at a table with one to seven guests draws 0.06 to 0.8 GB. Plan the
relayed-traffic line of a public-table game on that, not on 15%.

## Why the free tier is this size

It costs us almost nothing: Cloudflare gives the first terabyte of relay a month for free and
direct sessions cost zero. We would rather you ship a small game on the free tier and remember
who made that easy than have you hit a wall while testing with friends.

## How it compares (September 2026 list prices)

| | Free tier | At 200 CCU / month | Model |
|---|---|---|---|
| Roomcode Cloud | 1,000 session-hours | ~$150 | session-hours; 85% of sessions are peer to peer |
| Photon PUN / Fusion | 20 CCU, development only | $95 | CCU plans; everything relayed |
| Unity Relay | 50 CCU | ~$140 with lean netcode, several times that with chatty netcode | per CCU plus per GiB; everything relayed |
| Normcore | 100 room-hours | ~$830 | room-hours |
| Epic Online Services | unlimited | $0 | free relay, requires the EOS SDK and Epic accounts in your game |
| Steam Datagram Relay | unlimited for Steam games | $0 | Steam only; Roomcode uses it through the Steam transport |

We do not beat Epic or Steam on price; nobody does. Roomcode gives one Godot build that works on
Steam (free, through their relay), itch, and the browser, and a hosted room-code path with no SDK
or account plumbing in your game.

## Getting a key

Room codes work without one. Relay needs an app key, so that nobody else can spend your allowance; write to
alex@hugebrain.ai and put the key in `roomcode/app_key`. Keys are free.

## Not decided yet

Billing itself (Stripe, invoices, dashboards) is not built. Today the Worker meters session-hours
per app key (`GET /usage?app=<key>` on your deployment) and enforces no allowance. Relay is what
costs us money, so only registered app keys get it (`TURN_APPS`, with a daily cap on credentials);
every other room connects directly. When Cloud goes live, existing app keys keep their history and the
free tier applies from that day, not before.
