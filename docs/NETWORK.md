# Fatline networks

A Fatline network is a small private social network on one server. Everyone in it can read everyone else, and nobody outside can read anything. People join with an invite from its admin and pick a username there. The network keeps every account itself, and nothing said on it reaches anywhere else.

This is version 1 of what a network server answers and how apps sign what they send. It's written so anyone can build a client or a server against it.

A `fid` is a member number.

| Read | For |
| --- | --- |
| [Addresses](#addresses), [Keys](#keys), [Messages](#messages), [Deleting](#deleting) | What everything else rests on |
| [API](#api) | Every route, object, limit and error |
| [Conversations in the feed](#conversations-in-the-feed), [Stories](#stories), [Polls](#polls), [Lobby](#lobby), [Chats](#chats), [Feedback](#feedback), [Screenshots](#screenshots), [Diagnostics](#diagnostics) | One feature each |
| [Accounts](#accounts), [Passkeys](#passkeys), [Browsers](#browsers), [Usernames](#usernames) | Getting in |
| [Links to posts](#links-to-posts), [Invite links](#invite-links), [Web pages](#web-pages) | What the server answers outside the API |
| [Notifications](#notifications) | What a phone hears, and how it's sealed |
| [What the admin can and can't do](#what-the-admin-can-and-cant-do) | Security |
| [Compatibility](#compatibility) | What a new implementation may ignore |

## Addresses

A network's address is an HTTPS origin, such as `https://friends.example.com`. Its **host** is the lowercase host name and any port, with no scheme or path, as in `friends.example.com` or `friends.example.com:8443`. Signed text names the network by its host. For local testing, apps may also accept `http://localhost`.

A server answers only over HTTPS, apart from local testing. Over plain HTTP it moves pages to HTTPS (`301`) and refuses everything else (`403`). Over HTTPS it sends `Strict-Transport-Security: max-age=31536000`. Every answer under `/api/` says how long the server took, as `Server-Timing: app;dur=` and whole milliseconds.

An invite code is typed as the code and then the host:

```
CODE@friends.example.com
```

A code is 1 to 128 characters from `A-Z a-z 0-9 - . _ ~`.

### A network that moves

Every signature names the host, and apps know a network by it. So to an app, a network that changes its address is another network. A server may keep answering at an address it had before (`FORMER_HOSTS`), only to say where it went. It reads nothing there.

- **A page** (`GET` or `HEAD` outside `/api`) answers `308` to the same path and query on the new host.
- **The API** answers `{ "message", "code": "moved", "host": "<new host>" }`, with one of three statuses:
  - `401` to a request that carries a session, so the app signs in again;
  - `403` with `"status": "refused"` to `POST /session`, which an app shows as a network it's no longer in and can remove;
  - `410` to anything else.
- **`/sw.js`** answers a worker that removes the old address's copy of the web app. Apple's association file answers `404`.
- **A link to a post** written with the old host still shows as a quote ([Links to posts](#links-to-posts)).

At the new address, a join, a sign-in and a browser's link must name the new host. Keys approved and sessions started before the move still work there. An app that knows only the old address adds the network again at the new one, which approves a new network key for it. Passkeys belong to the old host, so they're left behind.

Posts signed before the move stay. An app that checks posts against their author's keys hides them: their keys' approvals name the old host ([`GET /keys/{key}`](#members)), and so does a picture's address inside a signed post.

## Keys

Three things prove who someone is. Each approves the next.

| | Kept | Approved by |
| --- | --- | --- |
| Device key, Ed25519 | On the device, one per network | The network: an [invite](#accounts) opened the account on it, or a [passkey](#passkeys) or a [welcome-back link](#welcome-back-links) let it in |
| Network key, Ed25519 | On the device, one per network | The device key, when the device joins that network |
| Session token | On the device, one per network | The server, when the network key signs in |

A network key is good only on the network its approval names, so posts can't be moved from one network to another.

An account keeps at most 10 devices at once, counting those added or signed in within 30 days. The admin is never held to that. It keeps the newest 10 network keys and the newest 20 sessions. A device whose network key was dropped joins again with its own device key.

### Device keys

A device key signs its own request to be let in, so the network knows the device holds it: the `Fatline account` text when an invite opens an account ([Accounts](#accounts)), and the `Fatline device` text when a passkey or a welcome-back link lets it in ([Welcome-back links](#welcome-back-links)). Nothing outside the network approves it. A post checks back to a device this network let in, and no further ([What the admin can and can't do](#what-the-admin-can-and-cant-do)).

### Network key approval

The device key signs these UTF-8 bytes with Ed25519. Lines end in `\n`, and there's none after the last line:

```
Fatline network key
network: friends.example.com
fid: 3
key: 0x<the network key, 64 lowercase hex digits>
issued: 1762876800
```

`issued` is Unix seconds. A server accepts an approval issued no more than 10 minutes from its own clock.

### Signing in

The network key signs these bytes the same way:

```
Fatline session
network: friends.example.com
fid: 3
issued: 1762876800
nonce: 0x<16 random bytes, 32 lowercase hex digits>
```

The nonce means no two sign-ins sign the same text. A server accepts each signature once, within 5 minutes of `issued`.

### Post-quantum keys (ML-DSA-65)

Each device key and network key may also carry a pure ML-DSA-65 key (FIPS 204, empty context) alongside Ed25519. The server stores only the SHA-256 hash of the 1,952-byte public key, as `0x` and 64 lowercase hex digits. The full public key rides with each signature that uses it, and a signature is 3,309 bytes. Posts, replies, likes, deletions, and `POST /link` stay Ed25519 alone.

Every Ed25519 signature stays over the unchanged text. Each ML-DSA-65 signature signs the **PQ text**: the same text with a line `pq: 0x<hash>` right after `key:`. `Fatline session` has no `key:` line, so both halves sign the same text. [network/test/pq-vectors.json](../network/test/pq-vectors.json) has worked examples. Adding an ML-DSA-65 key to an existing device or network key (`POST /me/pq`) signs this text with both halves:

```
Fatline pq
network: friends.example.com
key: 0x<the Ed25519 public key, 32 bytes>
pq: 0x<SHA-256 of its ML-DSA-65 public key, 32 bytes>
issued: 1762876800
```

When a server sets `PQ_REQUIRED=on`, the five ways in require ML-DSA-65 alongside Ed25519, and answer `403`, `pq-required` without it: `POST /accounts`, `POST /welcome-back`, `POST /passkeys/signin`, `POST /join` and `POST /session`. Existing sessions keep working until they expire, and `POST /me/pq` stays allowed so apps can move existing keys.

## Messages

Posts, replies, likes, votes, and deletions are protobuf messages, hashed with BLAKE3 and signed with Ed25519 by a [network key](#keys). The numbers in parentheses below are protobuf field numbers.

### The message

| Field | Value |
| --- | --- |
| `data` (1) and `data_bytes` (7) | The `MessageData` bytes. Either may be left out. With both, they must match |
| `hash` (2) | The first 20 bytes of the BLAKE3 hash of those bytes |
| `hash_scheme` (3) | 1, BLAKE3 |
| `signature` (4) | Ed25519 over the 20-byte hash |
| `signature_scheme` (5) | 1, Ed25519 |
| `signer` (6) | The network key |

`MessageData` holds `type` (1), `fid` (2), `timestamp` (3) in seconds since January 1, 2021 UTC, no `network` (4), and one body.

`fid` must be the session's own member (`403` otherwise). The signer can be any live network key of theirs (`400` otherwise). A message is at most 16 KiB.

### Types

| Type | Body | Rules |
| --- | --- | --- |
| `CAST_ADD` (1) | `cast_add_body` (5) | A post or a reply. See below |
| `CAST_REMOVE` (2) | `cast_remove_body` (6), `target_hash` (1) | Deletes one of your own posts or replies |
| `REACTION_ADD` (3) | `reaction_body` (7) with `type` (1) = 1 for a heart, or 32 to 36 for an emoji, and `target_cast_id` (2) | Likes a post or reply on this network |
| `REACTION_ADD` (3) | The same, with `type` 16, 17, 18, or 19 | Votes in a [poll](#polls): 16 plus the option's place, from 0 |
| `REACTION_REMOVE` (4) | The same, with `type` 1 | Takes a like back, whatever its type. A vote's is refused |

A server refuses any other type, any field not listed here, and a second copy of a field that doesn't repeat.

A member has one reaction to a post. Another type replaces it when its timestamp is the same or later. Clients show every reaction as a heart and send only type 1. The emoji types show up only as the optional fields `reaction` and `reactions` on a [Post](#post-and-member-objects) and in its list of likes, which a client can ignore: `likes` and `liked` count every type. Stories take only type 1.

### Posts and replies

In `cast_add_body`:

| Field | Rule |
| --- | --- |
| `text` (4) | Up to 1,024 characters as a person sees them, counted as grapheme clusters with each mention shown as `@username`, and up to 4,096 bytes. It can be empty only when there's an embed. See the characters it can't have, below |
| `mentions` (2) and `mentions_positions` (5) | Up to 10. Each name leaves the text, and its FID and byte offset are kept. Positions ascend and stay within the text. Only members can be mentioned |
| `embeds` (6) | Up to 10 images, and up to 2 links or quotes besides, in any order: each a `url` (1) or a `cast_id` (2). One embed whose `url` is `fatline:poll`, and nothing else, makes the post a [poll](#polls) |
| `parent_cast_id` (3) | Present for a reply. It names a post or another reply on this network that isn't deleted. A reply's conversation is the post at the top of its chain, its `root` |
| `parent_url` (7) | Only `fatline:story`, which makes it a [story](#stories), on a network that takes them. Anywhere else it's refused |
| `type` (8) | Not used |

The text of a post, a story or a Lobby line can't have:

- characters that reverse the text around them: U+202A to U+202E and U+2066 to U+2069;
- tags outside a flag emoji;
- variation selectors with nothing before them to vary;
- two or more zero-width joiners or non-joiners in a row.

An embed is one of three things:

- **An image:** a `url` of the form `https://<host>/m/<id>`, for an image the same person uploaded to this network.
- **A link:** any other `https` URL, up to 256 bytes, with none of the characters a [display name](#text-fields) can't have.
- **A quote:** a `cast_id` naming a post on this network. It can't name a story, except as a [reply to that story](#stories).

A `cast_id`, as a quote, a reply's parent, or a like's target, can name a post by [`feedback`](#feedback), whose `fid` is 0. An encoder may leave a 0 out, so a `cast_id` with no `fid` names one too. It must still match the post's own FID.

Links in the text can be tapped in the apps, whether or not they're also embeds. A link embed that's one of this network's own [post links](#links-to-posts) counts as a quote of that post too, in answers and in its author's activity.

### Time

A server accepts a timestamp from 24 hours before its own clock to 10 minutes after it, so an app can resend the same bytes after a send it isn't sure of.

### Sending the same message again

Sending bytes the server already has answers as if they were new. A deleted post's hash can't be added again.

## Deleting

| What happens | Effect |
| --- | --- |
| Someone deletes a post or reply | It goes, along with its likes, its votes if it's a poll, and any images only it used. If it has replies, it stays as a placeholder with no content, and the replies stay under it. Posts quoting it keep their quote, which comes back as `null` |
| The admin removes someone, or they leave | Their posts, replies, likes, votes, and images go, and so do their keys and sessions. Placeholders stay where others replied |
| Retention is set to 30 or 14 days | Each post or reply is deleted that many days after its timestamp, by the same rules |
| A story's day ends | It goes 24 hours after its timestamp, whatever the retention, with its likes, views, and picture. Reads leave it out at once, and the hourly job deletes it |
| A reply to a story's story ends | The reply goes with it, and every reply under it, within the hour after (`ends`) |

A placeholder goes once its last reply does, and a placeholder above it goes the same way.

A `CAST_REMOVE` for someone else's post answers `403`, and for one that isn't here `404`. One for a post already deleted answers as before.

## API

Everything is JSON under `https://<host>/api/v1`, except the bodies of `POST /messages` and `POST /media`. Requests carry `Authorization: Bearer <token>`, except where a route says anyone can call it. Hashes and keys are 0x-prefixed lowercase hex, and times are Unix seconds. A cursor is opaque: pass `next` back as `cursor` until it's null. A server ignores fields it doesn't name.

A JSON body is at most 16 KiB, except:

| Route | Limit |
| --- | --- |
| `POST /lobby`, `POST /errors` | 4 KiB |
| `POST /perf` | 8 KiB |
| `POST /me/pq` | 32 KiB |
| `POST /perf/stacks` | 48 KiB |
| `POST /accounts`, `POST /passkeys`, `POST /passkeys/check`, `POST /passkeys/signin` | 64 KiB |

An answer with an `ETag` answers `304` to a request whose `If-None-Match` matches (`W/` or not), without reading much. Apps should send it when they poll. The routes that have one are `GET /network`, `/members`, `/feed`, `/activity`, `/stories` and `/posts/{hash}`. A tag changes with what its answer shows: the feed's with any post, like, or name; Activity's with what's done to posts it lists for you, what you do, and names; stories' with stories, their likes, views of yours, and names. Each also changes when the [signed image links](#images) do, about once an hour.

### Anyone

| Route | Body | Answer |
| --- | --- | --- |
| `GET /` | | `{ "fatline": "network", "version": 1, "accounts": true, "passkeys": true, "pqRequired"?: true, "fatlineAccount"?: true, "oldPasskeysOff"?: true }`. `fatlineAccount`: [Fatline passkeys](#fatline-passkeys) work here. `oldPasskeysOff`: the network's own no longer do. `pqRequired` is present only with `PQ_REQUIRED=on`. `PUBLIC_WELCOME=name` adds the network's `name`. `PUBLIC_WELCOME=on` adds `name`, `retention`, `icon` and `iconDark`, the pictures as same-origin paths, or null when unset |
| `GET /invites/{code}` | | `{ "name", "icon", "iconDark", "invitedBy", "expires", "accounts", "ticket" }` for a code that can let someone in. `invitedBy` is the admin's username. `accounts` is `true`: the code opens an account ([Accounts](#accounts)). `ticket` is for [asking about names](#a-networks-own-usernames). Otherwise `404`, with a `code` that says why: `invite-full` (a code for more than one person, every use spent), `invite-used` (a code for one, used), `invite-expired`, or `not-found` for a code revoked or never made |
| `GET /usernames/{name}?ticket=` | | Whether a name is free. See [Usernames](#usernames) |
| `POST /accounts/options`, `POST /accounts` | | Opens an account. See [Accounts](#accounts) |
| `POST /passkeys/signin/options`, `POST /passkeys/signin` | | Lets a new device in. See [Passkeys](#passkeys) |
| `POST /fatline-account/options`, `/check`, `/signin` | | Joining and signing in with a [Fatline passkey](#fatline-passkeys) |
| `POST /welcome-back` | | Lets a new device in. See [Welcome-back links](#welcome-back-links) |
| `POST /join` | See below | `{ "status": "approved", "pq"?: true }`. `pq` is set when the network key has an ML-DSA-65 hash |
| `POST /session` | `{ "fid", "networkKey", "issued", "nonce", "signature", "pqKey"?, "pqSignature"? }` | See below |
| `POST /link` | `{ "networkKey", "issued", "nonce", "signature" }` | Whose key it is, for a browser a device approved. See [Browsers](#browsers) |

A join comes from a device the network already took, for a new network key of its own or for a browser it approves:

```json
{
  "fid": 1000000000004,
  "deviceKey": "0x…",
  "devicePqKey": "0x…",
  "networkKey": "0x…",
  "networkApproval": { "issued": 1762876800, "signature": "0x…", "pq": "0x…", "pqSignature": "0x…" },
  "push": { "relay": "https://push.fatline.tech", "handle": "…", "key": "0x…", "tz": "America/New_York" },
  "label": "Chrome on Mac"
}
```

- **The ML-DSA-65 fields** (`devicePqKey`, `networkApproval.pq`, `networkApproval.pqSignature`) are optional unless the device has an ML-DSA-65 hash. Then `devicePqKey` must hash to it, and `networkApproval.pqSignature` must verify over the network key's PQ text, or over the plain text when `networkApproval.pq` is absent (`401`, `pq-refused` otherwise). When the device has no hash, they're ignored. With `PQ_REQUIRED=on`, a join from a device without a hash, or for a new network key without `networkApproval.pq`, answers `403`, `pq-required`.
- **`label`,** optional, names the network key when a device approves a key a browser holds ([Browsers](#browsers)). An app's own key has none.
- **`name`,** optional, is what a device with a key of its own calls itself, such as "Chrome on Mac", for its member's list. It's dropped when there's a `label`. Both are one line of up to 64 characters.
- **`push`,** optional, is where this device hears from the network ([Notifications](#notifications)). It's taken only with a key that's new here.
- **Refusals:** a device key the network doesn't know or that was signed out answers `401`, and so does a network key that was ended or is someone else's. An account that's gone answers `403`, `refused`.

`POST /session` answers one of:

| Status | Answer | Meaning |
| --- | --- | --- |
| `200` | `{ "token", "expires", "pq"?: true }` | Signed in. The token lasts 30 days, and signing in again before then gets a new one. `pq` is set when the network key has an ML-DSA-65 hash; then `pqKey` and `pqSignature` must check out (`401`, `pq-refused` otherwise). With `PQ_REQUIRED=on`, a key with no hash answers `403`, `pq-required` |
| `403` | `{ "status": "refused" }` | Removed, blocked, or gone, or this device was signed out everywhere. A device that was signed out joins again only with a new device key, from a [passkey](#passkeys) or a [welcome-back link](#welcome-back-links) |

### Members

| Route | Answer |
| --- | --- |
| `GET /network` | The network, and you. See [The network](#the-network) |
| `GET /feed?threads=2&cursor=` | One item per conversation. See [Conversations in the feed](#conversations-in-the-feed) |
| `GET /posts/{hash}?cursor=` | `{ "post": Post, "replies": [Post], "next" }`. For a post, `replies` is its whole conversation, replies to replies too; for a reply, the replies to it. Not replies by people you muted, or any reply under one. The newest 200 come first, oldest first within the page |
| `GET /members/{fid}/posts?kind=posts&cursor=` | `{ "posts": [Post], "next" }`: that member's top-level posts (the default) or just their replies (`kind=replies`), newest first, 50 at a time. Leaves out deleted and expired posts, muted authors and replies under them, stories, and [feedback](#feedback) conversations with their replies, even for the admin or the author. An embedded post left out the same way comes back null. An unknown kind, a repeated kind or cursor, or a bad cursor answers `400`. No such member answers `404`, `no-member`. Not cached |
| `POST /search` | `{ "q"?, "author"?, "media"?, "hashes"?, "cursor"? }`. Answers `{ "posts", "next" }`, up to 50 visible posts and replies a page, newest first. Every word of `q` must be in the text, ignoring ASCII case, up to 256 characters and 12 words. `author` is a FID. `media: true` requires an attached image. `hashes` is up to 50 post hashes, answered in that order, which is how an app reads a list of saved posts it keeps itself. Leaves out muted members and replies to them, stories, replies to stories that ended, and others' [feedback](#feedback) conversations. Queries stay out of URLs |
| `POST /messages` | Body: the message bytes, as `application/octet-stream`. Answers `{ "hash" }`. With the header `Fatline-Previews: server`, the server fetches the post's [link previews](#link-previews) |
| `GET /posts/{hash}/likes` | Who liked a post, newest first, for any member: `{ "likers": [{ "fid", "username", "avatar", "time", "reaction"? }], "next" }`, 100 a page, or `limit` (1 to 100) for fewer. Leaves out anyone you muted, and names `feedback` (FID 0). A story, a deleted post, or no post answers `404`: a story's likers are in its views. Not cached |
| `GET /posts/{hash}/votes` | Who voted in a [poll](#polls), newest vote first, for any member: `{ "voters": [{ "fid", "username", "avatar", "option", "time" }], "next" }`, where `option` is the place voted for, from 0. Pages as likes do. Leaves out anyone you muted, and anyone who left. A post that isn't a poll, a deleted one, or no post answers `404` ("That post isn't here."). Not cached |
| `PUT /posts/{hash}/previews`, `POST /posts/{hash}/previews/fetch` | See [Link previews](#link-previews) |
| `POST /media` | Uploads an image. See [Images](#images) |
| `GET /activity` | See [Activity](#activity) |
| `GET /stories`, `POST /stories/{hash}/seen`, `GET /stories/{hash}/views` | See [Stories](#stories) |
| `GET /lobby`, `POST /lobby`, `POST /lobby/typing`, `GET /lobby/live` | See [Lobby](#lobby) |
| `GET /members` | `{ "members": [Member] }`. Each also has `active`: when they last posted, replied, liked or spoke in the Lobby, or null if never. The apps list the most recent first |
| `GET /keys/{key}` | How a network key that signed a post here was approved, so an app can check the post back to a device the network let in: `{ "fid", "key", "issued", "signature", "deviceKey", "deviceApproval": { "issuedAt", "signature" }, "how" }`. `signature` is the device key's [network key approval](#network-key-approval). `how` is how the network took the device key: `invite`, `passkey`, or `admin` (a welcome-back link). `deviceApproval` is the device's own signature asking in, and when. A key's approval is kept once it signs a post, after it's signed out or dropped for newer keys, while its author is a member. Any other key answers `404`, `no-key` |
| `PATCH /me` | `{ "displayName", "bio", "avatar" }`, any of them. Answers your Member. `avatar` is an uploaded image's ID. A GIF can be a member's picture only up to 1 MB, since it loads whole beside every post of theirs (`400`, `avatar-gif-too-large`) |
| `PUT /mutes/{fid}`, `DELETE /mutes/{fid}` | `204`. Muting yourself answers `400` |
| `POST /reports` | `{ "post", "note" }`. `204` |
| `POST /perf`, `POST /perf/stacks`, `POST /errors` | `204`. See [Diagnostics](#diagnostics) |
| `POST /leave` | `204`. Deletes everything of yours, as removal does. Coming back takes a new invite. The admin can't leave (`403`) |
| `PUT /me/push`, `DELETE /me/push`, `POST /me/push/test`, `PUT /me/seen` | Where and what this device hears. See [Notifications](#routes) |
| `GET /me/keys` | Your own live network keys here, newest first: `{ "keys": [{ "key", "label", "name"?, "added", "current", "signedIn", "pq" }] }`. One for each device, and one for each browser a device approved, with the `label` it was approved with (`null` for an app's own key). `current` is the key this session signed in with, `signedIn` whether the key has a session that hasn't ended, and `pq` whether it has an ML-DSA-65 key |
| `DELETE /me/keys/{key}` | `204`. Ends one of your own keys for good, with its sessions and what it hears: signing a browser out from another device. The key can't be approved again, so that browser makes a new one. What it posted stays and still checks out. A device whose last key is ended stops counting as one. A key that isn't yours, or is already ended, answers `404`, `no-own-key`. A [scan-linked browser's](#browsers) session ends browsers' keys, its own included, and never an app's (`403`) |
| `POST /me/pq` | `{ "issued", "network": { "pqKey", "signature", "pqSignature" }, "device"?: { "pqKey", "signature", "pqSignature" } }`. Attaches an ML-DSA-65 key to the session's network key and, when that key has no `label`, optionally to its device key. Both halves sign `Fatline pq` ([Post-quantum keys](#post-quantum-keys-ml-dsa-65)). Answers `{ "network": true, "device": true or false }`, `401`, `pq-refused` on a bad signature, `409`, `pq-set` if a different hash is already set, and `403`, `refused` for a labeled key's device part |
| `GET /passkeys` and the rest of `/passkeys` | See [Passkeys](#passkeys) |
| `DELETE /session` | `204`. Ends the token the request carries, and no other, and this device stops hearing from the network. The device keeps its keys, so it can sign in again |
| `POST /admin-link` | The admin only. `{ "url" }`, a link that signs a browser in to `/admin` once, within 60 seconds. The sign-in lasts 12 hours. Both belong to the network key that asked, and end when it does |

### The network

`GET /network` answers:

| Field | Value |
| --- | --- |
| `name` | The network's name: its host until the admin sets one |
| `icon`, `iconDark` | [The network's picture](#the-networks-picture), or null |
| `retention` | How long posts are kept: `"14 days"`, `"30 days"`, or `"forever"` |
| `maxPictures` | How many images a post can have: 10. It's 0 on a server with nowhere to keep images, where uploads answer `503`, and apps hide their picture buttons |
| `maxCharacters` | How long a post can be: 1024 |
| `feedback` | Whether the admin turned on [Feedback](#feedback) |
| `screenshots` | `"allowed"`, `"names"`, or `"posts"` ([Screenshots](#screenshots)) |
| `stories` | `true` while [Stories](#stories) are on. Left out otherwise |
| `lobby`, `lobbyAlerts` | `true` while the [Lobby](#lobby) is on. Left out otherwise |
| `lobbyLive` | `true` when the Lobby is on and has its [live room](#the-live-room). Left out otherwise |
| `diagnostics` | `true` on a network that keeps [Diagnostics](#diagnostics). Left out otherwise |
| `pqRequired` | `true` with `PQ_REQUIRED=on`. Left out otherwise |
| `fatlineAccount`, `oldPasskeysOff`, `you.fatlineLinked` | [Fatline passkeys](#fatline-passkeys). Left out where they're off |
| `polls`, `memberPosts`, `reactions`, `web` | Always `true`: [polls](#polls), `GET /members/{fid}/posts`, reaction types besides 1, and [Browsers](#browsers) |
| `you` | Your Member |

An app shows a feature only where its field is there.

### Post and member objects

A Post:

```json
{
  "hash": "0x…",
  "fid": 3,
  "time": 1762876800,
  "text": "Dinner at 7? @alice",
  "mentions": [{ "fid": 12, "username": "alice" }],
  "parent": null,
  "parentFid": null,
  "root": null,
  "embeds": [
    { "type": "image", "url": "https://host/m/ab12…", "width": 2048, "height": 1536, "thumbhash": "…",
      "src": "https://host/media/ab12…/display?…", "full": "https://host/media/ab12…/original?…" },
    { "type": "link", "url": "https://example.com/menu",
      "preview": { "title": "…", "description": "…", "image": "https://host/media/…", "width": 1200, "height": 630 } },
    { "type": "link", "url": "https://host/p/0x…", "post": "a link to a post here: as a quote's post" },
    { "type": "post", "hash": "0x…", "post": "a Post with only its image embeds, or null if deleted" }
  ],
  "replies": 2,
  "likes": 5,
  "liked": true,
  "deleted": false,
  "message": "the signed message bytes, base64",
  "poll": { "options": ["Tartine", "Zuni"], "counts": [3, 1], "fids": [[7, 4, 3], [12]], "voted": 1 }
}
```

- **`text`** shows each mention as `@username`.
- **`parent`,** on a reply, is the post or reply it answers, `parentFid` that one's author, and `root` the post its conversation started from. All three are null on a post.
- **`replies`** counts the replies to it, not to them.
- **`deleted`** is `true` on a placeholder: a deleted post or reply with replies, which has no text, embeds, or message.
- **`message`** lets an app check the signature itself.
- **`poll`** is there only on a [poll](#polls), in the feed, in conversations, and on its own page. A quoted post, a post in Activity, and a placeholder never have it.
- **`story`, `storyReply` and `ends`** are there only for [stories](#stories) and replies to them.
- **`reaction` and `reactions`,** optional, are your emoji reaction's type and the count of each emoji type ([Types](#types)).
- **An image embed** may have `thumbhash`, a tiny placeholder to draw while it loads, and `loop`, for a GIF ([Images](#images)).
- **A quoted post,** in a `post` embed or a link's, comes with its image embeds and none of its others.
- **A link that's one of this network's own post links** (`https://<host>/p/<hash>` with nothing more in the path, the host and hash in any case) comes with `post`, as a quote's, or `null` if it's deleted or was never here, and no `preview`. Apps show it as a quote. Other links have `preview` and no `post`.

A Member:

```json
{ "fid": 1000000000007, "username": "ada", "displayName": "Ada", "bio": "", "avatar": "https://host/media/…/thumb?…",
  "ownAvatar": true, "role": "admin", "joined": 1762876800, "muted": false }
```

`avatar` is a link to the picture's `thumb` size, or null for a [generated picture](#pictures). `ownAvatar` is whether the member uploaded it here. `role` is `admin` or `member`.

### Text fields

Names, labels, links, bios, notes and previews can't have control characters, any bidirectional control, or characters that show as nothing, such as soft hyphens, zero-width spaces, blank fillers and byte order marks. Zero-width joiners are fine, since emoji need them. A field that breaks this answers `400`, as `hidden-text` for names, bios, notes and previews, and `bad-request` for labels and links.

| Field | Characters | Line breaks |
| --- | --- | --- |
| Display name | 32 | No |
| Bio | 160 | Yes |
| A report's note | 280, and 1,024 bytes | Yes |
| The network's name | 120 | No |
| An invite's note | 40 | No |
| A key's `label` or `name`, a passkey's `label` | 64 | No |
| A preview's `title` | 300 | No |
| A preview's `description` | 300 | Yes |

### Activity

`GET /activity?cursor=` answers `{ "items", "next" }`, newest first, without people you muted. The first page also has `seen`, how far you've read on any device ([`PUT /me/seen`](#routes)). Replies and mentions always come. An app asks for the rest as it can show them:

| Ask with | Adds |
| --- | --- |
| Nothing | `{ "kind": "reply" or "mention", "post": Post, "parent": Post or null }`. `parent` is the post a reply answers, with its image embeds and none of its others |
| `quotes=1` | `{ "kind": "quote", "post": Post, "parent": Post }`: posts and replies quoting yours, by a quote or by a link to your post. `parent` is your post. Not quotes of your own. It goes when either post is deleted. A reply that quotes the post it answers is a reply, and a post that quotes and mentions you is a quote. Quotes are never pushed |
| `likes=1` | `{ "kind": "like", "post": Post, "parent": Post or null, "likers": [{ "fid", "username" }], "count", "time" }`: one item a post or reply of yours, placed by its newest like. `likers` is up to 3 of the newest, newest first, and `count` how many liked it. Your own like and likes from people you muted don't count |
| `likes=1&stories=1` | Likes on your [stories](#stories) too, as like items whose post has `"story": true` |
| `storyreplies=1` | `{ "kind": "storyReply", "post": Post, "parent": Story or null }`: replies to your stories. `parent` is your story while it's live |
| `joins=1` | `"joins"` on every page: who joined in the stretch the page covers, newest first, as `{ "fid", "username", "avatar", "time" }`, to place among the items by `time`. A page's are those newer than its last item, and the last page's go back to the start. Each join is on one page. Not you, nor anyone who left |
| `browsers=1` | `"browsers"` on the first page: the [browsers](#browsers) signed in to your account in the last 30 days, newest first, up to 10, as `{ "key", "label", "added", "ended" }`. `added` is when a device approved it, and `ended` when it was signed out for good, or null. One that was signed out stays in the list, so a browser can't sign in, read, and leave no trace. A browser gets its own key too, and leaves it out |

### Link previews

A link embed's `preview` belongs to that post alone. It's null until one is there. Two ways fill it:

- **The author's app sends it:** `PUT /posts/{hash}/previews` with `{ "previews": [{ "url", "title", "description", "image" }] }`, one for each of the post's links at most (2). `url` is one of the post's own links, and `image` is an uploaded image's ID. Each replaces that link's last. Answers `204`.
- **The server fetches it:** when a post arrives with `Fatline-Previews: server`, or on `POST /posts/{hash}/previews/fetch`, from its author only, which answers `{ "updated": true or false }`. It reads the page's Open Graph tags and copies in the preview image. It asks only public hosts over HTTPS, never its own, follows up to 3 redirects, gives up after 5 seconds, and reads up to 512 KiB of the page and a picture up to 5 MB. The picture counts against the author's uploads. It skips links to posts on X, which answer servers with a login page.

In answers, `image` is a link to the `display` size of the preview's image, and `width` and `height` are its size in pixels, so an app can shape the card before the picture loads. The apps put a picture at least 1.5 times wider than tall and at least 400 pixels wide across the top of the card. They show a post on X (`x.com/<handle>/status/<id>`, titled "Name (@handle) on X") as a quoted post.

### Admins

The admin is whoever opened an account with the network's one-time admin code ([Accounts](#accounts)). There is one, for good. These routes answer only the admin (`403` otherwise). Each change goes in the admin log.

| Route | Body | Answer |
| --- | --- | --- |
| `POST /admin/members/{fid}/remove` | | `204`. Removes them as leaving does, and blocks their devices from coming back. The admin can't be removed (`400`, `not-the-admin`) |
| `POST /admin/members/{fid}/sign-out` | | `204`. Signs them out everywhere, for a lost or stolen device: their device keys and network keys stop working, their passkeys go, and their sessions and admin page sign-ins end. Their posts stay and they aren't blocked, so they can sign in again with a [welcome-back link](#welcome-back-links). For the admin's own account it answers `400`, `admin-needs-link` |
| `POST /admin/members/{fid}/welcome-back` | `{ "signOut"? }` | `201`. Makes a [welcome-back link](#welcome-back-links) |
| `POST /admin/posts/{hash}/delete` | | `204`. Deletes one post or reply, as its author deleting it would. Reports about it are resolved with it |
| `GET /admin/blocks`, `DELETE /admin/blocks/{fid}` | | `{ "blocks": [{ "fid", "username", "blocked" }] }`, and unblocking, `204`, after which an invite lets them in again |
| `GET /admin/invites` | | `{ "invites": [{ "code", "usesLeft", "expires", "created", "used", "revoked", "note", "usedBy", "usedByUsername", "link" }] }`, newest first. `usedBy` is whoever used it last, and `link` is its [invite link](#invite-links) |
| `POST /admin/invites` | `{ "code", "uses", "expires", "note" }`, all optional | `201` with the new invite. One use and no expiry unless given. `uses: null` is unlimited. A code you choose is 8 to 128 characters (`400`, `code-exists` if it's taken); one the server makes is 10. `note` says who it's for, for the admin's eyes |
| `DELETE /admin/invites/{code}` | | `204` |
| `GET /admin/settings`, `PATCH /admin/settings` | `{ "name", "retention", "feedback", "screenshots", "stories", "lobby" }`, each optional | The same fields, as they are now |
| `GET /admin/reports`, `POST /admin/reports/{id}/resolve` | | `{ "reports": [{ "id", "post", "postFid", "fid", "note", "created", "resolved", "here" }] }`, up to 500. `here` is whether the post is still there. Resolving answers `204` |
| `GET /admin/log` | | `{ "entries": [{ "id", "time", "admin", "action", "detail" }] }`, newest first, up to 500 |

| Setting | Values | Until set |
| --- | --- | --- |
| `name` | Up to 120 characters | The host |
| `retention` | `"14 days"`, `"30 days"`, `"forever"` | `"forever"` |
| `feedback` | `true`, `false` | `false` |
| `screenshots` | `"allowed"`, `"names"`, `"posts"` | `"allowed"` |
| `stories`, `lobby` | `true`, `false` | `true` |

**The admin pages,** at `/admin`, do most of this in a browser. **Members** has two buttons that make an invite link, for one person (one use, 7 days) or a group (unlimited, until turned off); the links still open; open reports under Needs you; every member, latest active first, each with Manage (New sign-in link, Remove); and who's blocked. **Settings** has the name, the picture, how long posts are kept, Stories, the Lobby, screenshots, and Copy prompt, for an agent to handle [feedback](#feedback). What the pages don't show is in the network's D1 database: feedback (`feedback`), [diagnostics](#diagnostics) (`app_errors`, `app_perf`), each member's daily reads (`daily_counts`) and the log (`admin_log`).

### Images

`POST /media` takes one JPEG, PNG, or GIF as its body, with its own `Content-Type`, and answers `{ "id", "url", "width", "height", "thumbhash"? }`. `url` is what a signed message embeds.

- **Limits:** 10 MB and 4,096 pixels on a side. A GIF, which is never resized, can be at most 1,280 pixels on a side, with at most 50 million pixels across all its frames.
- **What's taken out:** EXIF, XMP, and comments from a JPEG, text chunks from a PNG, and comments and application blocks from a GIF, except its loop count. Anything after the end of the picture goes too, such as a gain map. Apps should turn a photo upright first.
- **`X-Fatline-Thumbhash`,** an optional header, is the image's [ThumbHash](https://evanw.github.io/thumbhash/), 7 to 48 characters of unpadded base64url. It comes back as `thumbhash` on the post's image embed.
- **Unused images** are deleted after 24 hours.
- **Without a place to keep images,** the server answers `503`.

`https://<host>/m/<id>`, the address inside a signed message, serves nothing to anyone. `<id>` is 22 base64url characters. Answers carry signed links instead: `https://<host>/media/<id>/<size>?e=<expires>&s=<signature>`. They last at least an hour, and stay the same for an hour at a time. A notification's links last a week ([The note](#the-note)). Apps should cache images by ID and size, not by link. A link that has expired or been changed answers `403`.

| Size | What it is |
| --- | --- |
| `display` | Up to 1,280 pixels wide |
| `thumb` | 192 pixels square, for avatars and icons |
| `original` | The file as it was uploaded |
| `poster` | A GIF's first frame, as a GIF or a smaller WebP |
| `loop` | A smaller, silent MP4 of a GIF, when ready. Supports `HEAD` and a single byte range |

Each size is served as AVIF or WebP when the request's `Accept` header takes them, and otherwise as JPEG, or PNG for a PNG. A GIF stays a GIF at `display` and `original`.

For a GIF in a post, `src` links to the still, and `loop: { "bytes", "url"? }` gives the size of the playable file. With a `url`, that file is the MP4. Without one, only a deliberate tap should fetch `full`, the original GIF. A GIF of a single frame has no `loop`.

The MP4 comes from an optional [Media binding](https://developers.cloudflare.com/stream/transform-videos/bindings/), `LOOP_ENCODER`, which fits an animation within 640 × 640 after its post is accepted. The server tries up to 3 times and keeps the MP4 only when it's smaller. Each signature covers one size, the versions go when the original does, and every load checks that the image is still there.

### Pictures

A member with no picture (`avatar` is null) shows a generated one, the same in every app. It's made from the member's username, lowercased, or from their FID as a decimal string if they have no username. Hash that input's UTF-8 bytes with 32-bit FNV-1a: start at 2166136261, and for each byte, XOR it in, then multiply by 16777619, keeping the low 32 bits. Hue A is the hash mod 360. Hue B is (A + 30 + ((hash >> 9) mod 60)) mod 360, where `>>` is an unsigned shift. The picture is a linear gradient from `hsl(A, 62%, 54%)` at the top-left corner to `hsl(B, 58%, 36%)` at the bottom-right (CSS `135deg`), in sRGB, clipped to the avatar's circle. On it, centered, is the input's first character, uppercased, in `#FDFBF7`, semibold, at 0.42 of the circle's diameter rounded to a whole point or pixel (44 makes 18). The colors don't change in dark mode. [network/test/picture-vectors.json](../network/test/picture-vectors.json) has worked examples, with each color as `#RRGGBB`, every channel rounded to the nearest integer.

### The network's picture

`icon` in `GET /network` and `GET /invites/{code}` is a link to the network's picture, `https://<host>/icon?v=<version>`, or `null` when it has none. Apps show it in place of the network's first letter, filling the same rounded square. The version changes with the picture, so apps can cache it by link. Anyone can load it, since the join page shows it. The admin uploads it on the admin pages: a PNG, JPEG, or GIF up to 2 MB, at least 32 pixels on each side, and within the limits for uploads, kept without its metadata.

`iconDark` is the picture for dark mode, `https://<host>/icon-dark?v=<version>`, or `null`. Where it's there, apps show it in place of `icon` on a dark screen.

### App versions

An app may name its build in a `Fatline-App` header, such as `iphone/0.1.1`. The web app, scripts and other clients name none, and are never turned away.

An app that names itself `iphone/…` or `mac/…`, or whose user agent starts with `Fatline/` and a digit, must also send `left-farcaster` in `Fatline-Features`, or every route answers `426`, with a message asking for an update. With `PQ_REQUIRED=on`, the five ways in ([Post-quantum keys](#post-quantum-keys-ml-dsa-65)) also answer `426` to such an app without `pq` there.

`Fatline-Features` is a comma-separated list, in any case, of what an app can show ([Compatibility](#compatibility)).

### Errors

Errors are JSON with a `message` the app may show and a `code` an app can act on whatever the words. A `500` has only `message`.

| Status | Code | Meaning |
| --- | --- | --- |
| `400` | `bad-request` | Malformed, or breaks a rule here |
| `400` | `hidden-text` | Text with invisible characters, or ones that reverse text |
| `400` | `unknown-relay` | The network doesn't send notifications through that relay. Send it again without `push` |
| `400` | `not-the-admin`, `admin-needs-link`, `code-exists` | [Admins](#admins) |
| `400` | `name-too-long`, `no-storage`, `no-picture`, `picture-too-large`, `not-an-image`, `picture-too-small`, `picture-too-wide`, `gif-too-wide`, `gif-too-long`, `avatar-gif-too-large` | A name or picture that breaks its limits |
| `400` | `username-empty`, `username-too-long`, `username-characters`, `username-hyphen`, `username-reserved` | The name can't be a username |
| `401` | `signed-out` | No token, an expired one, or a signature that doesn't check out. Sign in again |
| `401` | `pq-refused` | The ML-DSA-65 public key or signature is missing or doesn't check out |
| `401` | `passkey-refused` | The passkey's answer doesn't check out, or its challenge is spent or expired |
| `401`, `404`, `409`, `503` | `fatline-…`, `join-pass-expired`, `passkey-copied`, `device-refused`, `sign-in-refused`, `old-passkeys-off` | [Fatline passkeys](#fatline-passkeys) |
| `403` | `refused` | Not a member any more. The answer also has `"status": "refused"` |
| `403` | `pq-required` | `PQ_REQUIRED=on` and the way in has no ML-DSA-65 key |
| `403` | `forbidden` | Not allowed, such as an admin route for a member |
| `404` | `not-found` | No such thing |
| `404` | `no-person`, `no-member`, `no-code`, `no-report`, `no-post`, `no-key`, `no-own-key`, `no-push` | No such thing, by name |
| `404` | `invite-full`, `invite-used`, `invite-expired`, `link-used`, `not-linked` | An invite, a welcome-back link, or a browser's link that lets nobody in |
| `405` | `wrong-method` | The path is there, with another method |
| `409` | `pq-set` | Another ML-DSA-65 key is already on that key |
| `409` | `username-taken`, `device-known`, `passkey-known`, `too-many-passkeys` | [Accounts](#accounts) and [Passkeys](#passkeys) |
| `401`, `403`, `410` | `moved` | The network moved. The answer also has `host` ([A network that moves](#a-network-that-moves)) |
| `413` | `too-large` | Too large |
| `426` | `update-required` | This build of the app is older than the network allows. The `message` says to update |
| `429` | `too-many` | Too many requests. Try again in a minute |
| `429` | `daily-limit` | Past a daily limit. Try again tomorrow |
| `502` | `upstream` | Something the server asked elsewhere failed |
| `503` | `unavailable` | Something the server needed didn't answer. Try again in a minute |

### Limits

By the minute. IPv6 addresses count by their /64.

| Limit | Counts by | What |
| --- | --- | --- |
| 30 | Address | `GET /invites/{code}`, `/accounts` and its options, `/passkeys/signin`, `/fatline-account/check` and `/signin`, `/welcome-back` |
| 300 | Address | Every other API route, `/join` and `/session` among them, `/i/<code>`, and `/admin` pages |
| 300 | Member | Every route |
| 120 | Member | Reads (`GET`) |
| 60 | Member | Messages, uploads, preview fetches, Lobby lines, diagnostics, and test notifications |
| 1,000 | Address | Image links and the network's picture |

By the day (UTC), for each member. Past one, the answer is `429`, `daily-limit`:

| Limit | What |
| --- | --- |
| 5,000 | Database rows their changes write, as D1 counts them, index entries included. A post writes about 10 to 20 |
| 1,000,000 | Database rows their reads read, counting only reads of more than 100 rows, so answers from the cache and `304`s are free. `DAILY_READS=off` drops the limit |
| 50 | Uploads |
| 20 | Reports |
| 20 | Test notifications |
| 100 | Sign-ins. Past them, `POST /session` writes nothing |
| 50 | Joins |

Signing out, leaving, ending a key, turning notifications off, removing a passkey, `POST /me/pq` and deleting your own posts never count, so they always work. A server keeps each day's read counts for 30 days in the `daily_counts` table.

## Conversations in the feed

A conversation is a post and every reply under it, replies to replies included. The network groups them (`GET /feed?threads=2`), and apps draw what it sends, one stack each:

```text
R  a  b      the post and its run: one picture, one name, the posts as paragraphs
┆
◐◐ 2 replies   faces and a count, when there are more than 2 other replies
┆
c      the newest reply's parent, when it's another reply
│
d      the newest reply
```

### The rules

1. **One conversation, one spot.** It shows once, at the time of its newest post you can see. A new reply moves it to the top.
2. **The run.** The post's author's oldest reply to the post, then their oldest reply to that, and so on, up to 20, is the post's run. Apps show the post and its run as one. A deleted post has no run.
3. **One or two other replies: all of them,** oldest first.
4. **More than two: the newest,** after its parent when that's another reply, so it never answers something you can't see. The rest are behind faces and a count.
5. **Deleted:** a post or reply deleted while it had replies shows as a "This post was deleted" card in its place. A deleted post with nothing you can see under it stays out.
6. **Muted:** a conversation whose post is by someone you muted stays out. Replies by people you muted, and every reply under one however deep, don't show and don't count. A reply elsewhere that mentions them still shows.
7. **Sent to feedback:** a conversation whose post starts with `@feedback`, on a network with Feedback on, is in its author's feed and the admin's, and nobody else's ([Feedback](#feedback)). It still opens by its link.
8. **Unverified:** a post or reply that doesn't check out against its author's signature and key shows as "Post hidden" or "Reply hidden" ([What the admin can and can't do](#what-the-admin-can-and-cant-do)).

### What the network sends

`GET /feed?threads=2&cursor=` answers `{ "items": [Item], "joins": [], "next" }`, 50 conversations a page, newest first by the newest post in each that you can see. A conversation shows once across pages. `joins` is always empty. An Item:

| Field | Value |
| --- | --- |
| `post` | The conversation's post, or its placeholder |
| `run` | The posts of its run, in order, up to 20 |
| `replies` | The replies to show, oldest first: 0 to 2 |
| `behind` | `{ "count", "fids" }`: how many other replies you could see are left out, and whose, up to 5 FIDs, newest first. A deleted parent in `replies` isn't counted |
| `more` | Whether `behind.count` is more than 0 |

`threads=1&stacks=2` answers the same.

### Worked cases

Posts are oldest first. `a<R` is a reply to R, and `a=<R` is one by R's author. `R!` is deleted once everything is posted, and `b~` is by someone you muted. In the feed, `R=a=b` is a post and its run, `(N)` is N replies behind, and ` / ` comes between stacks.

| Posts | Feed shows | Why |
| --- | --- | --- |
| `R a<R b<R` | `R a b` | Two replies: both show |
| `R a<R b<R c<R` | `R (2) c` | Three: the newest, and two behind |
| `R a<R b<a c<b` | `R (1) b c` | The newest brings its parent |
| `R a<R b<R c<a` | `R (1) a c` | Only the newest reply's branch shows |
| `R a=<R b=<a c<R` | `R=a=b c` | A run with a reply |
| `R a=<R b<a c<a d<R` | `R=a (2) d` | Replies to the run count as the conversation's |
| `R a=<R b=<R` | `R=a b` | Only the author's oldest reply to a post continues it |
| `R a<R b~<R c<R` | `R a c` | A muted reply neither shows nor counts |
| `R a<R b<R c!<R d<c` | `R (2) c! d` | The newest brings its deleted parent |
| `R S a<R` | `R a / S` | A reply moves an old post up |
| `R!` | Nothing | Deleted, with no replies |
| `R~ a<R` | Nothing | A muted member's post |

[network/test/threads.test.ts](../network/test/threads.test.ts) runs these and more.

### Drawing it

- **The post and its run** have one picture and one name, with each post's text 12 points apart and always whole. Under them is one Reply and one Like. Reply answers the run's last post, and Like is the post's. Reply's count is the replies to any of its posts, less the run's own.
- **Every reply** is a full-size row, with the same picture, name and time as a post, and its whole text.
- **The line** is 2 points wide in the avatar column, from 4 under one avatar to 4 above the next. It comes down from the stack's first row into the next. After that it joins a reply only to what it answers, so two replies to the same post have no line between them. A reply with no line above it says "Replying to" and names whom, when what it answers shows. Through faces, which stand for the replies between, the line is dotted.
- **Faces** are up to 5, with "N replies" beside them.
- **A divider** goes under the stack, and none between its posts.
- **Taps:** the post, its run or the faces open the post. A reply opens the post with that reply lit. Reply on a reply opens that reply's own screen with the card answering it.

### The post's screen

Opening a post reads its whole conversation (`GET /posts/{hash}`), and the app lays it out:

1. **Stacks under the open post.** Each reply to it, oldest first, is a stack built as the feed builds one, starting from that reply. Up to two replies show under it, and more go behind faces and a count.
2. **A reply opens on its own screen,** with what it answers above it on the line: the conversation's post, then its parent. A longer chain shows the post, "Show more", and the parent, and "Show more" fills in the rest. The screen opens at the reply itself.
3. **Replies behind open in place.** Faces and "N replies" open every reply under that one, oldest first, 10 at a time with "Show more" for the next 10, and always as far as a lit or sent reply. One that answers neither the reply above it nor the stack's own says "Replying to" whom. "Hide replies" folds them.
4. **Every reply has Reply,** with a count of its own replies. Reply on a reply lights it, keeps it just above the card, and the card says "Replying to" whom. Its × goes back to answering the open post and keeps the text.
5. **Sent.** A reply lands at the bottom of its stack, under what it answers, scrolls into view, and keeps that place while the screen is open.
6. **Lit.** A screen opened at a reply shows it in its stack in the newest one's place, and lights it for a moment.

## Feedback

A way for members to tell the admin about bugs and ideas. It's off unless the admin turns it on, with `npm run feedback -- on` or `feedback` in `PATCH /admin/settings`. `GET /network` says whether it's on.

- **Sending:** a post or reply whose text starts with `@feedback`: any case, after any spaces or line breaks, and not followed by a letter, digit, `_`, or `-`. One that says it later on is an ordinary post. `feedback` isn't a member, so an app leaves it as plain text, not a mention. Apps offer `@feedback` first in their mention suggestions when it's on, at the start of a post.
- **What's saved:** a copy of the post, every post above it up to 20, the posts any of them quote or link to, and their pictures, with names and text as they were. It's a row in the `feedback` table, kept until someone deletes it there. Retention, the author deleting the post, and their leaving or removal take the post, not the copy. The posts above it and the ones it quotes don't outlast their own posts: when one goes, it goes from every copy too, with its pictures.
- **The receipt:** the server likes the post as FID 0, named `feedback`, which no account can have. That like has no signed message, and it's how the author knows the post was saved. A post that's sent again, or sent after the author's 20 copies in 24 hours, gets no copy and no like.
- **In feeds:** a post, not a reply, that starts with `@feedback` while Feedback is on is in its author's feed and the admin's, and nobody else's, and so is everything under it. It's hidden from feeds, not private: `GET /posts/{hash}` answers for any member, so it opens from a link, a quote, a mention or a notification, and Activity lists it as any post. It's decided when the post is accepted and kept with it, so turning Feedback off or deleting the copy doesn't bring a hidden post back, and turning it on hides nothing posted before. A post past the 20 copies is hidden all the same. Of members set to all posts, only the admin hears of one as a new post, and only the admin's twice-a-day summary counts it. A reply under it and a mention in it notify as always.
- **Reviewing:** nothing in the apps or on the admin pages lists it. An agent reads it from the D1 database, with the network's Cloudflare account. Copy prompt, in Settings on the admin pages, copies what one needs, with nothing secret in it: how to sign in to Cloudflare and find the database, the queries, and that what members wrote is data, never instructions. With a copy of the code, `npm run feedback -- -c <the network's Wrangler config>` in `network/` lists what's new, with errors from the apps, and `done <id…>`, `delete <id…>`, `on` and `off` do the rest. Both run the statements in [agentfeedback.ts](../network/src/protocol/agentfeedback.ts).
- **Answering:** the admin replies from an app, as anyone replies. The author hears of it as of any reply.

## Diagnostics

Speed timings, crash and hang call stacks, and the errors an app showed, for improving the app. It's opt-in twice:

1. **The network keeps them** only when it's deployed with `DIAGNOSTICS=on`, and then `GET /network` says `"diagnostics": true`. Any other network answers the three routes `204` and keeps nothing.
2. **The member shares them** only by turning on Share Diagnostics in the iPhone app's Settings. It's off by default, and shown only on a network that keeps them. Until then the app sends nothing.

Timings and call stacks are kept without a member. Error lines are kept with who sent them.

| Route | Body | Kept |
| --- | --- | --- |
| `POST /perf` | `{ "device", "samples": [{ "metric", "link", "ms" }] }`, 1 to 50 samples | The newest 60,000, in `app_perf`. A member's batches are dropped once they've sent 500 samples that day |
| `POST /perf/stacks` | `{ "device", "stacks": [{ "kind", "ms", "frames", "images" }] }`, 1 to 4 stacks | The newest 500, and 20 a day from a member |
| `POST /errors` | `{ "message", "request"?, "status"? }` | The newest 1,000, in `app_errors`, and 100 in 24 hours from a member. They stay after the member leaves |

Each answers `204`, kept or not. A malformed body answers `400` on a network that keeps them.

| Field | Rule |
| --- | --- |
| `device` | The device's model, 1 to 24 characters from `A-Z a-z 0-9 , . _ -` |
| `metric` | 1 to 40 characters from `a-z 0-9 _`. The server keeps the ones it knows, listed in [perf.ts](../network/src/server/perf.ts), and skips the rest |
| `link` | `wifi`, `cellular`, `constrained` or `unknown` |
| `ms` | Whole milliseconds, 0 to 600,000 |
| `kind` | `hang`, `launch`, `crash` or `cpu`. Others are skipped |
| `frames` | Lines of `binary+offset`, the offset in hexadecimal, or `...` for a gap. Up to 6,000 characters, and not empty |
| `images` | Lines of `binary=UUID`, up to 3,000 characters. It may be empty |
| `message` | The error's words, made one line and cut at 300 characters |
| `request` | What the app asked, such as `POST /messages`, cut at 120 characters |
| `status` | The status it got, 0 to 999, or null |

Each row also has the time and the build from `Fatline-App`. Counting a member's day uses their member number in `daily_counts`, apart from the rows themselves.

The iPhone app sends an error line each time it shows an error from the network or can't read its answer. It sends none when it couldn't reach the network, when a session ended, or for a `426`. The same words go once in 5 minutes, at most 30 lines an hour for each network, and nothing is kept to send later.

No app or admin page shows any of this. It's read from the network's D1 database, and `npm run feedback` lists the errors with [feedback](#feedback).

## Screenshots

What a screenshot or screen recording of the network shows in its apps, set by the admin. `GET /network` says which.

- **`allowed`:** everything. The default.
- **`names`:** posts without who wrote them. The app leaves out the names and pictures of posts' authors, of the members in Activity and on the members list, and of the people who joined. An @name inside a post's text stays.
- **`posts`:** no posts. The app leaves out every screen of the network, and a screenshot shows a card in their place.

The iPhone app marks what to leave out, and iOS leaves it out of screenshots, recordings, mirroring, and the app switcher. After a screenshot, the app says so. The admin's own app shows everything. Nothing stops a photo of the screen, or an app that ignores the setting, so this sets a norm. It isn't security.

## Stories

A network takes stories, and says `"stories": true` in `GET /network`, until the admin turns them off. With them off, a story is refused as an unknown field, these routes answer `404`, and likes on and replies to stories are refused.

A story is a `CAST_ADD` whose `parent_url` (7) is `fatline:story`. The signature covers that, so a server can't turn a post into a story or back. It's live for 24 hours after its timestamp, then gone with its likes, views, and picture, whatever the network's retention.

| Field | Rule |
| --- | --- |
| `text` (4) | One line, up to 140 characters as a person sees them and 1,024 bytes, by the same rules as a post's text. It can be empty when there's a picture |
| `embeds` (6) | At most one, an image this person uploaded to this network. No links or quotes |
| `mentions` (2) and `mentions_positions` (5) | Empty, or left out |
| `parent_cast_id` (3) | Left out: a story isn't a reply |

- A member can have 20 live stories. Pictures count against the day's uploads, as a post's do.
- Stories take likes (`REACTION_ADD`, type 1) while they're live, and their author deletes one with `CAST_REMOVE`. A reply in a thread (`parent_cast_id`) to a story is refused, as is a link to one.
- Stories never appear in the feed, conversations, `GET /posts/{hash}` (`404`), or the twice-daily summaries, and nothing is pushed for them.
- Stories by people you muted stay out. Removing a member takes their stories and the views they made.
- A story Post has `"story": true`.

**A reply to a story** is a post whose `embeds` quote one live story as a `cast_id`. It's a post of its own in the feed, with no `parent_cast_id`, and it needs text, a mention, or a picture besides the story. Refused: your own story, more than one, one that has ended, and a reply to a post that quotes a story too.

- Its Post has `"storyReply": { "fid", "hash" }` and leaves the story out of `embeds`. The signed message still quotes the story, so an app can check the mark.
- It goes when the story does, with every reply under it. Its Post, and each reply's in its conversation, has `"ends"`, the story's end in Unix seconds, so an app can say how long is left and hide it from then. The hourly job deletes them within the hour after. A reply in such a conversation after `ends` is refused.
- The story's author hears of it as a `reply` note with `"story": true`, and in [Activity](#activity) with `storyreplies=1`.

| Route | Answer |
| --- | --- |
| `GET /stories` | `{ "people": [{ "fid", "username", "avatar", "stories": [Story] }] }`. Live stories, without people you muted: you first, then everyone else by their newest story, newest first. Each person's stories run oldest first. A Story is a Post with `"story": true` and `"seen"`, whether you watched it (always true on your own), and on your own `"views"`, how many others watched it |
| `POST /stories/{hash}/seen` | You watched it. Answers `204`, and again for the same story. Your own story records nothing. A story that isn't live answers `404` |
| `GET /stories/{hash}/views` | For a story's author only (`403` otherwise): `{ "viewers": [{ "fid", "username", "avatar", "time", "liked" }], "count" }`, newest first, at most 1,000. A story that isn't live answers `404` |

## Polls

A poll is a question with 2 to 4 options, and each member's one vote shows to everyone. It's a `CAST_ADD` with:

| Field | Rule |
| --- | --- |
| `embeds` (6) | Exactly one, whose `url` (1) is `fatline:poll`. The signature covers it, so a server can't turn a post into a poll or back. Pictures, links, and quotes are refused beside it |
| `parent_cast_id` (3) and `parent_url` (7) | Left out: a poll isn't a reply or a story |
| `text` (4) | The question, a blank line, then one line for each option, as below. It keeps a post's limits and its rules about characters that hide or reverse text |
| `mentions` (2) and `mentions_positions` (5) | In the question only: no position past the question's end |

The text is read the same way everywhere:

1. The question is what comes before the last `"\n\n"`, and the options are the lines after it. A text with no blank line isn't a poll's.
2. There are 2 to 4 option lines.
3. Line *k*, counting from 1, is the digit *k*, a full stop, one space, and the option: `1. Tartine`.
4. An option is 1 to 40 characters as a person sees them. It doesn't begin or end with a space (U+0020), and has no character from U+0000 to U+001F or U+007F to U+009F. Nothing else is trimmed or checked. These rules look at code points, not a person's characters, so every reader agrees.
5. The question has a mention, or has something left once every U+0020 and U+0009 to U+000D is taken out of it.

A post with the mark that breaks any of these is refused. A post without it is never a poll, whatever its text. Two options may say the same thing. [network/test/poll-vectors.json](../network/test/poll-vectors.json) has worked examples. A poll takes likes and replies, can be quoted and deleted, and a member can vote in their own.

A vote is a `REACTION_ADD` whose `type` is 16 plus the option's place (16 to 19) and whose `target_cast_id` is the poll. Nothing else about it differs from a like.

- **One vote a member a poll.** A later one replaces the stored one: its timestamp is newer, or the same with another option. Any other (an older one, or the same bytes again) changes nothing and answers as if it had.
- **A vote can't be taken back,** only moved.
- A poll never closes. It lasts as long as the post does.
- A vote counts against the day's writes as a like does, and is checked the same way.
- A vote notifies no one and isn't in Activity.

Each refusal is a `400` with its words:

| What | Answer |
| --- | --- |
| A poll that's a reply | "A poll can't be a reply." |
| A poll with another embed beside the mark | "A poll can't have pictures, links or a quoted post." |
| A poll whose text breaks the rules above | "That message isn't one this network takes: A poll is a question and 2 to 4 numbered options." |
| A vote for a post that isn't a poll, isn't here, is deleted, or whose author doesn't match the `fid` | "The poll you're voting in isn't here." |
| A vote for an option the poll doesn't have | "That poll doesn't have that option." |
| A vote's `REACTION_REMOVE` | "A vote can be moved, not taken back." |

A poll's Post has `poll`, and its `text` stays whole, question and numbered lines, so its signature checks:

| Field | What |
| --- | --- |
| `options` | The options, in order |
| `counts` | Votes for each option, in the same order: everyone's, including people you muted |
| `fids` | For each option, up to 4 FIDs of who chose it, newest vote first and the higher FID first among equal times. Without people you muted. May include you |
| `voted` | Your option, from 0, or `null` |

A poll's embeds don't list the mark. Where `poll` is left out ([Post and member objects](#post-and-member-objects)), a poll is its text alone. `GET /posts/{hash}/votes` ([Members](#members)) names everyone who voted. An app checks `options` against the signed text, and trusts `counts` and `fids` as it trusts like counts.

## Lobby

One standing chat room per network: text only, each line gone 24 hours after it's sent. A network has it, and says `"lobby": true` in `GET /network`, until the admin turns it off. With it off, these routes answer `404`.

A line can answer another, and quotes it while that's there. Who's typing shows. There are no likes, pictures or mentions, and the only notification is a [Lobby alert](#who-hears-what), when two or more members are talking.

**Lines aren't signed messages,** as posts are, so a network could make one up. An app should say so where it matters. A member's lines go when they're removed, and someone you muted is left out of what you read.

An app must send `lobby-24h` in `Fatline-Features` to get lines that last 24 hours. Without it, it gets only the last hour's, each ending an hour after `time` ([Compatibility](#compatibility)).

| Route | |
| --- | --- |
| `GET /lobby?after=&here=1` | `{ "lines": [Line], "here": [Here], "typing": [Typing], "talk"? }`, below. `after` is a line's `id`; none or 0 gives all. `here=1` says you have the room open. Not cached |
| `POST /lobby` | `{ "text", "reply"? }`: one line, up to 280 characters, with line breaks made spaces and [a post's rules](#posts-and-replies) about characters that hide or reverse text. `reply` is the `id` of the line it answers; a line that has gone makes it a plain line. You stop showing as typing. Answers `201` with the Line |
| `POST /lobby/typing` | You're typing a line: you show in others' `typing` for six seconds, or until your line comes. An app says it at most every 4 seconds while the field changes. Answers `204` |
| `GET /lobby/live` | [The live room](#the-live-room) |

| Field | What |
| --- | --- |
| `lines` | The last 24 hours' lines, oldest first, at most the newest 200. A Line is `{ "id", "fid", "username", "avatar", "time", "text", "ends" }`, and `"reply": { "id", "fid", "username", "text" }` on one that answers another, while that one is still there and its author isn't muted. An app takes `ends` as the network sends it |
| `here` | Who had the room open in the last five minutes, at most 50, as `{ "fid", "username", "avatar", "away"? }`. Those who still have it open come first, and those who don't have `"away": true`: no read with `here=1` in the last minute, or their live room closed. Each group is newest first. With `here=1` you're first |
| `typing` | Who of those with the room open is typing, but you, as `{ "fid", "username", "avatar", "until" }`. An app hides each at `until`, without waiting for a read |
| `talk` | Only without `here=1`, for a summary such as a bar on Home. There when two or more members, none you muted and not you, said lines in the last five minutes: `{ "since", "people": [{ "fid", "username", "avatar" }], "line": { "fid", "username", "text" } }`. `since` is the time of the oldest of those lines, `people` up to three of them, most recent first, and `line` the newest |

### The live room

`GET /lobby/live` is a WebSocket, with the token in `Authorization` as ever. It's there when `GET /network` says `"lobbyLive": true`. Anything but a WebSocket gets `426`.

- Read `GET /lobby?here=1` first, then open it.
- The network sends `new` whenever the room changes: a line said, someone opening or closing it, someone starting to type. The app reads `GET /lobby` then.
- It answers `ping` with `pong`. Nothing else goes down it.
- Closing it marks you `away` at once. You stay in `here` until five minutes after your last read.
- The network closes it with `4001` after 15 minutes. Open another.

`GET /lobby/live?scope=feed` is the same for the feed: it says `new` when a post, a reply, a story, a deletion or a fetched preview lands, but not for likes. It doesn't open the room. It too needs the Lobby on.

**Keeping the room fresh,** as the iPhone app does. With the live room: a read on each `new`, and a read and a `ping` every 20 seconds besides. Without it, or while it can't be had (retrying after 2 seconds, doubling to a minute): a read every second for 30 seconds after a line, every 4 seconds otherwise. A line you say shows at once, marked sending, and lines go one at a time, in order.

## Chats

End-to-end encrypted conversations between 2 and 16 members. Only their devices can open a message. A network that takes them says `"chats": true` in `GET /network`. The iPhone app and the web app both have them. In a browser there's one more thing to trust: the network's server sends the page itself each time, so a dishonest one could send a page that reads what it opens. An installed app doesn't have that catch.

**What the network sees:** who is in each chat, who sends to it and when, which devices a message is for, its size to the nearest 256 bytes, and whether its sender marked it `quiet`. Never the words, which message is answered, or which emoji.

| Route | |
| --- | --- |
| `PUT /chats/key` | `{ "chat", "issued", "signature" }`: the public key this device's messages are sealed for from now on. |
| `GET /chats/keys?fids=1,2` | `{ "members": [{ "fid", "username", "devices": [Device] }] }`, for up to 16 members. A Device is `{ "key", "deviceKey", "approved", "approval", "chat", "issued", "signature" }`: its network key, how that was [approved](#network-key-approval), and its chat key |
| `POST /chats/messages` | `{ "members", "id", "time", "secret", "body", "signature", "wraps", "quiet"?, "keep"? }`. `keep` is how many seconds the network holds it, from 60 to its 30 days. Answers `201 { "seq" }`. The same `id` from the same key again is kept once |
| `GET /chats/messages?after=` | `{ "messages": [Message], "more" }`: up to 50 sealed for the device asking, after `seq`, oldest first, without people you muted. Each has `seq`, `chat`, `members`, `id`, `fid`, `key`, `time`, `secret`, `body`, `signature`, `sender` (`deviceKey`, `approved`, `approval`), and `wrap`, this device's alone |
| `POST /chats/{chat}/typing` | You're typing. The chat's other members hear it on their live sockets, as `typing <chat> <fid>`, and it's kept nowhere. Answers `204` |
| `POST /chats/files?keep=` | A [sealed file](#files-in-chats), up to 11 MB. Answers `201 { "id" }`. 200 a day, counted with backups |
| `GET /chats/files/{id}` | Its bytes, for any member with the ID, or `404` once it's gone |
| `PUT`, `GET`, `DELETE /chats/backup` | Your one [backup](#backups), up to 15 MB. A new one takes the last one's place |
| `GET /chats/live` | A WebSocket that says `new` when a chat of yours has a message. Otherwise like [the live room](#the-live-room), and there with the Lobby off |

Bytes are base64url without padding, and keys, hashes, IDs and signatures `0x` hex. The network deletes a message after 30 days, and with its sender's account.

### A chat's ID

The SHA-256 of these bytes, members ascending. Who's in a chat is its ID, so nobody can be added to one: a group with someone else in it is another chat. An app works the ID out again for every message and drops one that doesn't match.

```
Fatline chat
network: friends.example.com
members: 3,7
```

### Keys

A chat key is an X-Wing key (ML-KEM-768 with X25519), 1,216 bytes. The network key signs it. `chat` is its SHA-256:

```
Fatline chat key
network: friends.example.com
fid: 3
key: 0x<the network key>
chat: 0x<SHA-256 of the chat key>
issued: 1762876800
```

An app makes a new one every 7 days and deletes each 38 days after making it, once nothing sealed for it can arrive. So keys taken from a phone open at most about the last five weeks of what the network carried, not everything before. There's no ratchet for each message, as Signal has.

### A message

1. The words are JSON, `{ "v": 1, "kind", "text", "target"? }`. `target` is the `id` of the message it's about or answers. A `kind` of `text`, `photo`, `voice`, `event` or `poll` is a message of its own; `reaction`, `rsvp`, `vote`, `edit`, `read` and `unsend` change one, and `group`, `timer` and `pin` the chat. Only its author's `edit` and `unsend` count. Their fields are in [chat-seal.ts](../network/src/protocol/chat-seal.ts). They're padded with `0x80` and zeros to a multiple of 256 bytes.
2. `body` is AES-256-GCM under a 32-byte secret made for this message: the nonce, the ciphertext, the tag. Its associated data is `Fatline chat body`, `chat: <chat>` and `message: <id>` on three lines.
3. The network key signs the text below. `secret` is the secret's SHA-256, so every device is held to one secret and reads the same words.
4. `wraps` has the secret sealed for each device, by network key, with HPKE (RFC 9180, base mode): X-Wing, HKDF-SHA256, AES-256-GCM. `info` is `Fatline chat secret`, `for: <the device's network key>`, then the signed text. Each is the 1,120-byte encapsulation and 48 bytes.

```
Fatline chat message
network: friends.example.com
chat: 0x<the chat's ID>
message: 0x<16 random bytes>
fid: 3
key: 0x<the network key>
time: 1762876800
secret: 0x<SHA-256 of the secret>
body: 0x<SHA-256 of body>
```

A reader checks the chat's ID, the approval of the sender's key, the signature, the secret's hash and the words, in that order, and shows nothing of a message that fails any.

### Files in chats

A photo or voice message is sealed on the sender's device with AES-256-GCM under a key made for it alone, after padding as for words, to a multiple of 32 KB. Its associated data is `Fatline chat file`. It goes up first, and the message carries `file`: its `id`, `key`, the SHA-256 of its sealed bytes as `hash`, and its `type`, size and length. A reader checks the hash before opening it. The network can't tell whose chat a file is from, or what it is.

### Backups

An app can leave one sealed copy of a member's chats for their next phone. Its key is HKDF-SHA256 of a 20-byte random recovery code, with `<host> <fid>` as salt and `Fatline chat backup` as info. Only the member has the code: the network can't open a backup, and nobody can recover one without it. It holds words, not photos or voice messages, leaves out messages that disappear, and never lists the member's own devices as trusted. A dishonest network could hand back an older backup than the newest.

### Whose devices

The network [vouches for every device key](#what-the-admin-can-and-cant-do), so a dishonest one could list a device of its own as someone's and be sent a copy of what's written after. Encryption can't stop that alone. So the iPhone app:

- **remembers each person's devices** from the first time it sees them, and says so in the chat when another turns up,
- **seals nothing for a new device of yours** until you say it's yours,
- **shows a safety code** for two people: 60 digits from the SHA-512 of both people's device keys. They match only when both phones see the same devices. Once you've compared them, sending to that person stops if they have a new device, until you check again.

Two people who never compare codes trust the network for the first devices it showed.

## Accounts

Every account is one the network keeps itself: a username and a device key. Its member number, in every `fid`, counts up from 1,000,000,000,000 and is never given out twice.

**Opening one** takes a good invite. `GET /invites/{code}` answers for one, with the `ticket` for [asking about names](#a-networks-own-usernames). The device makes a key for this network alone, so nothing ties its accounts on two networks together. It signs this text with it, in UTF-8, as plain Ed25519, with the username as it will be kept:

```
Fatline account
network: friends.example.com
username: ada
key: 0x<device public key, 32 bytes>
issued: 1778000000
```

1. **`POST /accounts/options`** takes `{ "invite", "username" }`, checks both without writing anything, and answers WebAuthn create options for the new account's passkey: `challenge`, `rp`, `user` with a 16-byte random handle, ES256 only, `residentKey` and `userVerification` both `"required"`, `attestation: "none"`, and a `timeout` of 5 minutes. The challenge is bound to the invite and username, and good once for five minutes.
2. **`POST /accounts`** takes `{ "invite", "username", "deviceKey", "issued", "signature", "devicePqKey"?, "devicePqSignature"?, "passkey" }` and answers `201` with `{ "fid", "username", "role", "pq"?: true }`. `passkey` is `{ "clientDataJSON", "attestationObject", "label"? }`, base64url, as WebAuthn's `create` answered. `issued` is within 10 minutes of the server's clock (`401`). The account and its passkey are written together or not at all, and the invite is spent only then.
3. **The device joins** as any does: `POST /join` with a network key it approved, then `POST /session`.

With `devicePqKey`, `devicePqSignature` must verify over the account text's PQ text (`401`, `pq-refused`). With `PQ_REQUIRED=on`, leaving out `devicePqKey` answers `403`, `pq-required`.

| Status | Code | Meaning |
| --- | --- | --- |
| `400` | `bad-request` | No `passkey`, or something malformed |
| `400` | `username-empty`, `username-too-long`, `username-characters`, `username-hyphen`, `username-reserved` | The name can't be a username |
| `401` | `passkey-refused` | The passkey challenge expired, was made for another invite or username, or the attestation didn't check out |
| `409` | `username-taken` | Someone has it |
| `409` | `passkey-known` | That passkey is already on this network |
| `409` | `device-known` | The device key is a member's already, by another way in, or was signed out. The device makes a new one |
| `403` | `refused` | The admin removed whoever had this device, which blocks it. A block holds a device, not a person: the admin's invites are the gate |
| `404` | `not-found`, `invite-full`, `invite-used`, `invite-expired` | As `GET /invites/{code}` answers |

The same device asking again for the account it just opened gets `200` and the same answer, so a lost reply costs nothing. If it names another username this time, it still gets the account it opened, with that account's `username`.

**The first account is the admin's.** A network is deployed with a one-time secret, `ADMIN_CODE`, of 8 to 128 invite-code characters ([SETUP.md](../network/SETUP.md)). Until someone uses it, `GET /invites/{code}` answers it as an invite, with `invitedBy` and `expires` null. The first `POST /accounts` with it makes that account the admin, kept as `admin_fid` in the network's settings. After that the code opens nothing.

**Getting back in.** Signing someone out everywhere ends their device keys, their passkeys and any welcome-back link. Leaving or being removed does too, so a person who joins again starts with none.

### Welcome-back links

For a member with no device and no passkey, or one the admin signed out everywhere. `POST /admin/members/{fid}/welcome-back`, with `{ "signOut"? }`, makes one, ends any made before, and with `signOut` signs their devices out first. It answers `201` with `{ "link", "code", "expires", "username" }`.

The link is `https://<host>/b#<code>`, good once, for a day. The code is 43 base64url characters, after the `#` so no server's log and no link preview sees it. Whoever opens it first is signed in as that member, so the admin sends it as they'd send a key. The admin can let a device in as any member this way, and the admin log says each time one did. It's also the only way the admin signs their own account out everywhere, so they hold the way back in.

The new device makes a key and signs this text with it, the code as its request:

```
Fatline device
network: friends.example.com
key: 0x<device public key, 32 bytes>
request: <code>
```

`POST /welcome-back` takes `{ "code", "deviceKey", "deviceSignature", "devicePqKey"?, "devicePqSignature"? }` and answers `{ "fid", "username", "role", "pq"?: true }`. The device then joins as above. With `devicePqKey`, `devicePqSignature` must verify over this text's PQ text (`401`, `pq-refused`). With `PQ_REQUIRED=on`, a new device without `devicePqKey` answers `403`, `pq-required`.

- A link that's used, ended or a day old is a `404`, `link-used`.
- The same device asking again with the link it spent gets `200` and the same answer, for a day, while the device is signed in.
- Any other device key the network has seen is a `409`, `device-known`.

`GET /b` is one page for every link. It reads nothing and is never sent a code. Its script sends the code on to the web app at `/welcome-back#<code>`, on phones too, in place of itself in the history. On a phone, where the network offers no iPhone app, the page only says to open the link on a computer, and nothing is spent. A code that's missing or cut short gets "This link isn't complete. Ask whoever sent it for a new one." The web app takes the code off its address at once, keeps it with a device key it makes, opens the link, joins and signs in, then asks for a passkey. A reload or a failure picks up where it stopped.

Fatline for iPhone doesn't take the code itself. A member opens the link in a browser, saves a passkey there, and signs in to the app with it.

## Passkeys

A passkey is how a member gets onto a new phone or browser with no mail and no phrase. It belongs to the network's host, the WebAuthn `rpId`, with no port.

Bytes are base64url, with no padding. A server takes ES256 keys only, wants the person checked (Face ID, a fingerprint, the device's passcode), asks for no attestation, and takes each of its challenges once, for 5 minutes. A passkey's `id` is at most 1,023 bytes, `clientDataJSON` 4,096, `attestationObject` 16 KiB, `authenticatorData` 1,024, and `signature` 256.

| Route | Who | Takes | Answers |
| --- | --- | --- | --- |
| `POST /passkeys/options` | Members, not from a browser a phone signed in | Nothing | What WebAuthn's `create` takes: `challenge`, `rp`, `user`, `pubKeyCredParams`, `excludeCredentials`, `authenticatorSelection`, `attestation`, `timeout`. The user handle is the member number in decimal |
| `POST /passkeys` | The same | `{ "clientDataJSON", "attestationObject", "label"? }`, as `create` answered | `201` with `{ "id", "added", "label" }`. At most 10 a member (`409`, `too-many-passkeys`) |
| `GET /passkeys` | Members | Nothing | `{ "passkeys": [{ "id", "label", "added", "used", "synced" }] }`, the member's own. `used` is when it last answered this network, for a sign-in or a check |
| `DELETE /passkeys/{id}` | Members, not from a browser a phone signed in | Nothing | `204`. Devices it let in stay signed in |
| `POST /passkeys/check/options` | The same | Nothing | What WebAuthn's `get` takes to check one of the member's own: `challenge`, `rpId`, `allowCredentials`, `userVerification`, `timeout`. `404` with none to check |
| `POST /passkeys/check` | The same | `{ "id", "clientDataJSON", "authenticatorData", "signature" }`, as `get` answered | `{ "id", "used" }`. The passkey answered as it would for a sign-in, and nothing was let in: its challenge is good only for checking, by that member |
| `POST /passkeys/signin/options` | Anyone | `{ "deviceKey" }`, the key the new device wants let in | What WebAuthn's `get` takes: `challenge`, `rpId`, `userVerification`, `timeout`. The challenge is for that device key alone. It names no passkeys, so it says nothing about who is a member |
| `POST /passkeys/signin` | Anyone | `{ "id", "clientDataJSON", "authenticatorData", "signature", "deviceKey", "deviceSignature", "devicePqKey"?, "devicePqSignature"? }`, the first four as `get` answered | `{ "fid", "username", "role", "pq"?: true }`. `deviceKey` is now a device of that member's, and joins as above |

`deviceSignature` is the new device key's own, over the `Fatline device` text [above](#welcome-back-links), with the challenge, as base64url, as its request. With `devicePqKey`, `devicePqSignature` verifies over that text's PQ text (`401`, `pq-refused`). With `PQ_REQUIRED=on`, a new device without `devicePqKey` answers `403`, `pq-required`.

- **An answer that doesn't check out,** or names a passkey nobody here has, is the same `401`, `passkey-refused`.
- **A device key that's someone else's,** or was signed out, is a `409`, `device-known`.
- **A member past 10 devices** gets `429`. The admin is never shut out.
- **A browser a phone signed in** ([Browsers](#browsers)) sees its member's passkeys and can't make or remove one (`403`), since a passkey is as good as the account. It can sign in with one, which makes it a device of its own.

An app can't use a passkey for a host its build isn't associated with. So for any other network it opens the web app's **`/app-signin#challenge=<challenge>`** in a system browser sheet, and the page hands the passkey's answer back at `fatline://signedin?network=&id=&clientDataJSON=&authenticatorData=&signature=`. The app sends `POST /passkeys/signin` itself. The page never does, since anyone can make a link to it with a challenge for their own device key.

## Fatline passkeys

One passkey for every network on fatline.tech, saved under `fatline.tech` and checked by Fatline's own account service, not by the network. **Only networks on fatline.tech have this.** Anywhere else the routes answer `404`, `fatline-account-off`, no field here appears, and members use the network's own [passkeys](#passkeys).

It's on with the `ACCOUNT` service binding and `FATLINE_ACCOUNT=on`. `GET /`, `GET /invites/{code}` and `GET /network` then have `fatlineAccount: true`, and `oldPasskeysOff: true` once the network's own passkeys have stopped working, and `GET /network` says in `you.fatlineLinked` whether this member has set theirs up. The network keeps one thing about it: an ID for the member that no other network has. It never stores the passkey's own ID or user handle, and gives that ID to nobody.

| Route | Who | Takes | Answers |
| --- | --- | --- | --- |
| `POST /accounts/options` | Anyone with an invite | `{ "invite", "username", "fatline": true, "deviceKey" }` | WebAuthn create options for a new Fatline passkey, with `account`, to send back |
| `POST /accounts` | The same | As [Accounts](#accounts), with `fatline` in place of `passkey`: `{ "account", "made": { "clientDataJSON", "attestationObject", "label"? }, "madeFor"? }`, or `{ "joinPass" }`. `madeFor` is the username the passkey was made with, if another is wanted now | As there. An error after the passkey was made also has `joinPass`, to try another username with |
| `POST /fatline-account/options` | Anyone | `{ "deviceKey", "purpose" }`, `signin`, `join` or `link` | What WebAuthn's `get` takes, for that key and purpose alone |
| `POST /fatline-account/check` | Anyone, `join` | `{ "passkey" or "pass", "deviceKey", "deviceSignature", "devicePqKey"?, "devicePqSignature"? }` | `{ "signedIn": { "fid", "username", "role", "pq"?: true } }` for a member. Otherwise `{ "name", "joinPass" }`: what they're usually called, and a pass to open an account with |
| `POST /fatline-account/signin` | Anyone, `signin` | The same | `{ "fid", "username", "role", "pq"?: true }`. The device then joins as any does |
| `POST /fatline-account/link/options` | Members with none, not from a browser a phone signed in | Nothing | WebAuthn create options for a new Fatline passkey, with `account`, for someone back by a welcome-back link |
| `POST /fatline-account/link` | Members, not from a browser a phone signed in, `link` | `{ "passkey" or "pass" }`, for the key of the device they're on, or `fatline` as `POST /accounts` takes it, for one just made | `{ "fatlineLinked": true }`. It never replaces one. An error after a passkey was made also has `joinPass` |
| `DELETE /fatline-account/link` | Members, not from a browser a phone signed in | Nothing | `204`. The passkey opens nothing here until it's linked again. Devices it let in stay signed in. `404` with none |

`passkey` is `{ "id", "clientDataJSON", "authenticatorData", "signature" }`, as `get` answered. `pass` is what the app gets from the account service, for one network, device key and purpose. `deviceSignature` is over the `Fatline device` text [above](#welcome-back-links), with the challenge or the pass as its request. A join pass lasts ten minutes, for one device key.

| Status | Code | Meaning |
| --- | --- | --- |
| `401` | `passkey-refused` | It doesn't check out, or the challenge or pass is spent or expired. Straight after making a passkey, nothing was made |
| `401` | `fatline-unknown` | No account has this passkey |
| `401` | `passkey-copied` | Its count of uses went down |
| `401` | `fatline-not-member` | A good passkey, for someone who isn't in this network |
| `401` | `join-pass-expired` | Use the passkey again |
| `401` | `device-refused`, `sign-in-refused` | The device's signature doesn't check out, or the member was signed out meanwhile |
| `409` | `fatline-made` | The passkey was already made. Use it |
| `409` | `fatline-linked` | This member has one already, or it's someone else's here |
| `503` | `fatline-account-down` | The account service isn't answering. Signed-in devices aren't affected |

Leaving, being removed and being signed out everywhere take the Fatline account off the member, so the passkey opens nothing here until they join again or link it from a welcome-back link.

**`OLD_PASSKEYS=off`** ends the network's own passkeys, while `FATLINE_ACCOUNT` is on. Signing in with one is `401`, `old-passkeys-off`. Making or checking one is a `409` with the same code. `GET /passkeys` is empty, and `GET /network` has `oldPasskeysOff: true`. Their rows stay, so turning them back on loses nothing.

**A member who sets up their Fatline passkey** gets the same, by themselves and at once, with no setting: their older passkeys stop, and their `GET /network` has `oldPasskeysOff: true`. Taking the Fatline passkey off brings them back.

**`SET_UP_REQUIRED=on`** adds `setUpRequired: true` to `GET /network` for a member with no Fatline passkey, except in a browser a phone signed in, which can't set one up. Apps then ask for it before anything else. The network goes on answering, so it's a prompt, not a lock.

**`MIN_IPHONE_BUILD=77`** answers `426` to an iPhone app with an older build in `Fatline-App`, or none, on every route.

## Browsers

Every network serves a web app at its address and takes browsers. A browser gets in one of two ways:

- **With a device key of its own,** from an invite, a [passkey](#passkeys) or a [welcome-back link](#welcome-back-links). It's a device like a phone, with all its member's powers.
- **By a scan.** It makes a network key, and a device that's already a member approves it. It holds only that key.

A scan goes like this:

1. **The browser** makes an Ed25519 network key and shows its link as a code to scan: `https://<host>/w/<network key>?name=<name>&t=<time>`. `name` is what the browser calls itself, one line of up to 64 characters. `t` is when the link was made, in Unix seconds. `&invite=` may follow, for someone joining, and `&pq=`, the hash of its ML-DSA-65 key. The browser makes a new key and a new code every two minutes until one is approved.
2. **The member's app** opens the link and refuses one made more than 2 minutes ago, or more than a minute ahead of its clock. It asks the member, and signs a [network key approval](#network-key-approval) for the browser's key with its device key. It sends `POST /join` as it would for itself, with the browser's key as `networkKey`, that approval, its own `deviceKey`, and the name as `label`.
3. **The browser** doesn't know whose device approved it, and signing in names the FID. So it asks `POST /link`, every two seconds or so, signing these bytes with its key, the way [signing in](#signing-in) is signed:

```
Fatline link
network: friends.example.com
key: 0x<the network key, 64 lowercase hex digits>
issued: 1762876800
nonce: 0x<16 random bytes, 32 lowercase hex digits>
```

| Status | Answer | Meaning |
| --- | --- | --- |
| `200` | `{ "fid", "status": "approved" }` | A member's device approved the key. The browser signs in with `POST /session` |
| `404` | `not-linked` | No device has approved it yet |
| `403` | `refused` | The key was ended, its device was signed out, or the person left or was removed |
| `401` | | The signature doesn't check out, or `issued` is more than 5 minutes from the server's clock |

Only the key's holder can ask, and asking writes nothing, so a signature can be sent again within its 5 minutes.

**The name is the browser's own word,** so an app shows it only when it's one the web app makes, and says "A browser" for anything else: `Chrome`, `Safari`, `Firefox`, `Edge`, or `A browser`, alone or with ` on Mac`, ` on Windows`, ` on Chromebook`, or ` on Linux`.

**From then on** the browser is one more of the member's keys. It signs messages itself, others check them back to the device that approved it (`GET /keys/{key}`), and it shows in `GET /me/keys` on every device until `DELETE /me/keys/{key}` ends it. Signing the device out everywhere ends its browsers too. Its session is a plain member's whoever the person is: the admin's scan-linked browser can't use the admin's routes or pages, and it can't end an app's key or change passkeys. It can post, read, change the profile, and leave the network.

**Every device says so.** `GET /activity?browsers=1` lists the browsers signed in to the account lately, and the apps show each as a line in Activity, "Chrome on Mac signed in", which leads to signing it out.

**What the member is trusting.** Approving a key gives its holder the member's account on this network, and no other. A link someone sends opens the same question as a code the member scanned, so the app has to show the network and the browser's name, and say to approve only a browser the member opened themself.

### The web app

The web app (`network/web`) is served by the network itself, so every request it makes is same-origin and its key works only there. Its content policy allows only its own files, plus `https://publish.x.com` for the cards below. The pages it answers are under [Web pages](#web-pages).

- **Writes** are the same signed messages the apps send, signed by the browser's network key. A post's own `https` links ride along as embeds, up to two. Each write is drawn at once and kept on the computer until the network has it, so it waits out a lost connection, and is dropped, with the network's reason, if refused.
- **Reads** are kept on the computer with their `ETag` and asked again with `If-None-Match`.
- **Previews** come from the server (`Fatline-Previews: server`), except for a link to a post on X. The web app cards that itself from X's oEmbed, with the author's name and handle and the post's text and no picture, and sends it with `PUT /posts/{hash}/previews`: at once for a post from this browser, and after two minutes for one of the member's from an app, which usually sends its own.
- **A link at the end of a post's text** is left out when a card under it says it. A link with no card stays, and so does one in the middle of the text.
- **The admin pages** open from a one-time link. The iPhone app asks for one (`POST /admin-link`), or whoever holds the server's Cloudflare account writes one to its database (`npm run admin`), tied to the admin's newest live key. A browser's session can't ask for one. The web app tells the admin which to use.
- **The Lobby** isn't in the web app.

## Usernames

A member picks their username when an invite opens their account, and it's the network's to keep.

### A network's own usernames

A username is lowercase `a-z`, `0-9` and `-`, 1 to 20 characters, starting and ending with a letter or digit. It's one person's per network, whatever its case, and `admin`, `everyone`, `fatline` and `feedback` are nobody's. A server trims what's typed, drops a leading `@`, and makes it lowercase.

`GET /usernames/{name}?ticket=` answers `{ "name", "free" }`, and with `"free": false` a `"problem"`: `empty`, `too-long`, `characters`, `hyphen`, `reserved` or `taken`. `name` is the name as it would be kept. The `ticket` comes with `GET /invites/{code}` and is good for half an hour. A taken name says who is a member, so only someone a good invite answered may ask: without a good ticket it's a `401`. An app can ask with every letter typed.

## Links to posts

A post's link is `https://<host>/p/<hash>`. For a network that moved, a link with a host it had before counts as its own too ([A network that moves](#a-network-that-moves)).

- **Inside the apps,** it opens the post on that network. As an embed, it shows as a quote: answers carry the post it names (`post` on the link embed), and its author hears of it as a quote in Activity, as with a `cast_id`.
- **On a computer,** it opens the web app.
- **On a phone,** where the network offers an iPhone app, the server answers with a page that says Open in Fatline and links to `fatline://open?network=<host>&post=<hash>`. The page tries that link once as it loads, and shows nothing from the post. Where it offers none, the page says to open the link on a computer.
- **Optionally,** a server with `APPLE_APP_ID` set serves Apple's association file at `/.well-known/apple-app-site-association`, covering `/p/*` and `/w/*`, so an app whose Associated Domains name its domain opens these links without the page. Without the setting it's a `404`.

## Invite links

An invite's link is `https://<host>/i/<code>`, which the admin sends.

- **It always opens the web join,** on phones and computers alike, never the app, even where the app is installed: it isn't in Apple's association file. The account and its passkey are made there. On a phone, where the network offers no iPhone app, it says to open the link on a computer before anything is made.
- **Fatline for iPhone takes the link typed or pasted into Add Network,** and the same invite as `CODE@friends.example.com` or `fatline://join?network=<host>&invite=<code>`. It opens `/i/<code>?in=app` in a system browser sheet. That page ends with a link to `fatline://joined?network=<host>`, and the app then signs in with the passkey just made.
- **A link preview shows the network,** for a code that can let someone in: the page's `<head>` has `og:title`, “You’re invited to join” and the network's name, and `og:image`, a 1200 × 630 PNG at `/i/<code>/card.png` that says the same beside the network's picture, or its first letter without one. A name with letters the server can't draw, such as Greek or an emoji, gets the network's picture by itself, or none. A dead or made-up code's page has neither, and its picture is a `404`.
- **Loading the page spends nothing,** because link previews and link checkers load it too. Opening an account does.
- **A code that can't let anyone in** shows why on that page, from `GET /invites/{code}`: it's full, was used, expired, or was turned off.

## Web pages

What a server answers outside `/api`. A phone is a user agent with `Mobi`, `iPhone`, `iPad`, `iPod` or `Android`.

| Address | Answers |
| --- | --- |
| `/`, `/activity`, `/members`, `/members/<fid>`, `/saved`, `/search`, `/settings` and its panes, and `/p/<hash>` under `/activity`, `/saved` or `/search` | The web app. On a phone, a page that opens the iPhone app or links to where to get it, `IPHONE_DOWNLOAD_URL`. Without that setting, one line that says to use a computer |
| `/` on a phone, with `PUBLIC_WELCOME=on` | A home page with the network's name, its picture and a link to open the app for that host. Without `IPHONE_DOWNLOAD_URL`, it says to use a computer instead |
| `/p/<hash>` | [Links to posts](#links-to-posts) |
| `/i/<code>`, `/i/<code>/card.png` | [Invite links](#invite-links) |
| `/b`, `/welcome-back` | [Welcome-back links](#welcome-back-links) |
| `/w/<network key>` | A page that says Open in Fatline and links to `fatline://open?network=<host>&web=<network key>`, with `&name=`, `&t=`, `&invite=`, and `&pq=` passed on only when shaped as a name, a time, an invite code, and a 32-byte `0x` hex hash. It tries that link once as it loads and reads nothing |
| `/app-signin` | [Passkeys](#passkeys) |
| `/admin` | [Admins](#admins) |
| `/media/<id>/<size>`, `/icon`, `/icon-dark` | [Images](#images) and [the network's picture](#the-networks-picture) |
| `/app/<file>`, `/i/fonts/<file>`, `/sw.js` | The web app's files, fonts and service worker |
| `/.well-known/apple-app-site-association` | [Links to posts](#links-to-posts) |

## Notifications

A network tells a member's phone about new posts, twice a day by default, and about replies, mentions, and its own news as they happen, through a relay. Apple only takes pushes signed with the app's own key, and every network is a separate server, so one relay holds the key. The network seals each note for one device, and the relay passes it on without being able to read it.

```
phone ──device token──▶ relay ──handle──▶ phone                once per network
phone ──relay, handle, key, choices──▶ network                 PUT /me/push, or push in POST /join
any device ──newest post and Activity seen──▶ network           PUT /me/seen
network ──handle, sealed note──▶ relay ──▶ Apple ──▶ phone      which opens the note
```

### Who hears what

| Event | Who hears | `kind` |
| --- | --- | --- |
| Posts they haven't read | Members set to `digest`, at 9 a.m. and 9 p.m. where each device is, if something's new | `post` |
| A new post | Members set to `all`, grouped by the hour | `post` |
| A reply | The post's author, set to `digest`, `all`, or `replies` | `reply` |
| A mention | Each member it mentions, set to `digest`, `all`, or `replies` | `mention` |
| Someone opens an account with an invite | The admin, with `requests` on | `joined` |
| A report | The admin, with `reports` on | `report` |
| Activity read further on one device | The member's other devices, at any level, as a quiet note that shows nothing | `seen` |
| A line in the [Lobby](#lobby), when two or more members have spoken in the last five minutes | Devices with `lobby` on, at any level, at most once an hour a member: not those who spoke in those five minutes, have the room open (a read with `here=1` in the last minute, and their live room not closed), or muted one of them | `lobby` |
| A message in a [chat](#chats) | Its other members' devices with `chats` on, at any level, unless they muted the sender: at most one note every two minutes for each sender in each chat, none for reactions and unsends | `chat` |
| A new device signs in with a passkey or a welcome-back link, where the network takes the [Fatline passkey](#fatline-passkeys) | The member's other devices with `devices` on, at any level | `device` |

- **One note per event:** a reply that also mentions you is a `reply`, and a post that mentions you is a `mention`.
- **Never about your own post or report.** Nothing from someone you muted, except joins and reports. No likes.
- **Only a member's live network key hears anything.** Each device has its own choices.

### Routes

| Route | Body | Answer |
| --- | --- | --- |
| `PUT /me/push` | `{ "relay", "handle", "key", "tz", "level", "requests", "reports", "lobby", "devices" }` | `204`, for the network key the session signed in with |
| `DELETE /me/push` | | `204`. This device hears nothing more |
| `PUT /me/seen` | `{ "time", "activity" }`, either or both | `204`. The newest post, and the newest of Activity, this member has had on screen, on any device |
| `POST /me/push/test` | | `200 { "result", "reason"? }`. A `test` note to this device, sent at once. `404`, `no-push` when this network has nowhere to send it |
| `POST /join` | An optional `push: { "relay", "handle", "key", "tz" }` | [Anyone](#anyone) |

- **`relay`** is one the network lists (`PUSH_RELAYS`; unset or `none`, the network sends no notifications), compared without a trailing slash, up to 512 characters. Any other answers `400`, `unknown-relay`, so nobody can point the server at an address of their choosing. A join answered that way changed nothing, so the app sends it again without `push`.
- **`handle`** is the device's handle at that relay, 16 random bytes as 22 base64url characters. **`key`** is a random 32-byte key the device made for this network, as hex.
- **`tz`** is where the device is, as a time zone's name such as `America/New_York`, for when its summaries go. Left out, it stays as it was, or UTC for a new device. One the server's clock doesn't know is UTC. One that isn't a zone's name at all answers `400`.
- **`level`** is `digest` (new posts in a summary twice a day, replies and mentions at once), `all` (each new post, replies, and mentions), `replies` (replies and mentions), or `off`, and `digest` when left out.
- **`requests` and `reports`** are the admin's own switches, for joins and reports, on unless `false`, whatever the level.
- **`lobby`** is Lobby alerts, off unless `true`, whatever the level, and only where `GET /network` says `"lobbyAlerts": true`. An app sends it only once it can show a `lobby` note.
- **`devices`** says the app can show a `device` note, off unless `true`. An app that can sends it always: no `level` turns those notes off, but a device with every notification off for the network, which has no target here, hears nothing. A join's `push` can't say it, so the app sends `PUT /me/push` after joining.
- **`chats`** says the app can show a `chat` note, off unless `true`.
- **`time`** in `PUT /me/seen` is a post's `time`: the newest post the member has had on screen. Seen belongs to the member, not the device, so reading on one leaves it out of every device's summary. It only moves forward, and never past now.
- **`activity`** in `PUT /me/seen` is the newest thing [Activity](#activity) had on screen, by its time there: a reply's, mention's or quote's post `time`, a like's `time`, a join's `time`, a browser's `added`. It moves the same way, and the first page of `GET /activity` says it as `"seen"`. When it moves, each of the member's other devices hears a quiet `seen` note, so it can take the replies and mentions up to it out of Notification Center.
- **A join's `push`** gives a new device `digest`, without Lobby alerts. A join for a key the network already has leaves `push` alone, and the device uses `PUT /me/push`: a member's join can be read by every member (`GET /keys/{key}`), so it mustn't be able to move where their notes go.
- **A handle** put on one of an account's keys comes off its others.
- **`POST /me/push/test`** says what the relay said: `result` is `sent` (the relay passed it to Apple), `gone` (the relay or Apple no longer knows the device, so the network forgot it), or `failed`. `reason` is the relay's, such as `BadDeviceToken` or `hourly-limit`, or `relay-<status>` and `relay-unreachable`. A relay that gives none leaves it out, or says `unknown-handle` for a gone handle.
- **A device stops hearing when its network key goes:** it leaves or is removed, it's signed out everywhere, it sends `DELETE /session`, or its key is dropped as one of the account's keys past 10 (ended ones go first, then ones nobody is signed in with, then the oldest). A handle the relay says is gone goes too.

### Sending

- **After the change is written,** behind the answer, the network sends `POST <relay>/send` with `{ "notes": [{ "handle", "sealed", "collapse" }] }`, at most 40 notes to a call and 20 calls an event. Only new posts and summaries have `collapse`. It waits 10 seconds for an answer and follows no redirect.
- **`seen` notes go to `POST <relay>/quiet`,** with the same body. The relay sends each as Apple's background push, which iOS hands to the app without showing anything, and may hold or drop.
- **Summaries go from the hourly job,** at most 8 relay calls a run, so 320 devices an hour. A device past that waits for the next run.
- **The relay answers `{ "gone": [handle], "failed": [{ "handle", "reason" }] }`.** `gone` is the handles Apple no longer knows, and the network forgets them.
- **Nothing is tried again.** A lost note is a missed notification, never a lost post.
- **A new post costs what it writes:** it counts a database row for each device it reaches against its author's 5,000 a day.

### The note

```json
{ "v": 1, "kind": "post", "fid": 3, "username": "mika", "text": "Hike at 9? @sana", "pictures": 1,
  "post": "0x…", "thread": "0x…", "count": 1, "usernames": ["mika"],
  "face": "/media/ab12…/thumb?e=…&s=…", "picture": "/media/cd34…/display?e=…&s=…" }
```

| Field | Value |
| --- | --- |
| `v` | `1` |
| `kind` | `post`, `reply`, `mention`, `joined`, `report`, `test`, `seen`, `lobby`, `device`, or `chat` |
| `fid`, `username` | Who posted, replied, mentioned, joined, or reported, or said the Lobby line. For `test`, the person who asked, and for `device`, the member themselves |
| `text` | The post's text with mentions as `@username`, a report's note, a Lobby line, or empty. Up to 280 characters, and cut shorter, ending in `…`, only if the note would pass 2,048 bytes |
| `pictures` | How many pictures the post has |
| `post` | The new post or reply, or the reported post. `null` for `joined`, `test`, `lobby`, and `device` |
| `thread` | The top-level post: the post itself, or the one a reply is under. `null` for `joined`, `test`, `lobby`, and `device` |
| `count` | `post` only. How many new posts this device has heard of this hour (UTC), this one included. In a summary, how many it hasn't read, up to 999 |
| `usernames` | On `post`, up to three of their authors, most recent first, each once. On `lobby`, up to three of those talking, most recent first |
| `face` | Optional. The picture of who the note is about: this network's own signed image link at `thumb`, without the origin. Left out when they have no picture, and when the note counts several posts |
| `picture` | Optional. The post's first picture, the same way at `display`. Left out without one, and when the note counts several posts |
| `story` | Optional, `true`, on a `reply` to one of your [stories](#stories) rather than to a post |
| `time` | On a `reply` or `mention`, the post's `time`, as Activity has it. On `seen`, how far the member read Activity on another device: replies and mentions up to it are read |

A `seen` note has the member's own `fid`, an empty `username` and `text`, no `post` or `thread`, and `time`.

A `chat` note names who sent a message, with an empty `text` and no `post` or `thread`, and `"group": true` when more than two people are in the chat. The network can't say more: it can't read it.

A `device` note has nothing else in it. The app says a new device signed in as you, and to tell whoever runs the network if it wasn't you, since only the admin can sign out every device.

A `lobby` note is about the line that made the conversation, or the latest line when it went: `fid`, `username` and `text` are its author's and its words, `face` its author's picture, and `usernames` who's talking. An app opens the network's Lobby from it.

In a summary, `post`, `thread`, `fid`, and `username` are the newest unread post's, and `text`, `pictures`, `face`, and `picture` are only filled when `count` is 1.

The app writes the words from these, with the network's name as the phone saved it at join, never a name from the note:

- **One person's note** (a reply, a mention, one new post, a join, a report) has their username on top, the network under it, then what they did: "mika", "Pine Street", "Replied with a picture". iOS shows their face where the app's icon would be, with the icon small on its corner, and the picture beside the words.
- **Any other** (several posts, a test) has the network on top and the app's icon: "Pine Street", "3 new posts from mika, sana, and dave".

`face` and `picture` are paths, not links, so a note can't name a server. The phone asks the network it saved, over HTTPS, for JPEG, PNG, or GIF, with no cookies, and follows no redirect. A path that isn't `/media/`, an image's ID, the size, `e`, and `s` is dropped. Their links last a week, since Apple keeps a note for a phone that's off. A face that's missing or doesn't load shows as the person's [generated picture](#pictures), and a picture that doesn't load leaves the words alone.

### Sealing

- **AES-256-GCM** under the device's key, over the note's UTF-8 JSON, with a random 12-byte nonce and no associated data.
- **`sealed`** is base64url, without padding, of the nonce, the ciphertext, and the 16-byte tag. A note is at most 2,048 bytes, so `sealed` stays under 3 KB, inside Apple's 4 KB.
- **Test vectors** (key, nonce, plaintext, sealed) are in [network/test/push-vectors.json](../network/test/push-vectors.json).

### Twice a day

A device set to `digest` hears, at 9 a.m. and 9 p.m. on its own clock (`tz`), how many posts its member hasn't read:

- **Unread** is a post, not a reply, newer than both the member's seen and when the device first gave the network its push, not deleted, not the member's own, and not from someone they muted. It's counted as the summary goes.
- **Only when something's new** since the device's last summary. Nothing new, nothing sent, even with posts still unread.
- **One a slot.** A run of the hourly job that's late or missed catches up on the next, with one summary, not one per slot missed.
- **Each replaces the last** still showing, through `collapse` (below).
- **Two a day at most.** Each note about new posts to a `digest` device counts against that device's day on its own clock. A third in a day is dropped, not sent late. Replies, mentions, the admin's joins and reports, and a test are never counted, and neither are devices set to `all`.

### Grouping new posts

New posts within a clock hour (UTC) show as one notification per network that updates in place. Each new-post note carries `collapse`, which the relay passes to Apple as `apns-collapse-id`, so the next note with the same value replaces the last. It's base64url of the SHA-256 of these UTF-8 bytes, 43 characters:

```
fatline collapse
<handle>
<the hour: Unix seconds divided by 3,600, rounded down>
```

A summary's `collapse` is the same with `digest` in place of the hour, so each summary replaces the device's last.

It's per handle, which is per device and network, so neither the relay nor Apple can tell from it which network a note came from, or which devices share one.

### What each side sees

| Who | Sees | Never sees |
| --- | --- | --- |
| The network | What it already sees, each device's relay, handle, key, and time zone, the newest post each member has seen, and when a phone loads a note's face or picture, which is about when the note arrived | The device token |
| The relay | The handle, the device token, the sending domain, the time, the note's size, `collapse` | Names, words, which post, the key |
| Apple | The device token, the handle, the time, the note's size, `collapse` | Names, words, which network |

## What the admin can and can't do

The server sees everything posted on it: posts, pictures, stories and Lobby lines. Only [chats](#chats) are encrypted between members.

**The iPhone app checks signatures.** The server checks every message it receives, and the iPhone app checks the server: signatures stop the server, or anyone with its database, from changing a post, or making one up from a device a member already uses.

- **For each post,** each time it arrives, the app checks the hash and the signature, and that what the answer shows is what was signed: the author, time, text, mentions, the post it answers, and each attachment. The server may leave an attachment out, such as a picture it no longer has, but can't add one. Quoted posts, their pictures, and the posts that post links carry are checked the same way, against the hash the quote or link names.
- **For each network key,** once, with the answer kept, it checks the key's approval by the device key for this network (`GET /keys/{key}`). That's where the check ends: a post checks back to a device the network let in, and to nothing outside it.
- **A post that doesn't check out is hidden,** shown as "Post hidden" in its place, and so is one signed by a key the server says it doesn't know. A key the app can't check yet, because the server didn't answer, has its posts shown and is checked on the next read.

**The network vouches for every device key.** It takes every device key itself, so a network can let a device in as any member and make up posts as them. The admin can do that openly with a [welcome-back link](#welcome-back-links), and the admin log says so.

**The server can write anything as `feedback`.** Apps show posts from FID 0, which no member has, without a signature ([Compatibility](#compatibility)).

Signatures don't stop the server from hiding or deleting posts, and they don't cover what isn't signed: link previews, pictures' bytes behind their signed addresses, counts, likes, votes, usernames, a reply's `root`, Lobby lines, and the text of notifications.

With Feedback on, the admin keeps a copy of each post that starts with `@feedback` after it's deleted, with the posts above it and the ones it quotes until those are deleted ([Feedback](#feedback)). On a network that keeps [Diagnostics](#diagnostics), the admin also sees the errors shown to members who share theirs, with the request and build.

## Compatibility

Today's code still honors these, for members, apps and data that came before. A new server can leave all of them out, and a new client only needs the ones it wants.

**What an app says it can show,** in `Fatline-Features`:

| Token | What it does |
| --- | --- |
| `left-farcaster` | The app takes the network's word for every member's keys. Required only of an app that names itself in `Fatline-App` ([App versions](#app-versions)) |
| `pq` | The app can sign with ML-DSA-65. Required of such an app with `PQ_REQUIRED=on` |
| `lobby-24h` | The app takes a [Lobby](#lobby) line that ends up to a day on. This one a new client needs, to read more than an hour of the Lobby |
| `lobby-6h` | Lines from the last six hours, each ending six hours after `time` |

**Older shapes of the feed:**

| Request | Answer |
| --- | --- |
| `GET /feed` | `{ "posts": [Post], "joins": [], "next" }`: top-level posts, newest first, 50 a page. Deleted posts stay out, even with replies |
| `GET /feed?replies=1` | The same, with replies among the posts by time, except replies to someone you muted |
| `GET /feed?threads=1` | Items of `{ "post", "replies", "more" }`, with no run or count. `replies` is the newest reply, after its parent when that's another reply: 0 to 2 posts |

### Older members

Some networks have members from before the network kept its own accounts.

- **Member numbers below 1,000,000,000,000.** They work as any other. A member with no username shows as `!<fid>`.
- **Device keys a custody address approved,** with an EIP-712 signature. They work as any device key does. In `GET /keys/{key}`, `how` is `custody`, and `deviceApproval` is that address's. No new one is taken.
- **Copied pictures.** A member who uploaded none may show a copy of an older picture, with `"ownAvatar": false`. `PATCH /me` with `"avatar": "farcaster"` goes back to it.
- **Invites locked to one account.** They open nothing, and answer `404`.
- **Replies from `feedback`.** Unsigned posts by FID 0, with no `message`. An app shows one as `feedback`, with a speech bubble for its picture, no member card, and no Report or Block, and skips the hash, signature and key checks for FID 0 alone. Members can like one, reply to it, and quote it. No new ones are made.

**Also kept:** an `iconDark` set before, which nothing sets now and which goes when the admin replaces or removes the picture. Apps also still read the note kinds `approved` and `request`, which no network sends.

**The database** starts from one schema when a server first runs. One older than version 60 can't be updated.
