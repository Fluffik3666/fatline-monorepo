import { WorkerEntrypoint } from "cloudflare:workers";
import { route } from "./app.ts";
import { Refusal, refuse, type Env } from "./env.ts";
import { insecure, secured } from "./http.ts";
import * as networks from "./networks.ts";
import type { Made, Used } from "./passkeys.ts";

const seconds = (ms = Date.now()) => Math.floor(ms / 1000);

/**
 * For the networks' Workers, over a service binding whose `props` name the network:
 * `{ binding: "ACCOUNT", service: "fatline-account", entrypoint: "Networks", props: { host } }`.
 * Each method throws an `Error` whose message is a code (env.ts). Any other message is an outage.
 */
export class Networks extends WorkerEntrypoint<Env, { host?: string }> {
  createOptions(deviceKey: string, username: string) {
    return run(this.ctx, (host) => networks.createOptions(this.env, host, seconds(), deviceKey, username));
  }

  create(deviceKey: string, account: string, username: string, made: Made) {
    return run(this.ctx, (host) => networks.create(this.env, host, seconds(), deviceKey, account, username, made));
  }

  getOptions(deviceKey: string, purpose: string) {
    return run(this.ctx, (host) => networks.getOptions(this.env, host, seconds(), deviceKey, purpose));
  }

  use(deviceKey: string, purpose: string, used: Used) {
    return run(this.ctx, (host) => networks.usePasskey(this.env, host, seconds(), deviceKey, purpose, used));
  }

  redeem(deviceKey: string, pass: string, purpose: string) {
    return run(this.ctx, (host) => networks.redeem(this.env, host, seconds(), deviceKey, pass, purpose));
  }

  joined(networkId: string, name: string) {
    return run(this.ctx, (host) => networks.joined(this.env, host, seconds(), networkId, name));
  }

  left(networkId: string, since?: number) {
    return run(this.ctx, (host) => networks.left(this.env, host, seconds(), networkId, since));
  }
}

/** Not a method, since every method of an entrypoint can be called from outside. */
async function run<Result>(ctx: { props: { host?: string } }, work: (host: string) => Promise<Result>): Promise<Result> {
  try {
    const host = ctx.props?.host;
    return await work(typeof host === "string" && host !== "" ? host : refuse("refused"));
  } catch (error) {
    if (error instanceof Refusal) throw new Error(error.code);
    console.error("rpc_failed", error instanceof Error ? error.name : "unknown");
    throw new Error("unavailable");
  }
}

/** How long an account made in the app waits for its first use on a network. */
const UNUSED_LIFE = 30 * 86_400;
/**
 * Accounts no network can know: made in the app, never used on one, and with no pass or session under way.
 * One a network might know is never here, since deleting it would make its member a stranger there.
 */
const UNUSED = `SELECT id FROM accounts WHERE kept = 0 AND created < ?1
  AND NOT EXISTS (SELECT 1 FROM memberships WHERE account = accounts.id)
  AND NOT EXISTS (SELECT 1 FROM grants WHERE account = accounts.id)
  AND NOT EXISTS (SELECT 1 FROM passes WHERE account = accounts.id)
  AND NOT EXISTS (SELECT 1 FROM sessions WHERE account = accounts.id)`;

/**
 * Takes out what has expired: never a passkey, a membership or an account anyone has used on a network. Spent
 * challenges stay an hour longer, so a request that was already under way can't spend one again. With
 * CLEAR_UNUSED on, accounts nobody ever used go too, first, while an expired pass still holds one back.
 */
export async function cleanup(env: Env, now: number) {
  if (env.CLEAR_UNUSED === "on") {
    const [, accounts] = await env.DB.batch([
      env.DB.prepare(`DELETE FROM credentials WHERE account IN (${UNUSED})`).bind(now - UNUSED_LIFE),
      env.DB.prepare(`DELETE FROM accounts WHERE id IN (${UNUSED})`).bind(now - UNUSED_LIFE),
    ]);
    if (accounts!.meta.changes) console.log("unused_accounts_deleted", accounts!.meta.changes);
  }
  await env.DB.prepare("DELETE FROM creations WHERE day < ?").bind(Math.floor(now / 86_400)).run();
  const ends = { used: now - 60 * 60, passes: now, sessions: now, grants: now };
  await env.DB.batch(Object.entries(ends).map(([table, before]) => env.DB.prepare(`DELETE FROM ${table} WHERE expires < ?`).bind(before)));
}

export default {
  async fetch(request: Request, env: Env) {
    return insecure(request) ?? secured(request, await route(request, env, () => seconds()));
  },
  async scheduled(controller: ScheduledController, env: Env) {
    await cleanup(env, seconds(controller.scheduledTime));
  },
} satisfies ExportedHandler<Env>;
