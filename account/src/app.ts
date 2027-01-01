import { words } from "./challenges.ts";
import { APP_ORIGIN, Refusal, refuse, type Env } from "./env.ts";
import { fail, isJSON, json, rateLimitKey, readJSON, refusal } from "./http.ts";
import { randomId, sha256Hex } from "./ids.ts";
import { make, makeOptions, nameOf, use, useOptions, type Account } from "./passkeys.ts";

/**
 * What the iPhone app asks, at https://account.fatline.tech/app/. One use of the passkey starts a session
 * of ten minutes, which the app keeps in memory and trades for passes: one lets one device key in to one
 * network, once.
 */

export const SESSION_LIFE = 10 * 60;
export const PASS_LIFE = 2 * 60;
/**
 * Accounts a day one address can start, finished or not (an IPv6 address by its /64): room for a big gathering on one Wi-Fi.
 * Joining on a network's page isn't counted here, since that takes an invite.
 */
export const CREATES_PER_DAY = 50;
const BODY_LIMIT = 64 * 1024;
const HOST = /^(?=.{1,253}$)[a-z0-9.-]+(:\d{1,5})?$/;
const DEVICE_KEY = /^[0-9a-f]{64}$/;

async function startSession(env: Env, account: Account, now: number) {
  const token = randomId(32);
  const networks = await env.DB.prepare("SELECT host, name FROM memberships WHERE account = ? ORDER BY joined, host")
    .bind(account.id).all<{ host: string; name: string }>();
  await env.DB.prepare("INSERT INTO sessions (token, account, expires) VALUES (?, ?, ?)").bind(await sha256Hex(token), account.id, now + SESSION_LIFE).run();
  return json({ token, account: account.id, name: account.name, networks: networks.results.map(({ host, name }) => ({ host, name })) });
}

/** The live session's account and the key its requests count against, or null. */
async function sessionOf(request: Request, env: Env, now: number) {
  const token = request.headers.get("authorization")?.match(/^Bearer ([A-Za-z0-9_-]{43})$/i)?.[1];
  if (!token) return null;
  const key = await sha256Hex(token);
  const row = await env.DB.prepare("SELECT account, expires FROM sessions WHERE token = ? AND expires >= ?").bind(key, now).first<{ account: string; expires: number }>();
  return row && { ...row, key };
}

async function pass(env: Env, account: string, body: Record<string, unknown>, now: number) {
  const { host, deviceKey, purpose } = body;
  if (typeof host !== "string" || !HOST.test(host) || typeof deviceKey !== "string" || !DEVICE_KEY.test(deviceKey) || (purpose !== "signin" && purpose !== "join" && purpose !== "link")) {
    return fail("Invalid request.", 400);
  }
  if (purpose === "signin") {
    const member = await env.DB.prepare("SELECT 1 FROM memberships WHERE account = ? AND host = ?").bind(account, host).first();
    if (!member) return refuse("no-network");
  }
  const made = randomId(16);
  await env.DB.prepare("INSERT INTO passes (id, account, host, device_key, purpose, expires) VALUES (?, ?, ?, ?, ?, ?)")
    .bind(await sha256Hex(made), account, host, deviceKey, purpose, now + PASS_LIFE).run();
  return json({ pass: made });
}

/** Counts one new account for this address today, or answers false at the cap. One statement, so racing calls can't pass it. */
async function countCreation(env: Env, address: string, now: number) {
  const day = Math.floor(now / 86_400);
  const row = await env.DB.prepare(`INSERT INTO creations (address, day, count) VALUES (?1, ?2, 1)
      ON CONFLICT (address, day) DO UPDATE SET count = count + 1 WHERE count < ?3 RETURNING count`)
    .bind(await sha256Hex(`${day}:${address}`), day, CREATES_PER_DAY).first();
  return row !== null;
}

const tooMany = () => fail("Too many requests. Try again in a minute.", 429, { "Retry-After": "60" });

const ROUTES = new Set(["/app/options", "/app/signin", "/app/create/options", "/app/create", "/app/pass"]);

async function answer(request: Request, env: Env, clock: () => number): Promise<Response> {
  const { pathname } = new URL(request.url);
  if (!ROUTES.has(pathname)) return fail("Not found.", 404);
  if (request.method !== "POST") return fail("Method not allowed.", 405, { Allow: "POST" });

  // Before any count, or a page on another site could use up its visitor's requests.
  if (!isJSON(request)) return fail("Send JSON.", 415);

  const address = rateLimitKey(request.headers.get("cf-connecting-ip") ?? "unknown");
  // Sessions are free to start, so passes also count by address, before a made-up token costs a read.
  if (pathname === "/app/pass" && !(await env.PASSES.limit({ key: address })).success) return tooMany();
  const session = pathname === "/app/pass" ? await sessionOf(request, env, clock()) : null;
  const { success } = session ? await env.SESSION.limit({ key: session.key }) : await env.UNSIGNED.limit({ key: address });
  if (!success) return tooMany();
  // An account is for good, and takes no invite. Counted before the phone makes a passkey, since a refusal
  // after that leaves one saved with no account. Each challenge opens one account at most.
  if (pathname === "/app/create/options" && !(await env.CREATES.limit({ key: address })).success) return tooMany();

  if (pathname === "/app/options") return json(await useOptions(env, words.appGet(), clock()));
  if (pathname === "/app/pass" && !session) return refuse("signed-out");
  const body = await readJSON(request, BODY_LIMIT);
  if (body instanceof Response) return body;
  // Read after the body, which can take as long as the sender likes: a challenge or session that ended meanwhile has ended.
  const now = clock();
  if (session && session.expires < now) return refuse("signed-out");
  switch (pathname) {
    case "/app/signin":
      return startSession(env, await use(env, { used: body.passkey, origin: APP_ORIGIN, what: words.appGet() }, now), now);
    case "/app/create/options": {
      const name = nameOf(body.name);
      if (!(await countCreation(env, address, now))) {
        return fail("Too many new accounts from here today. Try again tomorrow.", 429, { "Retry-After": String(86_400 - (now % 86_400)) });
      }
      return json(await makeOptions(env, name, (account) => words.appCreate(account, name), now));
    }
    case "/app/create": {
      const name = nameOf(body.name);
      const what = (account: string) => words.appCreate(account, name);
      const account = await make(env, { account: body.account, name, made: body.passkey, origin: APP_ORIGIN, what }, now);
      // One answer starts one session. Whoever sends it again uses the passkey instead.
      return account.again ? refuse("made") : startSession(env, account, now);
    }
    default:
      return pass(env, session!.account, body, now);
  }
}

export async function route(request: Request, env: Env, clock: () => number): Promise<Response> {
  try {
    return await answer(request, env, clock);
  } catch (error) {
    if (error instanceof Refusal) return refusal(error.code);
    console.error("request_failed", error instanceof Error ? error.name : "unknown");
    return fail("Something went wrong.", 500);
  }
}
