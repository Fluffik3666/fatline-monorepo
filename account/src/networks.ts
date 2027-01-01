import { networkOrigin } from "../../network/src/protocol/approvals.ts";
import { words, type Purpose } from "./challenges.ts";
import { refuse, type Env } from "./env.ts";
import { networkId, sha256Hex } from "./ids.ts";
import { GRANT_LIFE, granting, make, makeOptions, nameOf, use, useOptions, type Account } from "./passkeys.ts";

/**
 * What a network's Worker can ask, over its service binding (`Networks` in index.ts). `host` is always the
 * binding's own, never something the caller said, so one network can't act for another. A network learns
 * its own ID for the account, and the username the account was made with, which is the same on every network.
 */

const DEVICE_KEY = /^[0-9a-f]{64}$/;
const NETWORK_ID = /^[A-Za-z0-9_-]{22}$/;
/** As long as a network's own name can be (`networkName` in network/src/server/http.ts). */
const MAX_NAME = 64;

const deviceKeyOf = (value: unknown) => (typeof value === "string" && DEVICE_KEY.test(value) ? value : refuse("refused"));
const purposeOf = (value: unknown): Purpose => (value === "signin" || value === "join" || value === "link" ? value : refuse("refused"));
const networkIdOf = (value: unknown) => (typeof value === "string" && NETWORK_ID.test(value) ? value : refuse("refused"));

async function answer(account: Account, host: string) {
  return { networkId: await networkId(account.seed, host), name: account.name };
}

export async function createOptions(env: Env, host: string, now: number, deviceKey: unknown, username: unknown) {
  const key = deviceKeyOf(deviceKey);
  const name = nameOf(username);
  return makeOptions(env, name, (account) => words.create(host, key, account, name), now);
}

export async function create(env: Env, host: string, now: number, deviceKey: unknown, account: unknown, username: unknown, made: unknown) {
  const key = deviceKeyOf(deviceKey);
  const name = nameOf(username);
  const opened = await make(env, { account, name, made, origin: networkOrigin(host), what: (id) => words.create(host, key, id, name), host }, now);
  return answer(opened, host);
}

export async function getOptions(env: Env, host: string, now: number, deviceKey: unknown, purpose: unknown) {
  return useOptions(env, words.get(host, deviceKeyOf(deviceKey), purposeOf(purpose)), now);
}

export async function usePasskey(env: Env, host: string, now: number, deviceKey: unknown, purpose: unknown, used: unknown) {
  const what = words.get(host, deviceKeyOf(deviceKey), purposeOf(purpose));
  return answer(await use(env, { used, origin: networkOrigin(host), what, host }, now), host);
}

/** Trades a pass the app was given for who it's for. It works once, for this network, device key and purpose. */
export async function redeem(env: Env, host: string, now: number, deviceKey: unknown, pass: unknown, purpose: unknown) {
  const key = deviceKeyOf(deviceKey);
  if (typeof pass !== "string" || pass.length > 64) return refuse("too-late");
  const id = await sha256Hex(pass);
  const account = await env.DB.prepare(`SELECT a.id, a.name, a.seed FROM passes p JOIN accounts a ON a.id = p.account
      WHERE p.id = ? AND p.host = ? AND p.device_key = ? AND p.purpose = ? AND p.expires >= ?`)
    .bind(id, host, key, purposeOf(purpose), now).first<Account>();
  if (!account) return refuse("too-late");
  const [taken] = await env.DB.batch([
    env.DB.prepare("DELETE FROM passes WHERE id = ?").bind(id),
    ...await granting(env, account, host, now),
  ]);
  if (taken!.meta.changes === 0) return refuse("too-late");
  return answer(account, host);
}

/** Puts this network on the account's list, or updates its name there. */
export async function joined(env: Env, host: string, now: number, id: unknown, name: unknown) {
  const shown = typeof name === "string" ? [...name.trim()].slice(0, MAX_NAME).join("") : "";
  if (shown === "") return refuse("refused");
  const { meta } = await env.DB.prepare(`INSERT INTO memberships (account, host, network_id, name, joined)
      SELECT account, host, network_id, ?1, ?2 FROM grants WHERE host = ?3 AND network_id = ?4 AND expires >= ?2
      ON CONFLICT (account, host) DO UPDATE SET name = excluded.name`)
    .bind(shown, now, host, networkIdOf(id)).run();
  if (meta.changes === 0) return refuse("refused");
  // The pass already marked it to stay. This covers one opened by an older version, after a rollback.
  await env.DB.prepare(`UPDATE accounts SET kept = 1 WHERE kept = 0
      AND id = (SELECT account FROM memberships WHERE host = ? AND network_id = ?)`).bind(host, networkIdOf(id)).run();
}

/**
 * Takes this network off the account's list for someone who left at `since`, and the grant they had then, so a
 * `joined` that arrives late can't put it back. A grant from a passkey used since stays: they may be joining again.
 */
export async function left(env: Env, host: string, now: number, id: unknown, since: unknown = now) {
  const member = networkIdOf(id);
  if (typeof since !== "number" || !Number.isSafeInteger(since)) return refuse("refused");
  await env.DB.batch([
    env.DB.prepare("DELETE FROM memberships WHERE host = ? AND network_id = ?").bind(host, member),
    env.DB.prepare("DELETE FROM grants WHERE host = ? AND network_id = ? AND expires <= ?").bind(host, member, since + GRANT_LIFE),
  ]);
}
