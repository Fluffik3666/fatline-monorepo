import { base64url, fromBase64url } from "../../network/src/protocol/base64url.ts";
import { usernameKey } from "../../network/src/protocol/usernames.ts";
import { challengeIn, PasskeyError, verifyMadePasskey, verifyUsedPasskey } from "../../network/src/protocol/webauthn.ts";
import { CHALLENGE_LIFE, isLive, isOurs, mint, spending } from "./challenges.ts";
import { refuse, RP_ID, type Env } from "./env.ts";
import { hex, networkId, randomId, unhex } from "./ids.ts";

/** Making and using the Fatline passkey, the same whether a network's page or the app asks. */

/** How long a network has, after someone used their passkey there, to say they joined. */
export const GRANT_LIFE = 24 * 60 * 60;

/** The longest passkey ID kept, in bytes. */
const MAX_CREDENTIAL = 256;

export const ACCOUNT = /^[A-Za-z0-9_-]{22}$/;

export interface Made {
  clientDataJSON: string;
  attestationObject: string;
  label?: string;
}

export interface Used {
  id: string;
  clientDataJSON: string;
  authenticatorData: string;
  signature: string;
}

export interface Account {
  id: string;
  name: string;
  seed: string;
}

/** A field's bytes. Whoever sent something else gets `refused`, as for anything that doesn't check out. */
function bytes(from: unknown, field: string, limit: number): Uint8Array {
  const value = typeof from === "object" && from !== null ? (from as Record<string, unknown>)[field] : undefined;
  const found = typeof value === "string" && value.length <= Math.ceil(limit * 4 / 3) + 2 ? fromBase64url(value) : null;
  if (!found || found.length === 0 || found.length > limit) return refuse("refused");
  return found;
}

/**
 * The name a passkey is saved under, or a refusal. It's only a label, so it's looser than a new username:
 * an older member's can have dots. The network checks the username itself.
 */
export function nameOf(typed: unknown): string {
  const name = typeof typed === "string" && typed.length <= 128 ? usernameKey(typed) : "";
  return /^[a-z0-9._-]{1,64}$/.test(name) ? name : refuse("refused");
}

/** `webauthn.ts` says why in a person's words; the caller only learns that it didn't check out. */
function checked<Result>(run: () => Result): Result {
  try {
    return run();
  } catch (error) {
    if (error instanceof PasskeyError) return refuse("refused");
    throw error;
  }
}

/** Whether the answer says it came from `origin`, for a passkey with no key here to check it by. */
function cameFrom(clientDataJSON: Uint8Array, origin: string): boolean {
  try {
    const said = JSON.parse(new TextDecoder().decode(clientDataJSON)) as { type?: unknown; origin?: unknown; crossOrigin?: unknown } | null;
    return said?.type === "webauthn.get" && said.origin === origin && said.crossOrigin !== true;
  } catch {
    return false;
  }
}

/** What WebAuthn's `create` takes, for a new account. `what` says what the challenge is for, given the account's ID. */
export async function makeOptions(env: Env, name: string, what: (account: string) => string, now: number) {
  const account = randomId(16);
  return {
    challenge: base64url(await mint(env, what(account), now)),
    rp: { id: RP_ID, name: "Fatline" },
    user: { id: account, name, displayName: name },
    pubKeyCredParams: [{ type: "public-key" as const, alg: -7 }],
    authenticatorSelection: { residentKey: "required" as const, userVerification: "required" as const },
    attestation: "none" as const,
    timeout: CHALLENGE_LIFE * 1000,
    account,
  };
}

/** What WebAuthn's `get` takes. It names no passkeys, so it says nothing about who has an account. */
export async function useOptions(env: Env, what: string, now: number) {
  return { challenge: base64url(await mint(env, what, now)), rpId: RP_ID, userVerification: "required" as const, timeout: CHALLENGE_LIFE * 1000 };
}

/**
 * Says that `account` just used its passkey, or a pass, on `host`, and that the account stays for good, since that
 * network may know it from now on. Runs only if the statement before it changed a row.
 */
export async function granting(env: Env, account: Account, host: string, now: number) {
  const grant = env.DB.prepare(`INSERT INTO grants (account, host, network_id, expires) SELECT ?1, ?2, ?3, ?4 WHERE changes() = 1
      ON CONFLICT (account, host) DO UPDATE SET expires = excluded.expires`)
    .bind(account.id, host, await networkId(account.seed, host), now + GRANT_LIFE);
  return [grant, env.DB.prepare("UPDATE accounts SET kept = 1 WHERE id = ? AND kept = 0 AND changes() = 1").bind(account.id)];
}

/**
 * Checks a passkey just made and opens its account, with a grant for `host` when a network's page made it.
 * The same answer sent again, because the first reply was lost, says `again` while the challenge is good.
 * After that it's `made`: the passkey works, so nobody hides it, but this old answer doesn't sign anyone in.
 */
export async function make(
  env: Env, from: { account: unknown; name: string; made: unknown; origin: string; what: (account: string) => string; host?: string }, now: number,
): Promise<Account & { again: boolean }> {
  const { account: id, name, made, origin, host } = from;
  if (typeof id !== "string" || !ACCOUNT.test(id)) return refuse("refused");
  const clientDataJSON = bytes(made, "clientDataJSON", 4096);
  const attestationObject = bytes(made, "attestationObject", 16 * 1024);
  const challenge = challengeIn(clientDataJSON);
  if (!(await isOurs(env, challenge, from.what(id)))) return refuse("too-late");
  const passkey = checked(() => verifyMadePasskey({ clientDataJSON, attestationObject }, { challenge: challenge!, origin, rpId: RP_ID }));
  // WebAuthn allows 1,023 bytes. Passkeys that sync use 16 to 32, and this is kept for good.
  if (passkey.id.length > MAX_CREDENTIAL) return refuse("refused");
  const credential = base64url(passkey.id);
  const publicKey = hex(passkey.publicKey);
  const there = () => env.DB.prepare(`SELECT a.id, a.name, a.seed FROM credentials c JOIN accounts a ON a.id = c.account
      WHERE c.id = ? AND c.account = ? AND c.public_key = ?`).bind(credential, id, publicKey).first<Account>();
  if (!isLive(challenge!, now)) return refuse((await there()) ? "made" : "too-late");
  const label = (made as { label?: unknown }).label;
  const account: Account = { id, name, seed: randomId(32) };
  const [spent, opened] = await env.DB.batch([
    spending(env, challenge!),
    env.DB.prepare(`INSERT INTO accounts (id, name, seed, created, kept) SELECT ?1, ?2, ?3, ?4, ?6
        WHERE changes() = 1 AND NOT EXISTS (SELECT 1 FROM credentials WHERE id = ?5) ON CONFLICT (id) DO NOTHING`)
      .bind(id, name, account.seed, now, credential, host === undefined ? 0 : 1),
    env.DB.prepare(`INSERT INTO credentials (id, account, public_key, sign_count, synced, label, added)
        SELECT ?1, ?2, ?3, ?4, ?5, ?6, ?7 WHERE changes() = 1`)
      .bind(credential, id, publicKey, passkey.signCount, passkey.synced ? 1 : 0, typeof label === "string" ? label.trim().slice(0, 64) || null : null, now),
    ...(host === undefined ? [] : await granting(env, account, host, now)),
  ]);
  if (opened!.meta.changes === 1) return { ...account, again: false };
  const already = await there();
  return already ? { ...already, again: true } : refuse(spent!.meta.changes === 0 ? "too-late" : "refused");
}

/** Checks that someone used their passkey for `what`, on `origin`, and grants `host` when a network's page asked. */
export async function use(env: Env, from: { used: unknown; origin: string; what: string; host?: string }, now: number): Promise<Account> {
  const { used, origin, host } = from;
  const id = base64url(bytes(used, "id", 1023));
  const clientDataJSON = bytes(used, "clientDataJSON", 4096);
  const authenticatorData = bytes(used, "authenticatorData", 1024);
  const signature = bytes(used, "signature", 256);
  const challenge = challengeIn(clientDataJSON);
  if (!(await isOurs(env, challenge, from.what)) || !isLive(challenge!, now)) return refuse("too-late");
  if (!cameFrom(clientDataJSON, origin)) return refuse("refused");
  const row = await env.DB.prepare(`SELECT a.id, a.name, a.seed, c.public_key, c.sign_count FROM credentials c JOIN accounts a ON a.id = c.account
      WHERE c.id = ?`).bind(id).first<Account & { public_key: string; sign_count: number }>();
  if (!row) return refuse(env.SIGNAL_UNKNOWN === "on" ? "unknown" : "refused");
  const { signCount } = checked(() => verifyUsedPasskey({ clientDataJSON, authenticatorData, signature }, unhex(row.public_key), { challenge: challenge!, origin, rpId: RP_ID }));
  // A passkey that counts its uses only counts up: one that didn't means two copies of a key. Synced
  // passkeys never count, and always say 0.
  if ((signCount !== 0 || row.sign_count !== 0) && signCount <= row.sign_count) return refuse("copied");
  const account: Account = { id: row.id, name: row.name, seed: row.seed };
  const [spent, marked] = await env.DB.batch([
    spending(env, challenge!),
    env.DB.prepare(`UPDATE credentials SET sign_count = ?1, used = ?2 WHERE id = ?3 AND changes() = 1
        AND (sign_count < ?1 OR (sign_count = 0 AND ?1 = 0))`).bind(signCount, now, id),
    ...(host === undefined ? [] : await granting(env, account, host, now)),
  ]);
  if (spent!.meta.changes === 0) return refuse("too-late");
  // Another use with a higher count landed between the read and the write.
  if (marked!.meta.changes === 0) return refuse("refused");
  return account;
}
