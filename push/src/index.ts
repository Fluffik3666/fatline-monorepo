import { send, type Fetcher, type Keys, type Result } from "./apns";
import { approval, approvedNetworks, countSender, hashedNetworks, zoneApproved } from "./approved";
import { check, claim, cleanup, countRegistration, create, remove, removeWithSecret, setToken } from "./handles";
import { allowedApps, deviceToken, HANDLE, MAX_NOTES, MAX_SEALED, parseNotes, parseRegistration, SECRET } from "./wire";
import { BASE_HEADERS, fail, insecure, json, rateLimitKey, readLimited, secured } from "./http";

/** The relay at push.fatline.tech. See README.md, and docs/NETWORK.md under Notifications. */
export interface Env extends Keys {
  DB: D1Database;
  /** Comma-separated bundle IDs. A registration for any other app gets `400`. */
  APPS: string;
  /** Whether only approved networks may send: `off`, `watch` or `on` (approved.ts). Unset is off. */
  APPROVAL?: string;
  /** The networks this relay sends for, separated by commas. Read while APPROVAL isn't off, and at `GET /networks`. */
  APPROVED_NETWORKS?: string;
  /** Per address, for the routes phones call. */
  HANDLES: RateLimit;
  /** Per sending domain, for `POST /send`. */
  SENDERS: RateLimit;
}

interface Options {
  /** Apple's push service. Tests pass a fake. */
  apple?: Fetcher;
  nowMs?: number;
}

const HANDLE_BODY_LIMIT = 1024;
/** 40 notes at their largest, with room for the JSON around them. */
const SEND_BODY_LIMIT = MAX_NOTES * (MAX_SEALED + 256);

const noContent = () => new Response(null, { status: 204, headers: BASE_HEADERS });
const tooMany = () => fail("Too many requests. Try again in a minute.", 429, { "Retry-After": "60" });


/**
 * The JSON body, `413` if it's too big, or `415` without a JSON content type. Requiring the type means
 * a web page can't post here without a preflight, which this Worker never answers.
 */
async function readJSON(request: Request, limit: number): Promise<{ body: unknown } | Response> {
  if (!/^application\/json(\s*;|$)/i.test(request.headers.get("content-type") ?? "")) return fail("Send JSON.", 415);
  const bytes = await readLimited(request, limit);
  if (!bytes) return fail("Too large.", 413);
  try {
    return { body: JSON.parse(new TextDecoder().decode(bytes)) };
  } catch {
    return fail("Invalid request.", 400);
  }
}

/** The secret from `Authorization: Bearer <secret>`, or null. */
function bearer(request: Request) {
  const secret = request.headers.get("authorization")?.match(/^Bearer ([A-Za-z0-9_-]+)$/i)?.[1];
  return secret && SECRET.test(secret) ? secret : null;
}


/**
 * Who's sending. Cloudflare adds `CF-Worker` (the calling Worker's zone) to a Worker's requests, and
 * every Worker shares Cloudflare's addresses, so the zone is the only useful key for them. A server
 * that isn't a Worker is known by its address. A caller can't pick its own key: Cloudflare drops a
 * client's `CF-Worker`, even one naming a real zone.
 */
export function sender(request: Request) {
  const worker = workerZone(request);
  if (worker) return `worker:${worker}`;
  return `ip:${rateLimitKey(request.headers.get("cf-connecting-ip") ?? "unknown")}`;
}

/** The calling Worker's domain, as Cloudflare says it, or null for anything that isn't a Worker. */
const workerZone = (request: Request) => request.headers.get("cf-worker")?.trim().toLowerCase() || null;

/**
 * Whether these notes may go. `watch` and `on` count the sender; only `on` turns one away. A count that
 * fails is logged and holds nothing up: it's for looking at, and the answer doesn't need it. A list that
 * can't be read stops `on`, and in `watch`, which turns nobody away, is logged.
 */
async function maySend(request: Request, env: Env, notes: number, nowS: number) {
  const mode = approval(env.APPROVAL);
  if (mode === "off") return true;
  const zone = workerZone(request);
  let list: string[] = [];
  try {
    list = approvedNetworks(env.APPROVED_NETWORKS);
  } catch (error) {
    if (mode === "on") throw error;
    console.error("approved_networks_unreadable");
  }
  const approved = zone !== null && zoneApproved(zone, list);
  try {
    await countSender(env.DB, zone ?? "not-a-worker", approved, notes, nowS);
  } catch (error) {
    console.error("sender_uncounted", error instanceof Error ? error.name : "unknown");
  }
  return approved || mode === "watch";
}

/** `GET /networks`: the approved list as the app reads it. A setting it can't read is an error, never an empty list. */
async function networks(env: Env) {
  return json({ networks: await hashedNetworks(approvedNetworks(env.APPROVED_NETWORKS)) }, 200);
}

async function register(request: Request, env: Env, address: string, nowS: number) {
  const read = await readJSON(request, HANDLE_BODY_LIMIT);
  if (read instanceof Response) return read;
  const registration = parseRegistration(read.body, allowedApps(env.APPS));
  if (!registration) return fail("Invalid registration.", 400);
  if (!(await countRegistration(env.DB, address, nowS))) {
    // Until midnight UTC, when the day's count starts again.
    const wait = 86_400 - (nowS % 86_400);
    return fail("Too many new handles from this address today.", 429, { "Retry-After": String(wait) });
  }
  return json(await create(env.DB, registration, nowS), 201);
}

async function changeHandle(request: Request, env: Env, handle: string, nowS: number) {
  const secret = bearer(request);
  if (!secret) return fail("Send the handle's secret.", 401);
  if (request.method === "DELETE") {
    // Gone already is as good as deleted.
    if ((await removeWithSecret(env.DB, handle, secret)) === "refused") return fail("Wrong secret.", 401);
    return noContent();
  }
  // PUT. A phone that gets 404 makes a new handle and gives it to the network.
  const read = await readJSON(request, HANDLE_BODY_LIMIT);
  const token = read instanceof Response ? null : deviceToken((read.body as { token?: unknown } | null)?.token);
  if (!token) {
    const found = await check(env.DB, handle, secret);
    if (found === "refused") return fail("Wrong secret.", 401);
    if (found === "missing") return fail("No such handle.", 404);
    return read instanceof Response ? read : fail("Invalid token.", 400);
  }
  const updated = await setToken(env.DB, handle, secret, token, nowS);
  if (updated === "refused") return fail("Wrong secret.", 401);
  if (updated === "missing") return fail("No such handle.", 404);
  return noContent();
}

/**
 * Passes each note to Apple for its handle's device. Answers the handles to forget: those Apple no
 * longer knows, which are deleted here, and those that were never here or already went. A note over
 * its handle's hourly limit is dropped, and its handle isn't gone. `failed` says why, once per handle,
 * for each handle a note didn't reach Apple for, so a network can show a person why a test didn't come.
 * `quiet` notes (`POST /quiet`) go as background pushes, which show nothing, and count the same.
 */
async function sendNotes(request: Request, env: Env, nowS: number, apple: Fetcher, quiet = false) {
  if (!(await env.SENDERS.limit({ key: sender(request) })).success) return tooMany();
  const read = await readJSON(request, SEND_BODY_LIMIT);
  if (read instanceof Response) return read;
  const parsed = parseNotes(read.body);
  if ("error" in parsed) return fail(parsed.error, 400);
  const { notes } = parsed;
  // Nothing about a handle is said or changed, so a network approved later goes on where it was.
  if (!(await maySend(request, env, notes.length, nowS))) return fail("This relay doesn't send for this network.", 403);

  const claimed = await claim(env.DB, notes, nowS);
  const gone = new Set<string>();
  const apps = allowedApps(env.APPS);
  const results = await Promise.all(notes.map((note, index): Promise<Result> | Result => {
    const item = claimed[index]!;
    if (item.status === "unknown-handle") {
      gone.add(note.handle);
      return { outcome: "failed", reason: "unknown-handle" };
    }
    if (item.status === "hourly-limit") return { outcome: "failed", reason: "hourly-limit" };
    if (!apps.has(item.target.app)) return { outcome: "failed", reason: "unknown-app" };
    return send({ ...item.target, ...note, ...(quiet ? { quiet } : {}) }, env, nowS, apple);
  }));
  const unregistered = [...new Set(notes.filter((_, index) => results[index]!.outcome === "gone").map((note) => note.handle))];
  await remove(env.DB, unregistered);
  for (const handle of unregistered) gone.add(handle);
  const failed = new Map<string, string>();
  notes.forEach((note, index) => {
    const reason = results[index]!.reason;
    if (reason && !failed.has(note.handle)) failed.set(note.handle, reason);
  });
  return json({ gone: [...gone], failed: [...failed].map(([handle, reason]) => ({ handle, reason })) }, 200);
}

export async function route(request: Request, env: Env, options: Options = {}) {
  const url = new URL(request.url);
  const nowS = Math.floor((options.nowMs ?? Date.now()) / 1000);
  const apple = options.apple ?? fetch;

  if (url.pathname === "/send" || url.pathname === "/quiet") {
    if (request.method !== "POST") return fail("Method not allowed.", 405, { Allow: "POST" });
    return sendNotes(request, env, nowS, apple, url.pathname === "/quiet");
  }

  if (url.pathname === "/networks") {
    if (request.method !== "GET") return fail("Method not allowed.", 405, { Allow: "GET" });
    return networks(env);
  }

  const path = url.pathname.match(/^\/handles(?:\/([^/]*))?$/);
  if (!path) return fail("Not found.", 404);
  const handle = path[1];
  if (handle !== undefined && !HANDLE.test(handle)) return fail("Not found.", 404);
  const allow = handle === undefined ? "POST" : "PUT, DELETE";
  if (!allow.split(", ").includes(request.method)) return fail("Method not allowed.", 405, { Allow: allow });

  const address = rateLimitKey(request.headers.get("cf-connecting-ip") ?? "unknown");
  if (!(await env.HANDLES.limit({ key: address })).success) return tooMany();
  return handle === undefined ? register(request, env, address, nowS) : changeHandle(request, env, handle, nowS);
}


async function handleRequest(request: Request, env: Env) {
  try {
    return await route(request, env);
  } catch (error) {
    console.error("request_failed", error instanceof Error ? error.name : "unknown");
    return fail("Something went wrong.", 500);
  }
}

export default {
  async fetch(request: Request, env: Env) {
    return insecure(request) ?? secured(request, await handleRequest(request, env));
  },
  /** Daily: handles unused for 60 days go. */
  async scheduled(controller: ScheduledController, env: Env) {
    await cleanup(env.DB, Math.floor(controller.scheduledTime / 1000));
  },
} satisfies ExportedHandler<Env>;
