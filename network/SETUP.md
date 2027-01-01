# Set up a Fatline network

Instructions for a coding agent, or for anyone at a terminal. Deploy this folder to the user's Cloudflare account as their own private network, check it, and hand them the link that makes them its admin.

A Fatline network is a small private social network on one server. People join with an invite from its admin, pick a username, and sign in on a new device with a passkey; the network keeps every account itself, and nothing posted leaves it. The server is a Cloudflare Worker with a D1 database, and an R2 bucket for pictures when the account has R2. [docs/NETWORK.md](../docs/NETWORK.md) is the full spec, and [README.md](README.md) covers running it locally.

This guide follows `deploy.sh` (which runs `client/deploy.ts`), `wrangler.jsonc`, `src/server/env.ts`, and `check.sh` in this folder. If they disagree with it, they're right.

## Rules

- **Never ask for a passkey.** The server doesn't need one from you. Members make and use them in their own browser.
- **The admin code is the user's alone.** Whoever uses it first becomes the admin. Show it, or the link with it, to the user only, and never put it in an issue, message, or commit. `deploy.sh` keeps it in `networks/<name>.code`, which git ignores, so a second run can show it again; tell the user to delete that file once they've claimed the network.
- **Keep keys out of chat, files, and the repository.** `deploy.sh` asks for none. If it needs `CLOUDFLARE_API_TOKEN`, the user sets that themselves.
- **Ask before anything that could cost money:** adding R2 to the account, a paid Workers plan, or a domain.
- **Ask before replacing or deleting anything** already on the account. `deploy.sh` won't take over a Worker, database, or bucket with the same name unless it's given `--reuse`.
- **Tell the user what running it means:** whoever runs the server can read every post, picture, story and Lobby line. Only [chats](../docs/NETWORK.md#chats), which are in the iPhone app, are end-to-end encrypted.

## Ask the user first

1. **The address.** Either the free `workers.dev` address Cloudflare gives the Worker (the default), or a host on a domain already in their Cloudflare account, such as `social.example.com`. Settle this before anyone joins: passkeys only work at the address they were made at, and every signature names it.
2. **Its name and how long posts are kept,** if they know. Both can change later on the admin pages.
3. **Who gets in.** Only people with an invite code from the admin. There's no asking to join.

## What it creates

| On the account | Name | Cost |
| --- | --- | --- |
| Worker | `fatline-network`, or `--name` | The server is written to fit the Workers free plan: 100,000 requests a day |
| D1 database | the same | Free plan: 500 MB per database (5 GB per account), 5 million rows read and 100,000 written a day. Workers Paid ($5 a month): 10 GB per database, and no daily limits |
| R2 bucket | the same, plus `-media` | Only when the account has R2, which it adds through a checkout in the dashboard. Free up to 10 GB a month. Without it, the network has no pictures until R2 is added |
| Images binding | | Makes smaller sizes of each picture. 5,000 new sizes a month are free |
| A Durable Object | `LobbyHub` | The Lobby's live room, which only the iPhone app shows. Free plan: SQLite-backed Durable Objects are included |
| Five rate limits, one hourly cron | | Free |

Nothing here has a monthly fee. The limits are Cloudflare's as of December 29, 2026, so check its pricing pages before promising the user anything. The free plan also allows each request 10 ms of computing time.

## Steps

The user needs:

- **A Cloudflare account with its email address verified.** Cloudflare refuses Workers without that. Signing up sends the link.
- **A Mac or Linux computer** with Node.js 22.18 or later, `git`, `curl`, and `jq`.

Tell them first: **the network they get is a website for computers.** The Fatline app on TestFlight only opens networks Fatline has approved, so it won't open this one, and on a phone the network's pages say to use a computer. To have it on iPhones, they [build their own copy of the app](#on-an-iphone).

### 1. Get the code

```bash
git clone --depth 1 https://github.com/danromero/fatline-monorepo.git
cd fatline-monorepo/network
```

Run everything below from this `network` folder, and keep the folder afterward: `networks/<name>.jsonc` in it is the record of the deploy, and updates run from it.

Read `src/server/index.ts` before deploying, so you can tell the user what the server answers. `./deploy.sh --dry-run` shows what would be deployed and changes nothing on the account. It works before signing in to Cloudflare, as if to a new account with R2.

### 2. Deploy

```bash
./deploy.sh
```

With the user's answers:

```bash
./deploy.sh --domain social.example.com --title "Book Club" --keep 30
```

It installs what it needs, then:

1. **Signs in to Cloudflare.** It opens a browser for the user to approve. Where there's no browser, have the user set `CLOUDFLARE_API_TOKEN` themselves, with a token that can edit Workers scripts, D1, and R2, plus Workers routes on the zone for a custom domain. With more than one account, it asks which, or takes `--account`.
2. **Checks for R2.** The user adds it in the dashboard, under Storage & databases, R2, Overview, by finishing the checkout. Without it, the network starts with no pictures, and says so. Adding R2 later and running `./deploy.sh` again turns them on.
3. **Makes the database and bucket,** and refuses if those names are taken.
4. **Builds the web app and deploys.** If the account has never had a Worker, Wrangler asks the user to choose a `workers.dev` subdomain. That needs a terminal the user can type in. Without one, have them choose it first in the dashboard, under Workers & Pages.
5. **Sets two secrets:** one that signs image links, and the admin code.
6. **Waits for the address,** and saves the name and retention if given.
7. **Checks it** with `check.sh`.
8. **Prints the address, and the link that makes the user its admin.**

It takes under a minute on an account that's signed in. A failed check prints what failed and exits with an error; a new address can take a few minutes, and running the same command again, with the same flags, finishes.

| Flag | What it does |
| --- | --- |
| `--name NAME` | The Worker, database and bucket name. Default `fatline-network` |
| `--domain HOST` | A host on a domain in the account ([Use your own domain](#use-your-own-domain)) |
| `--title TEXT` | The network's name. Default: its address |
| `--keep DAYS` | `forever`, `30` or `14`. Default `forever` |
| `--var KEY=VALUE` | Any setting under [Other settings](#other-settings) |
| `--no-pictures` | Deploys without a bucket even when the account has R2 |
| `--reuse` | Uses a Worker, database or bucket of that name that's already there |
| `--dry-run` | Writes the config and runs Wrangler's dry run. Changes nothing |

### 3. The user joins as admin

This step is the user's, in a browser on their computer.

1. Open the link the deploy printed, `https://<address>/i/<code>`. Whoever opens an account with it first is the admin.
2. Pick a username and choose Create a passkey. The passkey is how they get in from another browser, so save it somewhere that syncs, such as iCloud Keychain or a password manager. It's for this network alone.
3. Open the network. The link then lets nobody else in.

Then confirm it from your side. `members` should be 1:

```bash
npx wrangler d1 execute <name> --remote -c networks/<name>.jsonc --command "SELECT (SELECT value FROM settings WHERE key = 'admin_fid') AS admin, (SELECT COUNT(*) FROM members) AS members"
```

### 4. Invite someone

Invites are made on the admin pages, at `/admin`. This prints a link that opens them, from the `network` folder:

```bash
npm run admin -- --name <name>
```

The link works once, within 5 minutes, and signs that browser in as the admin for 12 hours. **Give it to the user only.** It's made through their Cloudflare account, so only someone signed in to that can make one.

1. **Settings:** the network's name and how long posts are kept, if they weren't given. A picture is optional. [Stories](../docs/NETWORK.md#stories) are on, and can be turned off here.
2. **Members:** Link for one person (it works once, for 7 days) or Link for a group (anyone, until it's turned off), then Copy.
3. Send the link to a friend, who opens it on a computer. On a phone, it says to use one.

Each person picks a username and saves a passkey when the link opens their account. Nobody gets in without an invite.

### 5. Prove it

Reads can't prove that joining and posting work. Have the user:

1. Post, with a picture if pictures are on.
2. Like it, then delete it.
3. Have one other person join with the invite link and reply to a post.

If all three work, the network is live. Tell the user:

- The address, and that `npm run admin` opens the admin pages, where invite links come from.
- That Settings on the admin pages has Copy prompt, for an agent to turn on feedback from members and go through it.
- Where the `network` folder is, since updates and removal run from it.
- That whoever has their Cloudflare account can read the network's posts.

## On an iPhone

The iPhone app is in this repository, and a network works without it. What it adds is the network on a phone, notifications, and the [Lobby](../docs/NETWORK.md#lobby).

**The Fatline app on TestFlight isn't for your network.** It only opens networks Fatline has approved. For your own members, build and share a copy of your own. These steps come from the code, and nobody has tried them from start to finish yet:

1. **Get what it takes:** a Mac with Xcode 26.4 or later, a paid Apple Developer account, and iPhones on iOS 26.2 or later. There's no Android app.
2. **Build it** with your team and your own bundle ID ([apple/README.md](../apple/README.md)). Your copy opens any network.
3. **For notifications, run your own relay** ([push/README.md](../push/README.md)). Apple only takes notifications for an app from whoever holds that app's key, so Fatline's relay can't send yours. Name the relay in the app and in this network's `PUSH_RELAYS`.
4. **Share it with your members** through your own TestFlight, and set `IPHONE_DOWNLOAD_URL` to its link. Set it even if you install from Xcode, to any https page of yours: until then the network's pages act as if there were no app, and phones are told to use a computer. With it, they offer the app on phones, and the admin pages also open from the app, in Settings, then Manage Network.

## What goes through Fatline

Nothing. The server, its web app and every account are on your Cloudflare account, and the network never contacts Fatline. Networks on fatline.tech can use one Fatline account, with one passkey for all of them. Yours can't: each member has a username and a passkey for your network alone.

Links do reach other sites: your server fetches the previews of links members post, and a member's browser asks X about the posts on X they link to.

## Options

Run `./deploy.sh --name <name>` again after each change. Settings carry over from `networks/<name>.jsonc`, so a flag only needs giving once.

### Use your own domain

`--domain social.example.com`. The domain must be an active zone in the same Cloudflare account, and the host must have no DNS record yet.

- It turns off the `workers.dev` address, so the network has one address, and sets `NETWORK_HOST`, the host signatures name. It must be exactly the address people open.
- Cloudflare makes the DNS record and certificate. A new host can take a few minutes, and a computer that looked it up too early can keep failing for up to half an hour.
- Choose it on the first deploy. Passkeys stay behind when the address changes, and everyone has to be let in again, so `deploy.sh` refuses a different `--domain` later; edit `networks/<name>.jsonc` by hand if that's really wanted.
- **If you do move:** keep the old address on the Worker as a second route, set `NETWORK_HOST` to the new host and `FORMER_HOSTS` to the old one. The old address then sends browsers to the new one. Passkeys only work at the old one, so send each member a New sign-in link from the admin pages. Posts stay, but the iPhone app hides the ones from before the move, because every signature names the address ([NETWORK.md](../docs/NETWORK.md#a-network-that-moves)).

### Request logs

The deploy keeps the Worker's errors, and no record of each request. A network deployed before that was the default keeps its own setting: for the same, set `"observability": { "enabled": true, "logs": { "enabled": true, "invocation_logs": false } }` in `networks/<name>.jsonc` and deploy again. `"invocation_logs": true` records each request's URL, for debugging.

### Other settings

Each is `--var KEY=VALUE`.

| Setting | What it does |
| --- | --- |
| `PUSH_RELAYS` | The relays the network sends notifications through, separated by commas. Unset or `none`, the network sends no notifications. A relay passes sealed notes to Apple and can't read them, and a device naming one that isn't listed is refused. To run your own, for an app you build yourself, see [push/README.md](../push/README.md). Fatline's, `https://push.fatline.tech`, sends only for networks Fatline has approved |
| `APPLE_APP_ID` | Optional, and only for apps whose Associated Domains name this network's domain. Their App IDs, such as `ABCDE12345.com.example.fatline`, separated by commas. The network then serves Apple's association file, so those apps open post links themselves. Invite links always open the web page. Anything not shaped like an App ID is ignored |
| `IPHONE_DOWNLOAD_URL` | Where your members get an iPhone app that opens this network, such as your own TestFlight link. It must start with `https://`. The network's pages then offer the app, and a computer can sign in by showing it a code. Unless set, they never mention one, and tell a phone to use a computer ([On an iPhone](#on-an-iphone)) |
| `FORMER_HOSTS` | Addresses the network had before `NETWORK_HOST`, separated by commas, for a network that moved. Each must still be a route on the Worker ([NETWORK.md](../docs/NETWORK.md#a-network-that-moves)) |
| `STORAGE_LIMIT_GB` | The most the picture bucket may hold, in GB, such as `10` for R2's free allowance, which Cloudflare charges past and doesn't stop at. An upload that would pass it is refused. Set it before the bucket has anything in it: what was there before isn't counted. It limits what's stored, not how often it's read or written |
| `DAILY_READS` | `off` drops the daily limit on each member's reads, for an account on Cloudflare's Workers Paid plan. Reads are still counted, in the database. Leave it unset on the free plan: there the account's database reads stop for the day once they run out, so one member could stop every network on it ([NETWORK.md](../docs/NETWORK.md#errors)) |
| `DIAGNOSTICS` | Optional. `on` keeps the speed, crash and error reports that members choose to send from the iPhone app's Settings. They're rows in the database, which no app or page shows. Off unless set, and then the app doesn't offer to send them ([NETWORK.md](../docs/NETWORK.md#diagnostics)) |
| `PUBLIC_WELCOME` | Optional. What someone who isn't signed in can read of the network: `name` shows its name, and `on` its name, picture and how long posts are kept. Nothing unless set |
| `PQ_REQUIRED` | Optional. `on` requires ML-DSA-65 signatures alongside Ed25519 on every way in (`POST /accounts`, `POST /welcome-back`, `POST /passkeys/signin`, `POST /join`, `POST /session`), and asks native apps without `pq` in `Fatline-Features` to update (`426`). Off unless set ([NETWORK.md](../docs/NETWORK.md#post-quantum-keys-ml-dsa-65)) |

`--domain` sets `NETWORK_HOST`, the host signatures name. `ADMIN_CODE` and `MEDIA_SECRET` are secrets `deploy.sh` sets. Whoever uses the code first is the admin from then on, and the network remembers them itself.

Stories and the Lobby aren't deploy settings: the admin turns each on or off in Settings on the admin pages. The web app is always served.

## Updating

```bash
git pull
npm ci
./deploy.sh --name <name>
```

- It prints the version it replaced. `npx wrangler rollback <version id> -c networks/<name>.jsonc` goes back to it.
- A rollback changes the code, not the database. New tables and columns stay.

## Backing up

```bash
npx wrangler d1 export <name> --remote --output backup.sql
```

The file holds everything posted, so keep it as private as the network. It doesn't include pictures, which are in the bucket.

## A second network on the same account

`./deploy.sh --name <other name>`. Each network keeps its own rate-limit counts, though every copy of this folder uses the same limit namespaces.

## Removing it

This deletes every post and picture for good. Ask the user first, and offer a backup.

```bash
npx wrangler delete -c networks/<name>.jsonc
npx wrangler d1 delete <name>
npx wrangler r2 bucket delete <name>-media
```

Cloudflare only deletes an empty bucket, so empty it first.

## Troubleshooting

`npx wrangler tail -c networks/<name>.jsonc` shows the Worker's errors as they happen. Its output includes request URLs, so don't share it.

| What happens | Usual cause | Next step |
| --- | --- | --- |
| `deploy.sh` says a name is taken | The account already has a Worker, database or bucket by that name | Pick another `--name`, or `--reuse` once the user agrees |
| It stops at "Waiting for" | A new address isn't answering yet | Run the same command again in a few minutes, with the same flags: the name and how long posts are kept are only saved at the end |
| The deploy says "You need to verify your email address to use Workers", or code `10034` | The Cloudflare account's email address isn't verified | Open Cloudflare's email and use its link, or ask for another in the dashboard, then run the same command again. If the address is already verified, it's on Cloudflare's side: ask its support |
| The deploy says you need a `workers.dev` subdomain | The account has never had a Worker, and there was no terminal to ask in | Choose one in the dashboard, under Workers & Pages, then run the same command again |
| Some requests answer Cloudflare's error `1102` | A request went over the free plan's computing time | Open an issue with what you were doing. Workers Paid allows more |
| Any route answers `500` | A binding is missing | `./deploy.sh --dry-run --name <name>` and compare its list of bindings |
| Every API route answers `500` after an update, and the logs name the database's version | The network was made before version 60 of the database, which this code can't update | [Roll back](#updating) to the version before |
| The Fatline app from TestFlight won't open the network | It only opens networks Fatline has approved | Use a computer's browser, or [build your own copy](#on-an-iphone) |
| A phone says the network is for computers | It has no iPhone app to offer | The same |
| `npm run admin` says nobody is signed in as the admin | Nobody has used the admin link yet, or the admin signed out everywhere | Open the link from step 3, or sign in at the network's address with the admin's passkey, then run it again |
| `npm run admin` says to run `deploy.sh` once more | The network was deployed before this command existed | Run it. It saves the network's address |
| The admin code is refused | Someone already used it | The first `SELECT` in step 3 shows who |
| The admin's join answers `401` | `NETWORK_HOST` isn't the address they opened, or the computer's clock is more than 10 minutes off | Compare the two hosts, then check the clock |
| A yellow warning about Smart Placement during the deploy | Wrangler prints it for any Worker set up this way | Nothing. It's harmless |
| A page's console says `static.cloudflareinsights.com` was blocked | Cloudflare adds its analytics script to pages on some domains, and the network's own policy refuses it | Nothing breaks. To stop it, turn off Web Analytics for the domain in the Cloudflare dashboard |
| A join answers `429` | More than about 10 people joining in a minute from one address, such as one Wi-Fi | Wait a minute |
| No picture button, and uploads answer `503` | The network has no bucket | Add R2 to the account, then run `./deploy.sh` again |
| `/admin` answers `401`, or `302` to `*.cloudflareaccess.com` | The admin pages open only through a one-time link, and behind Cloudflare Access if you put it in front of `/admin` | `npm run admin`, for a new link |

## Getting help

For anything this table doesn't fix, [open an issue](https://github.com/danromero/fatline-monorepo/issues) with the step, what it printed, and the versions of Node.js and Wrangler (`npx wrangler --version`). Issues are public, so leave out the admin code, invite links, the network's address if it's private, and anything posted there. For a security problem, see [SECURITY.md](../SECURITY.md) instead.
