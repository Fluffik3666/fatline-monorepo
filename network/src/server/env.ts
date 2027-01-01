import { INVITE_CODE, networkHost } from "../protocol/approvals.ts";
import { timingSafeEqual } from "./media.ts";
import type { LobbyHub } from "./lobby-hub.ts";
import type { AccountNetworks } from "./fatline-account.ts";

export interface Env {
  DB: D1Database;
  /**
   * A one-time code, 8 to 128 characters, that makes whoever opens an account with it first the admin
   * (`settings.admin_fid`), on a network nobody runs yet. Set it as a secret. After that, it lets nobody in.
   */
  ADMIN_CODE?: string;
  /** The host signatures name. Set it when the network has more than one address, such as a custom domain. */
  NETWORK_HOST?: string;
  /**
   * Addresses this network had before NETWORK_HOST, separated by commas, for a network that moved
   * (moved.ts). Each stays attached to the Worker: a browser there is sent to the same page on
   * NETWORK_HOST, an app is told where the network went, and links to posts written with the old
   * address still show as quotes. A join or a sign-in must still name NETWORK_HOST. Needs NETWORK_HOST.
   */
  FORMER_HOSTS?: string;
  REQUESTS?: RateLimit;
  MESSAGES?: RateLimit;
  JOINS?: RateLimit;
  /** Image links and the network's picture, by address. */
  PICTURES?: RateLimit;
  /** A member's reads, by FID. */
  READS?: RateLimit;
  /** Uploaded images and the sizes made from them. */
  MEDIA?: R2Bucket;
  /**
   * The most the bucket may hold, in GB (a billion bytes), such as "10" for R2's free allowance: an upload
   * that would pass it is refused (storage.ts). Nothing, or anything else, is no limit. Count from an empty
   * bucket: what was there before the limit was set isn't counted.
   */
  STORAGE_LIMIT_GB?: string;
  /** Cloudflare's Images binding, which makes the smaller sizes. Without it, each size is the original. */
  IMAGES?: ImagesBinding;
  LOOP_ENCODER?: MediaBinding;
  /**
   * Where this network's members get an iPhone app that opens it, an https address. Its pages offer the app
   * there. Without it they never mention an app, and a phone is told to use a computer.
   */
  IPHONE_DOWNLOAD_URL?: string;
  /** Signs image links. Without it, the network makes one and keeps it in its settings. */
  MEDIA_SECRET?: string;
  /**
   * App IDs, such as `ABCDE12345.com.example.fatline`, separated by commas, which may open this network's
   * post links themselves. With one, the network serves Apple's association file. Without it, links open the page.
   */
  APPLE_APP_ID?: string;
  /**
   * The relays this network sends notifications through, separated by commas. A device naming any
   * other is refused, so nobody can point the server at an address of their choosing. Without it,
   * or with `none`, the network sends no notifications.
   */
  PUSH_RELAYS?: string;
  /** The Lobby's live room (lobby-hub.ts). Without it, apps read the Lobby every few seconds instead. */
  LOBBY_HUB?: DurableObjectNamespace<LobbyHub>;
  /**
   * `off` drops the daily limit on a member's reads (daily.ts), for a network on Cloudflare's Workers Paid
   * plan, where D1 has no daily allowance to run out: reads then have only their limit a minute. Anything
   * else, or nothing, keeps it, since on the free plan one member could otherwise spend the account's
   * reads for the day and stop every network on it.
   */
  DAILY_READS?: string;
  /** Public sign-in details: "name" for just the configured name, "on" for name, icon and retention. */
  PUBLIC_WELCOME?: string;
  /** The web app's built files (network/web, wrangler.jsonc's `assets`). Missing only on a local run before `npm run build:web`. */
  ASSETS?: Fetcher;
  /**
   * `on` keeps the speed timings, crash reports and errors that members of this network choose to send from the
   * iPhone app (docs/NETWORK.md, Diagnostics). Anything else, or nothing: the app doesn't offer it here, and
   * whatever arrives is dropped.
   */
  DIAGNOSTICS?: string;
  /**
   * `on` requires ML-DSA-65 signatures alongside Ed25519 on every way in (accounts, welcome-back,
   * passkey sign-in, join, session), and asks native apps without `pq` in `Fatline-Features` to update
   * (426). Anything else, or nothing, accepts Ed25519 alone.
   */
  PQ_REQUIRED?: string;
  /**
   * The Fatline account service, for networks on fatline.tech: one passkey for every network
   * (fatline-account.ts). The binding itself says which network is asking. Without it, the network keeps
   * its own passkeys and nothing else.
   */
  ACCOUNT?: AccountNetworks;
  /** `on` lets people join and sign in with their Fatline passkey. Needs ACCOUNT. Anything else, or nothing: the routes answer 404. */
  FATLINE_ACCOUNT?: string;
  /** `off` ends this network's own passkeys, once everyone has a Fatline one. Read only while FATLINE_ACCOUNT is on. */
  OLD_PASSKEYS?: string;
  /** `on` has the apps ask a member with no Fatline passkey to set one up before anything else. Read only while FATLINE_ACCOUNT is on. */
  SET_UP_REQUIRED?: string;
  /** The oldest iPhone build this network answers, such as "77". An older one is asked to update. Nothing, or anything else, answers every build. */
  MIN_IPHONE_BUILD?: string;
  /** `on` lets the app open this network's invite links itself (links.ts). Older builds can't finish one, so it's off until members have updated. */
  INVITES_OPEN_APP?: string;
  /**
   * Local tests only, and only on this computer: "1" puts each answer's D1 rows, round trips, and statements
   * in x-rows-read, x-rows-written, x-d1-trips, x-d1-waits, and x-sql (meter.ts), runs the hourly job at POST /__test/hourly?at=, and spends
   * a member's day but what's left at POST /__test/daily?fid=&kind=&left=.
   */
  COST_HEADERS?: string;
  /** Local tests only: redirects server link-preview fetches to a local stand-in so tests never reach the internet. */
  TEST_FETCH_ORIGIN?: string;
}

/** What every handler gets. */
export interface Context {
  env: Env;
  db: D1Database;
  /** The host signed text must name, as in docs/NETWORK.md. */
  host: string;
  /** FORMER_HOSTS: addresses the network had before `host`. Only links to posts are read with them. */
  formerHosts: string[];
  now: number;
  /** Who runs this network (`settings.admin_fid`), once `settleAdmin` has read it. */
  adminFid: number | null;
  /** Keeps work going after the answer is sent, like sending a notification. */
  waitUntil: (work: Promise<unknown>) => void;
  /** The rows this request's database work has read and written so far, when it's being charged for them. */
  usage?: import("./meter.ts").Usage;
  sessionVersion?: import("./store.ts").SessionVersion;
  /**
   * Which of Stories and the Lobby the admin turned off (`features_off` in settings), read with the
   * session (join.ts, `viewer`) on the routes they gate, so those cost no round trip of their own: a
   * comma-separated list, "" for none, or undefined when nothing has read it (store.ts, `featureOn`).
   */
  featuresOff?: string;
}

export interface Viewer {
  fid: number;
  /** What this session may do: a browser's is a member's, whoever the person is. */
  role: "admin" | "member";
  networkKey: string;
  /** The session's key was approved with a name: a browser, not an app. */
  browser: boolean;
  /** Today's count of the kind the request's daily limit checks, read with the session (`viewer`). */
  daily?: number;
}

/** What an app says it can show, in `Fatline-Features`: a comma-separated list, any case. */
export function features(request: Request): Set<string> {
  return new Set((request.headers.get("fatline-features") ?? "").split(",").map((item) => item.trim().toLowerCase()).filter(Boolean));
}

/**
 * A member's role, from `settings.admin_fid` (settleAdmin): the account that claimed the network with
 * ADMIN_CODE. The role stored with a member is only what it was when they joined.
 */
export function roleOf(context: Context, fid: number): Viewer["role"] {
  return fid === context.adminFid ? "admin" : "member";
}

/** Whether members' reads count against a daily limit: all but a network that sets DAILY_READS=off. */
export function dailyReadsOn(env: Env): boolean {
  return env.DAILY_READS?.trim().toLowerCase() !== "off";
}

/** Whether this network keeps what its members choose to send for improving the app (DIAGNOSTICS=on). */
export function diagnosticsOn(env: Env): boolean {
  return env.DIAGNOSTICS === "on";
}

/** Whether every way in requires ML-DSA-65 signatures alongside Ed25519 (PQ_REQUIRED=on). */
export function pqRequiredOn(env: Env): boolean {
  return env.PQ_REQUIRED === "on";
}

/** Whether people can join and sign in here with their Fatline passkey (FATLINE_ACCOUNT=on, with the binding). */
export function fatlineAccountOn(env: Env): boolean {
  return env.ACCOUNT !== undefined && env.FATLINE_ACCOUNT === "on";
}

/** Whether this network's own passkeys are over (OLD_PASSKEYS=off), which only a network with Fatline accounts can say. */
export function oldPasskeysOff(env: Env): boolean {
  return fatlineAccountOn(env) && env.OLD_PASSKEYS === "off";
}

/** Whether a member with no Fatline passkey must set one up (SET_UP_REQUIRED=on), which only a network with Fatline accounts can say. */
export function setUpRequiredOn(env: Env): boolean {
  return fatlineAccountOn(env) && env.SET_UP_REQUIRED === "on";
}

/**
 * Who runs this network, `settings.admin_fid`, as this isolate last read it: undefined before the first
 * read. A claim is never undone, so once there is one, it's read once per isolate.
 */
let claimed: number | null | undefined;

/** Test-only reset for the warm Miniflare pool; never imported by index.ts (tree-shaken in production). */
export function resetClaimedForTests() {
  claimed = undefined;
}

/** `settings.admin_fid`, the row `settleAdmin` reads. */
export const adminFidStatement = (db: D1Database) => db.prepare("SELECT value FROM settings WHERE key = 'admin_fid'");

/**
 * Fills in `context.adminFid` from `settings.admin_fid`: the claim ADMIN_CODE made. Until there's one, each request reads one row while
 * ADMIN_CODE is set, so a claim counts everywhere at once. Needs the schema ready.
 */
export async function settleAdmin(context: Context, read: { value: string }[] | null = null): Promise<void> {
  if (context.adminFid !== null) return;
  if (claimed === undefined || (claimed === null && adminCode(context.env))) {
    // `read` is the row, when a new isolate's schema check just read it beside its own (`readyDatabase`).
    const row = read ? read[0] : await adminFidStatement(context.env.DB).first<{ value: string }>();
    const value = Number(row?.value ?? "");
    claimed = Number.isSafeInteger(value) && value > 0 ? value : null;
  }
  context.adminFid = claimed;
}

/** ADMIN_CODE, when it's one an invite could be: 8 to 128 of the characters codes use. */
function adminCode(env: Env): string | null {
  const code = env.ADMIN_CODE?.trim() ?? "";
  return code.length >= 8 && INVITE_CODE.test(code) ? code : null;
}

/** Whether `code` is this network's admin code, and nobody has claimed the network with it yet. */
export function isAdminCode(context: Context, code: string): boolean {
  const expected = adminCode(context.env);
  return context.adminFid === null && expected !== null && timingSafeEqual(code, expected);
}

export function hostFor(env: Env, request: Request): string {
  return (env.NETWORK_HOST?.trim() || new URL(request.url).host).toLowerCase();
}

/**
 * FORMER_HOSTS as hosts, lowercase, once each. Empty without NETWORK_HOST, since a network that takes
 * its name from each request has no one address to have moved to. Anything that isn't a host, and
 * NETWORK_HOST itself, is left out.
 */
export function formerHosts(env: Env): string[] {
  const current = networkHost(env.NETWORK_HOST ?? "");
  if (!current) return [];
  const hosts = (env.FORMER_HOSTS ?? "").split(",").map((item) => (item.trim() ? networkHost(item) : null));
  return [...new Set(hosts.filter((host): host is string => host !== null && host !== current))];
}

/** Every address a link to one of this network's posts may have: its own, then the ones it had before. */
export const postLinkHosts = (context: Context): string[] => [context.host, ...context.formerHosts];

/** IPHONE_DOWNLOAD_URL, or null without one or for anything that isn't an https address. */
export function iphoneApp(env: Env): string | null {
  const url = env.IPHONE_DOWNLOAD_URL?.trim() ?? "";
  return /^https:\/\/[^\s"'<>]+$/.test(url) ? url : null;
}
