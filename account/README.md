# Fatline account

The Cloudflare Worker behind the one Fatline passkey, at `account.fatline.tech`. It checks the passkey, remembers which networks you're in, and tells each network who you are by an ID made for that network alone.

**Fatline runs it, and your own network doesn't need it.** A network you host makes its own passkeys. The code is here so anyone can check what Fatline can and can't see.

## What it keeps

- **Your account:** the username from your first network, and when it was made.
- **Your passkey:** its public key, its label, whether it syncs, its count of uses, and when it was added and last used.
- **Your networks:** each one's address and name, your ID there, and when you joined.
- **For a day:** how many accounts were started from your internet address, under a hash of the address and the day.
- **For a short time:** where you used the passkey, for a day, so a network can say you joined. App sessions last ten minutes and passes two, kept as hashes with the network and device key a pass is for. What has expired goes within the hour.

It never gets your posts, pictures or profile. It keeps no history of sign-ins, only the last use. Your IP address is used to limit requests. Only that daily hash of it is stored, and it isn't written to its logs.

`accounts.seed` makes everyone's network IDs. Losing it would make every member a stranger on every network, so a restore must bring `accounts` back whole.

## What a network learns

An ID that's different on every network, and the username you picked on your first one. So two networks can't match you by ID, but the same username, or the passkey's own ID that a network's page sees, can link you.

## Who calls it

- **Networks**, over a service binding to `Networks` (`src/networks.ts`). The binding's `props.host` says which network is calling; no argument can.
- **The app**, at `https://account.fatline.tech/app/*` (`src/app.ts`). A session lasts ten minutes, a pass two.

A page on `account.fatline.tech` itself is refused everywhere.

## Who can use it

Only networks on the same Cloudflare account, since a service binding reaches no other. A pass the app asks for any other address can't be used. One address can start making an account 50 times a day in the app, finished or not. Joining on a network's page takes an invite, and isn't counted.

## Known limits

- You can't yet delete an account, or remove or replace its passkey, here or in the app. If someone else gets your passkey, each network's admin can still sign you out there.
- Whoever runs this server could sign in as you on the networks that use it, since they take its word for who you are. Networks that don't use it aren't affected.

Found a way past what this page says? [Report it privately](https://github.com/danromero/fatline-monorepo/security/advisories/new).

## Settings

| Name | What |
| --- | --- |
| `CHALLENGE_SECRET` | A Worker secret, 32 characters or more. Without it every request fails. Changing it only ends sign-ins under way |
| `CLEAR_UNUSED` | `on` deletes an account made in the app and never used on any network in 30 days, with its passkey. Off, they stay. Any account a network might know is never touched. A version from before `0002_unused.sql` doesn't mark accounts as used, so before turning this on, and after ever rolling back to one, run `UPDATE accounts SET kept = 1` on the database |
| `SIGNAL_UNKNOWN` | `on` answers `unknown` for a passkey nobody has, and password managers then hide it. **Turn it `off` before restoring or moving the database**, or good passkeys get hidden |

`wrangler.jsonc` has zeros for the database ID. Fatline deploys from a private copy with the real one.

## Checks

It shares the passkey checks and username rules in `network/src/protocol/`, so install `network` first.

```bash
cd network && npm ci && cd ../account && npm ci && npm test && npm run typecheck && npx wrangler deploy --dry-run
```

A new table or column is a new file in `migrations/`.
