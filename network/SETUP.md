# Set up a Fatline network

Instructions for a coding agent, or for anyone at a terminal. Deploy this folder to the user's Cloudflare account as their own private network, check it, and hand them the code that makes them its admin.

A Fatline network is a small private social network on one server. People join with an invite from its admin, pick a username, and sign in on a new device with a passkey; the network keeps every account itself, and nothing posted leaves it. The server is a Cloudflare Worker with a D1 database, and an R2 bucket for pictures when the account has R2. [docs/NETWORK.md](../docs/NETWORK.md) is the full spec, and [README.md](README.md) covers running it locally.

This guide follows `deploy.sh` (which runs `client/deploy.ts`), `wrangler.jsonc`, `src/server/env.ts`, and `check.sh` in this folder. If they disagree with it, they're right.

## Rules

- **Never ask for a passkey.** The server doesn't need one from you. Members sign in from the Fatline app or a browser.
- **The admin code is the user's alone.** Whoever uses it first becomes the admin. Show it, or its QR code, to the user only, and never put it in an issue, message, or commit. `deploy.sh` keeps it in `networks/<name>.code`, which git ignores, so a second run can show it again; tell the user to delete that file once they've claimed the network.
- **Keep keys out of chat, files, and the repository.** `deploy.sh` asks for none. If it needs `CLOUDFLARE_API_TOKEN`, the user sets that themselves.
- **Ask before anything that could cost money:** adding R2 to the account, a paid Workers plan, or a domain.
- **Ask before replacing or deleting anything** already on the account. `deploy.sh` won't take over a Worker, database, or bucket with the same name unless it's given `--reuse`.
- **Tell the user what running it means:** whoever runs the server can read everything posted there. Nothing is encrypted between members.

## Ask the user first

1. **The address.** Either the free `workers.dev` address Cloudflare gives the Worker (the default), or a host on a domain already in their Cloudflare account, such as `social.example.com`. Settle this before anyone joins: the apps know a network by its host, and every signature names it.
2. **Its name and how long posts are kept,** if they know. Both can change later on the admin pages.
3. **Who gets in.** Only people with an invite code from the admin. There's no asking to join.

## What it creates

| On the account | Name | Cost |
| --- | --- | --- |
| Worker | `fatline-network`, or `--name` | The server is written to fit the Workers free plan: 100,000 requests a day |
| D1 database | the same | Free plan: 500 MB per database (5 GB per account), 5 million rows read and 100,000 written a day. Workers Paid ($5 a month): 10 GB per database, and no daily limits |
| R2 bucket | the same, plus `-media` | Only when the account has R2, which it adds through a checkout in the dashboard. Free up to 10 GB a month. Without it, the network has no pictures until R2 is added |
| Images binding | | Makes smaller sizes of each picture. 5,000 new sizes a month are free |
| A Durable Object | `LobbyHub` | The Lobby's live room. Free plan: SQLite-backed Durable Objects are included |
| Five rate limits, one hourly cron | | Free |

Nothing here has a monthly fee. The limits are Cloudflare's as of December 29, 2026, so check its pricing pages before promising the user anything. The free plan also allows each request 10 ms of computing time.

## Steps

The user needs:

- **A Cloudflare account with its email address verified.** Cloudflare refuses Workers without that. Signing up sends the link.
- **An iPhone on iOS 27 or later,** to become the admin and make invites. Members can use an iPhone or a computer's browser. In an iPhone's browser they can join, then read and post in the app. There's no Android app, so an invite opened there asks for an iPhone or a computer.

The computer needs macOS or Linux, Node.js 22.18 or later, `git`, `curl`, and `jq`.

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
8. **Prints the address, a QR code, and the admin code** as `CODE@host`.

It takes under a minute on an account that's signed in. A failed check prints what failed and exits with an error; a new address can take a few minutes, and running the same command again, with the same flags, finishes.

| Flag | What it does |
| --- | --- |
| `--name NAME` | The Worker, database and bucket name. Default `fatline-network` |
| `--domain HOST` | A host on a domain in the account ([Use your own domain](#use-your-own-domain)) |
| `--title TEXT` | The network's name in the apps. Default: its address |
| `--keep DAYS` | `forever`, `30` or `14`. Default `forever` |
| `--var KEY=VALUE` | Any setting under [Other settings](#other-settings) |
| `--no-pictures` | Deploys without a bucket even when the account has R2 |
| `--reuse` | Uses a Worker, database or bucket of that name that's already there |
| `--dry-run` | Writes the config and runs Wrangler's dry run. Changes nothing |

### 3. The user joins as admin

This step is the user's, on an iPhone.

1. Install Fatline from [TestFlight](https://testflight.apple.com/join/SnTSSbrE), if it isn't there yet. The code opens in the app, so it does nothing without it.
2. Scan the QR code with the Camera, and open it in Fatline. **Not Sign In on the app's first screen:** that's for people who already have an account. If the code can't be scanned, tap Can't sign in? there, then Use its address, and enter `CODE@host`. Someone already in a network taps the feed's title, then Add Network, and pastes `CODE@host`; to type it instead, they tap Don't see one?, then Use its address.
3. On the network's own page, which the app opens, pick a username, tap Create a passkey, then Back to Fatline. A second page then asks for the passkey they just saved: tap Sign In with Passkey. The passkey is how their next phone or a browser gets in. It's for this network alone, even if they have a Fatline account or are in other networks.
4. The app opens the network, with them as its admin. The code then lets nobody else in.

Then confirm it from your side. `members` should be 1:

```bash
npx wrangler d1 execute <name> --remote -c networks/<name>.jsonc --command "SELECT (SELECT value FROM settings WHERE key = 'admin_fid') AS admin, (SELECT COUNT(*) FROM members) AS members"
```

### 4. Invite someone

Also the user's. In the app, they open Settings, then Manage Network, which signs their browser in to the admin pages at `/admin`.

1. **Settings:** the network's name and how long posts are kept, if they weren't given. A picture is optional. [Stories](../docs/NETWORK.md#stories) and the [Lobby](../docs/NETWORK.md#lobby) are on, and can be turned off here.
2. **Members:** Link for one person (it works once, for 7 days) or Link for a group (anyone, until it's turned off), then Copy.
3. Send the link to a friend. They open it on a phone or a computer, or paste it into Add Network in the app.

Each person picks a username and saves a passkey when the link opens their account. Nobody gets in without an invite. Someone new to Fatline should get the app, then go back to the page and tap Open Fatline.

The admin pages open from the iPhone app. Without it, the [scripted client](README.md#the-scripted-client) can make invites.

### 5. Prove it

Reads can't prove that joining and posting work. Have the user:

1. Post, with a picture if pictures are on.
2. Like it, then delete it.
3. Have one other person join with the invite link and reply to a post.

If all three work, the network is live. Tell the user:

- The address, and that invite links come from the admin pages.
- That Settings on the admin pages has Copy prompt, for an agent to turn on feedback from members and go through it.
- Where the `network` folder is, since updates and removal run from it.
- That whoever has their Cloudflare account can read the network's posts.

## What still goes through Fatline

The network is yours, but three things a member touches come from Fatline unless you build your own:

- **The iPhone app.** Members get it from Fatline's public TestFlight link, which the page at your network's address offers on an iPhone (`IPHONE_DOWNLOAD_URL`). It works with any network's address. To build your own, see [apple/README.md](../apple/README.md).
- **Notifications.** The network seals each note for one device, and Fatline's relay at `push.fatline.tech` passes it to Apple without being able to read it. Apple only takes notes for an app from a relay holding that app's key, so the TestFlight app's notifications have to go through Fatline's. An app you build yourself needs your own relay ([push/README.md](../push/README.md)), named in `PUSH_RELAYS`.
- **Passkeys in the app.** The TestFlight app can only use iOS's own passkey sheet on `*.fatline.tech`. On your own domain it signs in through the network's web page in a sheet instead, which works the same but looks different.

**Your network keeps its own accounts.** Networks on fatline.tech can use one Fatline account, with one passkey for all of them. Yours can't yet: each member has a username and a passkey for your network alone, and signing in never asks Fatline anything.

Fatline never sees your network's posts, members or pictures.

## Options

Run `./deploy.sh --name <name>` again after each change. Settings carry over from `networks/<name>.jsonc`, so a flag only needs giving once.

### Use your own domain

`--domain social.example.com`. The domain must be an active zone in the same Cloudflare account, and the host must have no DNS record yet.

- It turns off the `workers.dev` address, so the network has one address, and sets `NETWORK_HOST`, the host signatures name. It must be exactly what people type into Add Network.
- Cloudflare makes the DNS record and certificate. A new host can take a few minutes, and a computer that looked it up too early can keep failing for up to half an hour.
- Choose it on the first deploy. Changing the address after people have joined means each of them adds the network again, so `deploy.sh` refuses a different `--domain` later; edit `networks/<name>.jsonc` by hand if that's really wanted.
- **If you do move:** keep the old address on the Worker as a second route, set `NETWORK_HOST` to the new host and `FORMER_HOSTS` to the old one. The old address then sends browsers to the new one, and the app shows the network there as one to remove, so each member adds it again at the new address. Posts stay, but the iPhone app hides the ones from before the move, because every signature names the address ([NETWORK.md](../docs/NETWORK.md#a-network-that-moves)).

### Request logs

The deploy turns Cloudflare's request logs on. They record each request's URL. To turn them off, set `"observability": { "enabled": false }` in `networks/<name>.jsonc` and deploy again. Turn them back on while debugging.

### Other settings

Each is `--var KEY=VALUE`.

| Setting | What it does |
| --- | --- |
| `PUSH_RELAYS` | The relays the network sends notifications through, separated by commas. Defaults to `https://push.fatline.tech`, which passes sealed notes to Apple and can't read them. A device naming any other relay is refused. `none` turns notifications off. To run your own relay, for an app you build yourself, see [push/README.md](../push/README.md) |
| `APPLE_APP_ID` | Optional, and only for apps whose Associated Domains name this network's domain. Their App IDs, such as `ABCDE12345.com.example.fatline`, separated by commas. The network then serves Apple's association file, so those apps open post links themselves. Invite links always open the web page. Anything not shaped like an App ID is ignored |
| `IPHONE_DOWNLOAD_URL` | Where the page at your network's address sends iPhones for the app. Defaults to Fatline's public TestFlight link |
| `FORMER_HOSTS` | Addresses the network had before `NETWORK_HOST`, separated by commas, for a network that moved. Each must still be a route on the Worker ([NETWORK.md](../docs/NETWORK.md#a-network-that-moves)) |
| `DAILY_READS` | `off` drops the daily limit on each member's reads, for an account on Cloudflare's Workers Paid plan. Reads are still counted, in the database. Leave it unset on the free plan: there the account's database reads stop for the day once they run out, so one member could stop every network on it ([NETWORK.md](../docs/NETWORK.md#errors)) |
| `DIAGNOSTICS` | Optional. `on` keeps the speed, crash and error reports that members choose to send from the iPhone app's Settings. They're rows in the database, which no app or page shows. Off unless set, and then the app doesn't offer to send them ([NETWORK.md](../docs/NETWORK.md#diagnostics)) |
| `PUBLIC_WELCOME` | Optional. What someone who isn't signed in can read of the network: `name` shows its name, and `on` its name, picture and how long posts are kept. Nothing unless set |
| `PQ_REQUIRED` | Optional. `on` requires ML-DSA-65 signatures alongside Ed25519 on every way in (`POST /accounts`, `POST /welcome-back`, `POST /passkeys/signin`, `POST /join`, `POST /session`), and asks native apps without `pq` in `Fatline-Features` to update (`426`). Off unless set ([NETWORK.md](../docs/NETWORK.md#post-quantum-keys-ml-dsa-65)) |

`--domain` sets `NETWORK_HOST`, the host signatures name. `ADMIN_CODE` and `MEDIA_SECRET` are secrets `deploy.sh` sets. Whoever uses the code first is the admin from then on, and the network remembers them itself.

Stories and the Lobby aren't deploy settings: the admin turns each on or off in Settings on the admin pages. The web app is always served, since invite links and the iPhone app's sign-in on your own domain go through its pages.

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
| The app can't add the network | They entered the address alone, not the admin code | Have them enter `CODE@host`, from `networks/<name>.code` or the deploy's output |
| The admin code is refused | Someone already used it | The first `SELECT` in step 3 shows who |
| The admin's join answers `401` | `NETWORK_HOST` isn't the address they typed, or the device's clock is more than 10 minutes off | Compare the two hosts |
| The app says there's no Fatline passkey | They tapped Sign In, which looks for a Fatline account, and this network keeps its own | Use the invite link or the QR code. To sign in again, tap Can't sign in? on the first screen, or Don't see one? on the list of networks, then Use its address, and enter the network's address |
| A yellow warning about Smart Placement during the deploy | Wrangler prints it for any Worker set up this way | Nothing. It's harmless |
| A page's console says `static.cloudflareinsights.com` was blocked | Cloudflare adds its analytics script to pages on some domains, and the network's own policy refuses it | Nothing breaks. To stop it, turn off Web Analytics for the domain in the Cloudflare dashboard |
| A join answers `429` | More than about 10 people joining in a minute from one address, such as one Wi-Fi | Wait a minute |
| No picture button, and uploads answer `503` | The network has no bucket | Add R2 to the account, then run `./deploy.sh` again |
| `/admin` answers `401`, or `302` to `*.cloudflareaccess.com` | The admin pages open only through a one-time link, and behind Cloudflare Access if you put it in front of `/admin` | In the app: Settings, then Manage Network |

## Getting help

For anything this table doesn't fix, [open an issue](https://github.com/danromero/fatline-monorepo/issues) with the step, what it printed, and the versions of Node.js and Wrangler (`npx wrangler --version`). Issues are public, so leave out the admin code, invite links, the network's address if it's private, and anything posted there. For a security problem, see [SECURITY.md](../SECURITY.md) instead.
