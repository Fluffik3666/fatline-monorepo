# Fatline push relay

The Cloudflare Worker that passes networks' sealed notes to Apple. Fatline's own runs at `https://push.fatline.tech`, for the app on TestFlight and the networks it opens. To build the app under your own bundle ID, run your own (below).

Apple only takes pushes signed with the app's own key, and every network is a separate deploy, often someone else's. So one Worker holds the key, and networks send it sealed notes for random handles. The wire format is in `docs/NETWORK.md`, under Notifications.

## What it sees

| Sees | Never sees |
| --- | --- |
| A random handle per network, the device token, the sending domain (Cloudflare's `CF-Worker` header), the time, the note's size | Names, words, which post, the key that opens the note |

It keeps one row per handle (`migrations/`): the handle, the SHA-256 of its secret, the device token, the app and Apple environment, the last use, and this hour's count for the hourly limit. And one row per address a day for the daily cap on new handles, keyed by a hash of the day and address, deleted the next day. While it watches or limits who sends, it also keeps one row a day for each sending domain, for 30 days: its calls, its notes and whether it was approved. No log of notes. Logs say only Apple's reason for a failure, never a handle, token, or note.

## Routes

All bodies are JSON with `Content-Type: application/json`, or `415`. Errors are `{ "message" }`.

| Route | Body | Answer |
| --- | --- | --- |
| `POST /handles` | `{ "token", "env": "sandbox" or "production", "app" }` | `201 { "handle", "secret" }`. `400` for an app not in `APPS`, a bad token, or a bad env |
| `PUT /handles/{handle}` | `{ "token" }`, with `Authorization: Bearer <secret>` | `204`. `401` for a missing or wrong secret, `404` if the handle is gone |
| `DELETE /handles/{handle}` | With the secret | `204`, also if it was already gone. `401` for a wrong secret |
| `POST /send` | `{ "notes": [{ "handle", "sealed", "collapse"? }] }`, at most 40 | `200 { "gone": [handle], "failed": [{ "handle", "reason" }] }`. `400` for more than 40 or any bad note, and `403` from a network that isn't approved, and then nothing is sent |
| `GET /networks` | Nothing | `200 { "networks": [hash] }`: the SHA-256 of each approved network's address, which the app reads ([Approved networks](#approved-networks)) |
| `POST /quiet` | The same as `/send` | The same as `/send`. Each note goes as Apple's background push, which shows nothing |

- **The phone** calls the handle routes. `token` is the device token in hex, 32 to 100 bytes, any case. `app` is a bundle ID from `APPS` in `wrangler.jsonc`. A handle is 22 base64url characters (16 random bytes), a secret 43 (32 bytes). The app should `PUT` its token at every launch: that counts as use, so a quiet network's handle doesn't age out, and a `404` tells it to make a new handle and give it to the network.
- **The network** calls `POST /send`. `handle` is a handle's 22 characters. `sealed` is base64url (`A–Z a–z 0–9 - _`, no padding), 1 to 3,072 characters. It needs no secret: the handle is the right to send.
- **`POST /quiet`** takes notes the app reads without showing anything: Apple's background push (`apns-push-type: background`, priority 5, `content-available`, no alert), which iOS hands to the app, and may hold or drop. A network sends one to a member's other devices when they read Activity further on one, so those devices can clear its replies and mentions from Notification Center. They count against the same hourly limit. An older relay answers `404`, and the network sends them nowhere.
- **`gone`** lists each handle once: those Apple no longer knows (`410`, `BadDeviceToken`, `DeviceTokenNotForTopic`), which are deleted here, and those that were never here or are already deleted. The network drops their targets. A note over its handle's hourly limit, or one Apple turned down for any other reason, is dropped without a retry, and its handle isn't gone.
- **`failed`** says why, once per handle, for each handle a note didn't reach Apple for, gone or not: Apple's reason (such as `BadDeviceToken`, `Unregistered`, `TopicDisallowed`), `status-<code>` when Apple gave none, `unreachable`, `key` (the relay's own key couldn't sign), `unknown-handle`, `hourly-limit`, or `unknown-app`. Networks use it to tell a person why a test notification didn't come (`POST /me/push/test` in docs/NETWORK.md); older networks ignore it.

### Apple's request

`POST /3/device/<token>` to `api.sandbox.push.apple.com` or `api.push.apple.com` by the handle's `env`, with `apns-topic: <app>`, `apns-push-type: alert`, `apns-priority: 10`, an ES256 provider token signed with WebCrypto (reused for 40 minutes), and:

```json
{ "aps": { "alert": { "title": "Fatline", "body": "Something new in a network." }, "mutable-content": 1 }, "h": "<handle>", "s": "<sealed>" }
```

The notification extension opens `s` and writes the real words. If it can't, iOS shows that fallback.

### `collapse`

Optional, per note: 1 to 64 characters from `A–Z a–z 0–9 - _ . ~` (URL-safe), or the whole call gets `400 {"message":"Invalid collapse."}`. `null`, numbers, and empty strings are refused too; leave the field out instead.

The relay passes it to Apple untouched as `apns-collapse-id`, so a later note with the same value replaces the earlier notification on the phone. The network computes it, for example one per network per hour for new posts; the relay never reads it. **Apple sees it,** so keep it opaque: no host, name, or words. A hash of something only the network knows and the hour works.

## Limits

- **40 notes per call.** A free Worker makes at most 50 outside requests a run, and each note is one request to Apple.
- **60 notes an hour per handle,** counted in D1 in one transaction per call, so racing calls can't pass it. The next hour starts again.
- **120 calls a minute per sending domain** (up to 4,800 notes), by `CF-Worker` for a Worker, or by address (an IPv6 address by its /64) for anything else. Then `429` with `Retry-After: 60`.
- **60 handle calls a minute per address,** for the phone's routes.
- **100 new handles a day per address** (an IPv6 address by its /64), counted in D1. Then `429`, with `Retry-After` until midnight UTC. Each handle is a row kept 60 days, so a leaked device token can't fill the table.
- **A handle unused for 60 days goes,** in a daily cleanup at 05:23 UTC. Use is registering, a `PUT` of the token, or a note sent.
- **HTTPS only.** Plain `http:` gets `403`, except on this computer for `wrangler dev`.

The per-minute limits are Cloudflare rate limiters, which count per Cloudflare location.

## Approved networks

A relay can send for some networks only. Fatline's does, for the networks its app opens. Two settings in `wrangler.jsonc`:

- **`APPROVED_NETWORKS`:** addresses separated by commas, such as `*.example.com,book.example.org`. `*.` takes everything under a domain.
- **`APPROVAL`:** `off`, or unset, lets anyone send. `watch` does too, and counts each sending domain in the `senders` table. `on` answers `403` to any other sender and passes nothing on. Its devices' handles stay, so a network approved later goes on where it was.

A sender is known by `CF-Worker`, the domain that owns the calling Worker ([Limits to know](#limits-to-know)), so an approved `book.example.org` lets in Workers on `example.org`. A network on `workers.dev` has no domain of its own and can't be approved.

`GET /networks` gives the app the same list, each address as its SHA-256, without the `*.` ones. The app downloads all of it, so the relay never learns which networks a phone asked about. The hashes keep addresses from being read off the list, but anyone can test a guess.

What each domain sent this week:

```bash
npx wrangler d1 execute fatline-push --remote -c wrangler.jsonc --command "SELECT sender, approved, SUM(calls) AS calls, SUM(notes) AS notes FROM senders WHERE day > unixepoch() / 86400 - 7 GROUP BY sender, approved ORDER BY notes DESC"
```

## Secrets

Three Worker secrets, never in the repo: `APNS_KEY` (the `.p8` file's contents, or just the base64 between its BEGIN and END lines), `APNS_KEY_ID`, and `APNS_TEAM_ID`. Load them from the file, never pasted or printed:

```bash
scripts/setup.sh ~/.apns/AuthKey_ABCDE12345.p8 ABCDE12345 ABCDE12345
```

This logs Wrangler in and writes `.dev.vars`, which Git ignores, readable only by you.

## Commands

From this folder, with Node 22 or later.

```bash
npm ci && npm run typecheck && npm test
```

```bash
npx wrangler deploy --dry-run -c wrangler.jsonc
```

The tests run every route against a fake Apple that checks the provider token's signature, with D1 on Node's SQLite and the real migrations. A Worker under `wrangler dev` can't reach Apple, so real delivery is only from the deployed Worker.

## Run your own relay

For an app you build under your own bundle ID (`apple/README.md`): Apple sends only for the team that owns the app, so Fatline's relay can't reach it. You need a Cloudflare account with a domain on it, an Apple Developer account, and Node 22 or later. From this folder:

1. **An APNs key.** In developer.apple.com, Certificates, Identifiers & Profiles, Keys, make a key with Apple Push Notifications service (sandbox and production), and download its `.p8` once. Note its key ID and your team ID. Give your App ID, and the `.dev` one Debug builds use, the Push Notifications capability.
2. **`npm ci`**, then `scripts/setup.sh <path to the .p8> <key ID> <team ID>`. It logs Wrangler in and writes the three secrets to `.dev.vars`, which Git ignores.
3. **The database:** `npx wrangler d1 create fatline-push`, and put the ID it prints in `wrangler.jsonc` in place of the zeros. Then `npx wrangler d1 migrations apply fatline-push --remote -c wrangler.jsonc`.
4. **`wrangler.jsonc`:**
   - `APPS`: your bundle ID and the same with `.dev`, comma-separated, such as `com.example.fatline,com.example.fatline.dev`. The relay sends for nothing else.
   - `routes`: your relay's address in place of `push.example.com`, on a domain in your Cloudflare account. Wrangler adds the DNS record.
5. **Deploy:** `npx wrangler deploy -c wrangler.jsonc --secrets-file .dev.vars`, and note the version ID. `npx wrangler rollback <earlier version ID> -c wrangler.jsonc` undoes a later one.
6. **Check:** `curl -s https://push.example.com/send -H 'content-type: application/json' -d '{"notes":[]}'` answers `{"gone":[],"failed":[]}`.
7. **The app:** set `FATLINE_PUSH_RELAY = https:/$()/push.example.com` in `apple/Signing.local.xcconfig` (the `$()` keeps `//` from starting a comment) and build it. Without the setting, the app has no notifications.
8. **Each network** your app's members use must list your relay in `PUSH_RELAYS` (`network/SETUP.md`), such as `https://push.example.com`. A network refuses a relay it doesn't list (`unknown-relay`), and without the setting it lists none and sends nothing.

Keep your `wrangler.jsonc` edits in your own copy: Fatline's relay deploys from a private copy of this file, not this one.

## Limits to know

- **D1's free plan writes 100,000 rows a day.** Each note writes its handle's row (the hourly count), so that's about 100,000 notes a day before the paid plan.
- **`CF-Worker` is what Cloudflare adds to a Worker's requests.** A caller can't send its own: Cloudflare drops it, even when it names a real zone, and refuses a request that sets `CF-Connecting-IP` (error 1000). The hourly limit per handle is in D1 and holds anyway.
