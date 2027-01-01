import * as admin from "./admin.ts";
import { adminLink, adminPages } from "./adminpages.ts";
import { adminFidStatement, dailyReadsOn, fatlineAccountOn, formerHosts, hostFor, iphoneApp, oldPasskeysOff, pqRequiredOn, settleAdmin } from "./env.ts";
import { movedAnswer } from "./moved.ts";
import { openAccount, openAccountOptions } from "./accounts.ts";
import * as fatlineAccount from "./fatline-account.ts";
import * as passkeys from "./passkeys.ts";
import * as welcomeBack from "./welcomeback.ts";
import { usernameCheck } from "./usernames.ts";
import type { Context, Env, Viewer } from "./env.ts";
import { base64, errorResponse, HttpError, json, notFound } from "./http.ts";
import { endKey, endSession, join, link, myKeys, session, setPQ, viewer as signedIn } from "./join.ts";
import * as members from "./members.ts";
import { submit } from "./messages.ts";
import { MEDIA_ID, refreshPreviews, serve, setPreviews, upload } from "./media.ts";
import type { Size } from "./media.ts";
import { activity, feed, searchPosts, thread } from "./posts.ts";
import { likers } from "./likers.ts";
import { voters } from "./voters.ts";
import { removePush, setPush, setSeen, testPush } from "./push.ts";
import { hourly } from "./scheduled.ts";
import * as stories from "./stories.ts";
import { ensureSchema, ensureSchemaWith } from "./schema.ts";
import { reportError } from "./errors.ts";
import { readPerf, reportPerf, reportPerfStacks } from "./perf.ts";
import * as lobby from "./lobby.ts";
import * as chats from "./chats.ts";
import { fontResponse, inviteCard } from "./invite.ts";
import { settings, settingValue } from "./store.ts";
import { serveIcon } from "./icon.ts";
import { appSiteAssociation, backPage, browserPage, computerPage, openPage } from "./links.ts";
import { tooOld, turnedAway, turnedAwayAnswer, updateRequired } from "./appversion.ts";
import { onPhone, phonePage, webFile, webInvitePage, webPage, webWorker } from "./web.ts";
import { insecure, secured } from "./transport.ts";
import { withStorageLimit } from "./storage.ts";
import { addressBlock } from "./hosts.ts";
import { countDaily, countRead, DAILY, enforceDaily, FREE_READ } from "./daily.ts";
import type { DailyKind } from "./daily.ts";
import { answered, meter, noTrips } from "./meter.ts";

export { LobbyHub } from "./lobby-hub.ts";
import type { Usage } from "./meter.ts";

type Handler = (context: Context, request: Request, match: string[], viewer: Viewer) => Promise<Response> | Response;

/**
 * An API route, and the rules `api` applies around its handler. Every signed-in route is limited by
 * address before its token is looked up, then by member, and reads by READS too. The rest is declared
 * here, so a route's rules are read in one line and nothing in `api` looks at a path. Nothing here moves
 * the feed version: triggers do, with every change feeds show (migrations.ts).
 */
type Route = {
  method: string;
  path: RegExp;
  handler: Handler;
} & (
  | {
      who: "anyone";
      /**
       * Its limit a minute by address: JOINS for what could be guessed, REQUESTS for what a waiting
       * browser asks every few seconds or what a key signs, or none for what reads nothing.
       */
      limit: "JOINS" | "REQUESTS" | "none";
    }
  | {
      /** A signed-in "member", or the "admin". */
      who: "member" | "admin";
      ahead?: import("./store.ts").ReadAhead;
      /**
       * Gated by Stories or the Lobby, which the admin can turn off: the session's read says which are
       * off, for one more row and no round trip (store.ts, featureOn). A function, for a route only some
       * of whose requests ask.
       */
      features?: true | ((request: Request) => boolean);
      /** A second limit a minute by member: MESSAGES for posting and uploads. */
      limit?: "MESSAGES";
      /**
       * How a member's request counts against the day, when not by default: changes by the rows they
       * write, and reads by the rows they read past FREE_READ. "free" never counts: signing out and
       * leaving, so a stolen device that spent the day's budget can't keep its owner from them. "own" is
       * counted by its handler, as messages are, which lets deletes through.
       */
      daily?: "free" | "own";
    }
);

const HASH = "(0x[0-9a-fA-F]{40})";
const KEY = "(0x[0-9a-fA-F]{64})";
const FID = "(\\d{1,16})";

/** An Activity read that asks for likes on stories or replies to them (posts.ts, activity). */
const asksStories = (request: Request) => /[?&](stories|storyreplies)=1(&|$)/.test(request.url);

const routes: Route[] = [
  // `accounts` and `passkeys` are always true: the apps read them to offer a passkey. Only public welcome pages
  // need settings reads.
  { method: "GET", path: /^\/$/, who: "anyone", limit: "none", handler: async (c, request) => {
    const welcome = c.env.PUBLIC_WELCOME;
    if (welcome === "on" || welcome === "name") await limit(c, c.env.REQUESTS, address(request));
    return json({ fatline: "network", version: 1, accounts: true, passkeys: true,
      ...(welcome === "on" ? await welcomeInfo(c) : welcome === "name" ? { name: await settingValue(c, "name") } : {}),
      ...(pqRequiredOn(c.env) ? { pqRequired: true } : {}),
      ...(fatlineAccountOn(c.env) ? { fatlineAccount: true } : {}),
      ...(oldPasskeysOff(c.env) ? { oldPasskeysOff: true } : {}) });
  } },
  { method: "GET", path: /^\/invites\/([^/]{1,200})$/, who: "anyone", limit: "JOINS", handler: (c, _r, m) => members.invite(c, m[1]!) },
  // Accounts the network keeps, and passkeys, the only ways in.
  // A name's free or taken, for someone holding a good invite; then the account, opened with that invite.
  // Asked with every letter typed, by someone a good invite already answered, so it has the wider limit.
  { method: "GET", path: /^\/usernames\/([^/]{1,200})$/, who: "anyone", limit: "REQUESTS", handler: (c, r, m) => usernameCheck(c, r, m[1]!) },
  { method: "POST", path: /^\/accounts\/options$/, who: "anyone", limit: "JOINS", handler: (c, r) => openAccountOptions(c, r) },
  { method: "POST", path: /^\/accounts$/, who: "anyone", limit: "JOINS", handler: (c, r) => openAccount(c, r) },
  // Passkeys: a member makes one signed in; a new device uses one to be let in, then joins as ever.
  { method: "POST", path: /^\/passkeys\/signin\/options$/, who: "anyone", limit: "REQUESTS", handler: (c, r) => passkeys.useOptions(c, r) },
  { method: "POST", path: /^\/passkeys\/signin$/, who: "anyone", limit: "JOINS", handler: (c, r) => passkeys.useForDevice(c, r) },
  { method: "POST", path: /^\/passkeys\/options$/, who: "member", handler: (c, _r, _m, v) => passkeys.makeOptions(c, v) },
  { method: "POST", path: /^\/passkeys$/, who: "member", handler: (c, r, _m, v) => passkeys.addPasskey(c, v, r) },
  { method: "GET", path: /^\/passkeys$/, who: "member", handler: (c, _r, _m, v) => passkeys.myPasskeys(c, v) },
  { method: "POST", path: /^\/passkeys\/check\/options$/, who: "member", handler: (c, _r, _m, v) => passkeys.checkOptions(c, v) },
  { method: "POST", path: /^\/passkeys\/check$/, who: "member", handler: (c, r, _m, v) => passkeys.checkPasskey(c, v, r) },
  { method: "DELETE", path: /^\/passkeys\/([A-Za-z0-9_-]{1,1400})$/, who: "member", daily: "free", handler: (c, _r, m, v) => passkeys.removePasskey(c, v, m[1]!) },
  // The Fatline passkey, one for every network, which the account service checks (fatline-account.ts).
  { method: "POST", path: /^\/fatline-account\/options$/, who: "anyone", limit: "REQUESTS", handler: (c, r) => fatlineAccount.options(c, r) },
  { method: "POST", path: /^\/fatline-account\/check$/, who: "anyone", limit: "JOINS", handler: (c, r) => fatlineAccount.check(c, r) },
  { method: "POST", path: /^\/fatline-account\/signin$/, who: "anyone", limit: "JOINS", handler: (c, r) => fatlineAccount.signIn(c, r) },
  { method: "POST", path: /^\/fatline-account\/link$/, who: "member", handler: (c, r, _m, v) => fatlineAccount.link(c, v, r) },
  { method: "POST", path: /^\/fatline-account\/link\/options$/, who: "member", handler: (c, _r, _m, v) => fatlineAccount.linkOptions(c, v) },
  { method: "DELETE", path: /^\/fatline-account\/link$/, who: "member", daily: "free", handler: (c, _r, _m, v) => fatlineAccount.unlink(c, v) },
  // A welcome-back link: the admin makes one for a member, and whoever opens it first is let in as them.
  { method: "POST", path: /^\/welcome-back$/, who: "anyone", limit: "JOINS", handler: (c, r) => welcomeBack.open(c, r) },
  { method: "POST", path: new RegExp(`^/admin/members/${FID}/welcome-back$`), who: "admin", handler: (c, r, m, v) => welcomeBack.make(c, v, m[1]!, r) },
  // Both are signed by a key the network must already know, so there's nothing to guess. On JOINS, one person joining took half of what everyone on their Wi-Fi had for the minute.
  { method: "POST", path: /^\/join$/, who: "anyone", limit: "REQUESTS", handler: (c, r) => join(c, r) },
  { method: "POST", path: /^\/session$/, who: "anyone", limit: "REQUESTS", handler: (c, r) => session(c, r) },
  { method: "DELETE", path: /^\/session$/, who: "member", daily: "free", handler: (c, r, _m, v) => endSession(c, r, v) },
  // A browser waiting to be approved asks every few seconds, so it has the wider limit.
  { method: "POST", path: /^\/link$/, who: "anyone", limit: "REQUESTS", handler: (c, r) => link(c, r) },

  { method: "GET", path: /^\/network$/, who: "member", handler: (c, r, _m, v) => members.network(c, v, r) },
  { method: "POST", path: /^\/search$/, who: "member", handler: (c, r, _m, v) => searchPosts(c, v, r) },
  { method: "GET", path: /^\/feed$/, who: "member", ahead: "feed", handler: (c, r, _m, v) => feed(c, v, r) },
  { method: "GET", path: new RegExp(`^/posts/${HASH}$`), who: "member", ahead: "thread", handler: (c, r, m, v) => thread(c, v, m[1]!.toLowerCase(), r) },
  { method: "POST", path: /^\/messages$/, who: "member", limit: "MESSAGES", daily: "own", handler: (c, r, _m, v) => submit(c, v, r) },
  { method: "GET", path: new RegExp(`^/posts/${HASH}/likes$`), who: "member", handler: (c, r, m, v) => likers(c, v, m[1]!.toLowerCase(), r) },
  { method: "GET", path: new RegExp(`^/posts/${HASH}/votes$`), who: "member", handler: (c, r, m, v) => voters(c, v, m[1]!.toLowerCase(), r) },
  { method: "PUT", path: new RegExp(`^/posts/${HASH}/previews$`), who: "member", limit: "MESSAGES", handler: (c, r, m, v) => setPreviews(c, v, m[1]!.toLowerCase(), r) },
  { method: "POST", path: new RegExp(`^/posts/${HASH}/previews/fetch$`), who: "member", limit: "MESSAGES", handler: (c, _r, m, v) => refreshPreviews(c, v, m[1]!.toLowerCase()) },
  { method: "POST", path: /^\/media$/, who: "member", limit: "MESSAGES", handler: (c, r, _m, v) => upload(c, v, r) },
  // Likes on stories and replies to them come with Activity only while stories are on.
  { method: "GET", path: /^\/activity$/, who: "member", ahead: "activity", features: asksStories, handler: (c, r, _m, v) => activity(c, v, r) },
  { method: "GET", path: /^\/stories$/, who: "member", features: true, handler: (c, r, _m, v) => stories.stories(c, v, r) },
  { method: "POST", path: new RegExp(`^/stories/${HASH}/seen$`), who: "member", features: true, handler: (c, _r, m, v) => stories.seen(c, v, m[1]!.toLowerCase()) },
  { method: "GET", path: new RegExp(`^/stories/${HASH}/views$`), who: "member", features: true, handler: (c, _r, m, v) => stories.views(c, v, m[1]!.toLowerCase()) },
  // The Lobby (lobby.ts): read every few seconds while it's open, well under READS' limit. 404 while the Lobby is off (store.ts, lobbyOn).
  { method: "GET", path: /^\/lobby$/, who: "member", features: true, handler: (c, r, _m, v) => lobby.lobby(c, v, r) },
  // Its live room: a WebSocket that says when to read (lobby-hub.ts). Counts as one read when it opens.
  { method: "GET", path: /^\/lobby\/live$/, who: "member", features: true, handler: (c, r, _m, v) => lobby.live(c, v, r) },
  { method: "POST", path: /^\/lobby$/, who: "member", features: true, limit: "MESSAGES", handler: (c, r, _m, v) => lobby.say(c, v, r) },
  // Typing, said every few seconds while someone types: not MESSAGES', which lines and posts share.
  { method: "POST", path: /^\/lobby\/typing$/, who: "member", features: true, handler: (c, _r, _m, v) => lobby.typing(c, v) },
  // Chats (chats.ts), end-to-end encrypted: keys, sealed messages, and a socket that says when to read.
  { method: "PUT", path: /^\/chats\/key$/, who: "member", handler: (c, r, _m, v) => chats.setKey(c, v, r) },
  { method: "GET", path: /^\/chats\/keys$/, who: "member", handler: (c, r) => chats.keys(c, r) },
  { method: "GET", path: /^\/chats\/messages$/, who: "member", handler: (c, r, _m, v) => chats.messages(c, v, r) },
  { method: "POST", path: /^\/chats\/messages$/, who: "member", limit: "MESSAGES", handler: (c, r, _m, v) => chats.send(c, v, r) },
  // Said every few seconds while someone types, as in the Lobby.
  { method: "POST", path: new RegExp(`^/chats/${KEY}/typing$`), who: "member", handler: (c, _r, m, v) => chats.typing(c, v, m[1]!.toLowerCase()) },
  { method: "POST", path: /^\/chats\/files$/, who: "member", limit: "MESSAGES", handler: (c, r, _m, v) => chats.putFile(c, v, r) },
  { method: "GET", path: /^\/chats\/files\/([A-Za-z0-9_-]{22})$/, who: "member", handler: (c, _r, m) => chats.getFile(c, m[1]!) },
  { method: "PUT", path: /^\/chats\/backup$/, who: "member", limit: "MESSAGES", handler: (c, r, _m, v) => chats.putBackup(c, v, r) },
  { method: "GET", path: /^\/chats\/backup$/, who: "member", handler: (c, _r, _m, v) => chats.getBackup(c, v) },
  { method: "DELETE", path: /^\/chats\/backup$/, who: "member", daily: "free", handler: (c, _r, _m, v) => chats.deleteBackup(c, v) },
  { method: "GET", path: /^\/chats\/live$/, who: "member", handler: (c, r, _m, v) => chats.live(c, v, r) },
  { method: "GET", path: new RegExp(`^/members/${FID}/posts$`), who: "member", handler: (c, r, m, v) => members.memberPosts(c, v, m[1]!, r) },
  { method: "GET", path: /^\/members$/, who: "member", ahead: "people", handler: (c, r, _m, v) => members.members(c, v, r) },
  { method: "GET", path: new RegExp(`^/keys/${KEY}$`), who: "member", handler: (c, _r, m) => members.keyApproval(c, m[1]!.toLowerCase()) },
  { method: "PATCH", path: /^\/me$/, who: "member", handler: (c, r, _m, v) => members.updateProfile(c, v, r) },
  { method: "GET", path: /^\/me\/keys$/, who: "member", handler: (c, _r, _m, v) => myKeys(c, v) },
  // Free, like signing out, so a member can always end a browser they don't trust.
  { method: "DELETE", path: new RegExp(`^/me/keys/${KEY}$`), who: "member", daily: "free", handler: (c, _r, m, v) => endKey(c, v, m[1]!.toLowerCase()) },
  // Free, so an existing key can always move onto ML-DSA-65 on a live session.
  { method: "POST", path: /^\/me\/pq$/, who: "member", daily: "free", handler: (c, r, _m, v) => setPQ(c, v, r) },
  { method: "PUT", path: /^\/me\/push$/, who: "member", handler: (c, r, _m, v) => setPush(c, v, r) },
  { method: "PUT", path: /^\/me\/seen$/, who: "member", handler: (c, r, _m, v) => setSeen(c, v, r) },
  { method: "POST", path: /^\/me\/push\/test$/, who: "member", limit: "MESSAGES", handler: (c, _r, _m, v) => testPush(c, v) },
  // Free, like signing out, so a device can always stop hearing from the network.
  { method: "DELETE", path: /^\/me\/push$/, who: "member", daily: "free", handler: (c, _r, _m, v) => removePush(c, v) },
  { method: "PUT", path: new RegExp(`^/mutes/${FID}$`), who: "member", handler: (c, _r, m, v) => members.mute(c, v, m[1]!) },
  { method: "DELETE", path: new RegExp(`^/mutes/${FID}$`), who: "member", handler: (c, _r, m, v) => members.unmute(c, v, m[1]!) },
  { method: "POST", path: /^\/reports$/, who: "member", handler: (c, r, _m, v) => members.report(c, v, r) },
  // An error the app showed, for the admin (errors.ts). Limited like posting, since an app could loop on one.
  { method: "POST", path: /^\/errors$/, who: "member", limit: "MESSAGES", handler: (c, r, _m, v) => reportError(c, v, r) },
  // Anonymous client speed telemetry (perf.ts).
  { method: "POST", path: /^\/perf$/, who: "member", limit: "MESSAGES", handler: (c, r, _m, v) => reportPerf(c, v, r) },
  { method: "POST", path: /^\/perf\/stacks$/, who: "member", limit: "MESSAGES", handler: (c, r, _m, v) => reportPerfStacks(c, v, r) },
  { method: "POST", path: /^\/leave$/, who: "member", daily: "free", handler: (c, _r, _m, v) => members.leave(c, v) },

  { method: "POST", path: new RegExp(`^/admin/members/${FID}/remove$`), who: "admin", handler: (c, _r, m, v) => admin.remove(c, v, m[1]!) },
  { method: "POST", path: new RegExp(`^/admin/members/${FID}/sign-out$`), who: "admin", handler: (c, _r, m, v) => admin.signOut(c, v, m[1]!) },
  { method: "POST", path: new RegExp(`^/admin/posts/${HASH}/delete$`), who: "admin", handler: (c, _r, m, v) => admin.deletePost(c, v, m[1]!) },
  { method: "GET", path: /^\/admin\/blocks$/, who: "admin", handler: (c) => admin.blocks(c) },
  { method: "DELETE", path: new RegExp(`^/admin/blocks/${FID}$`), who: "admin", handler: (c, _r, m, v) => admin.unblock(c, v, m[1]!) },
  { method: "GET", path: /^\/admin\/invites$/, who: "admin", handler: (c) => admin.invites(c) },
  { method: "POST", path: /^\/admin\/invites$/, who: "admin", handler: (c, r, _m, v) => admin.createInvite(c, v, r) },
  { method: "DELETE", path: /^\/admin\/invites\/([A-Za-z0-9\-._~]{1,128})$/, who: "admin", handler: (c, _r, m, v) => admin.revokeInvite(c, v, m[1]!) },
  { method: "GET", path: /^\/admin\/settings$/, who: "admin", handler: (c) => admin.getSettings(c) },
  { method: "PATCH", path: /^\/admin\/settings$/, who: "admin", handler: (c, r, _m, v) => admin.updateSettings(c, v, r) },
  { method: "GET", path: /^\/admin\/reports$/, who: "admin", handler: (c) => admin.reports(c) },
  { method: "POST", path: /^\/admin\/reports\/(\d{1,16})\/resolve$/, who: "admin", handler: (c, _r, m, v) => admin.resolveReport(c, v, m[1]!) },
  { method: "GET", path: /^\/admin\/log$/, who: "admin", handler: (c) => admin.log(c) },
  { method: "POST", path: /^\/admin-link$/, who: "admin", handler: (c, _r, _m, v) => adminLink(c, v) },
];

/**
 * Counts a request against a limit a minute. Keyed by host too: every Worker on a Cloudflare account
 * whose limit has the same namespace_id shares its counts, so two networks from one wrangler.jsonc stay apart.
 */
async function limit(context: Context, binding: RateLimit | undefined, key: string) {
  if (binding && !(await binding.limit({ key: `${context.host} ${key}` })).success) throw new HttpError(429, "Too many requests. Try again in a minute.");
}

/** The address a request came from, as Cloudflare saw it. IPv6 counts by /64, the block one connection usually has. */
const address = (request: Request) => `ip:${addressBlock(request.headers.get("cf-connecting-ip") ?? "local")}`;

/** The route for a request, and what its path matched. */
function find(method: string, path: string): { route: Route; match: string[] } {
  let known = false;
  for (const route of routes) {
    const match = route.path.exec(path);
    if (!match) continue;
    if (route.method === method) return { route, match };
    known = true;
  }
  throw known ? new HttpError(405, "That route doesn't take that method.") : notFound();
}

const NOBODY: Viewer = { fid: 0, role: "member", networkKey: "", browser: false };

/** Who's asking, once the route's limits a minute let them through, with today's `daily` count if asked. */
async function admit(context: Context, request: Request, route: Route, daily?: DailyKind): Promise<Viewer> {
  if (route.who === "anyone") {
    if (route.limit !== "none") await limit(context, context.env[route.limit], address(request));
    return NOBODY;
  }
  // Per address before the token is looked up, so made-up tokens can't each cost a database read without end.
  await limit(context, context.env.REQUESTS, address(request));
  const features = typeof route.features === "function" ? route.features(request) : route.features === true;
  const viewer = await signedIn(context, request, daily, route.ahead, features);
  await limit(context, context.env.REQUESTS, `fid:${viewer.fid}`);
  // Reads count for the day only past FREE_READ, so they have their own limit a minute too.
  if (request.method === "GET") await limit(context, context.env.READS, `fid:${viewer.fid}`);
  if (route.limit) await limit(context, context.env[route.limit], `fid:${viewer.fid}`);
  if (route.who === "admin") admin.requireAdmin(viewer);
  return viewer;
}

const OVER = {
  writes: "That's a lot of changes for one day. Try again tomorrow.",
  reads: "That's a lot of reading for one day. Try again tomorrow.",
};

/** The daily count a request adds to here, or null when it doesn't or its handler counts. */
function budget(route: Route, method: string): keyof typeof OVER | null {
  if (route.who !== "member" || route.daily) return null;
  return method === "GET" ? "reads" : "writes";
}

// No R2 probe before setup. A missing icon must stay unset so the first deploy can install it.
async function welcomeInfo(context: Context) {
  const { name, retention } = await settings(context);
  const version = await settingValue(context, "icon_v");
  const dark = await settingValue(context, "icon_dark_v");
  const icon = version && version !== "none" ? `/icon?v=${encodeURIComponent(version)}` : null;
  return { name, retention, icon, iconDark: icon && dark && dark !== "none" ? `/icon-dark?v=${encodeURIComponent(dark)}` : null };
}

async function api(context: Context, request: Request, path: string): Promise<Response> {
  // An app every network turns away (appversion.ts, `turnedAway`) is asked to update before anything
  // else, but naming the network takes a read, so the address limit comes first.
  const away = turnedAway(request);
  if (away) {
    await limit(context, context.env.REQUESTS, address(request));
    throw await turnedAwayAnswer(context, away);
  }
  if (tooOld(context.env, request)) {
    await limit(context, context.env.REQUESTS, address(request));
    throw await updateRequired(context);
  }
  const { route, match } = find(request.method, path);
  // A member's work runs on a metered database, so one member can't spend the database's daily rows.
  const counts = budget(route, request.method);
  // A network with DAILY_READS=off never refuses a read, and still counts them.
  const checks = counts === "writes" || (counts === "reads" && dailyReadsOn(context.env)) ? counts : undefined;
  const viewer = await admit(context, request, route, checks);
  if (checks) enforceDaily(viewer.daily, checks, OVER[checks]);
  const usage = { read: 0, written: 0 };
  const work = route.who === "member" ? { ...context, db: meter(context.db, usage), usage } : context;
  const response = await route.handler(work, request, match, viewer);
  if (counts === "writes" && response.ok) await countDaily(context, viewer.fid, "writes", usage.written).run();
  if (counts === "reads" && usage.read > FREE_READ) {
    // Counted after answering: requests sent together each read the count before any adds to it anyway
    // (daily.ts), and counting first would make the reader wait a round trip to D1.
    answered(context.db);
    const counting = countRead(context, viewer.fid, usage.read);
    // Cost tests wait for it, so their rows written come out the same each run; it's not a wait (meter.ts).
    if (context.env.COST_HEADERS === "1") await counting;
    else context.waitUntil(counting);
  }
  return response;
}

/**
 * The schema at its latest and the admin known. A new isolate checks both in one round trip; after that,
 * neither reads anything (`ensureSchema`, `settleAdmin`).
 */
async function readyDatabase(context: Context) {
  await settleAdmin(context, await ensureSchemaWith<{ value: string }>(context.env.DB, adminFidStatement(context.env.DB)));
}

function contextFor(env: Env, host: string, now: number, waitUntil: (work: Promise<unknown>) => void): Context {
  return { env, db: env.DB, host, formerHosts: formerHosts(env), now, adminFid: null, waitUntil };
}

export default {
  async fetch(request: Request, bare: Env, ctx: ExecutionContext): Promise<Response> {
    const env = withStorageLimit(bare);
    const started = Date.now();
    return insecure(request) ?? secured(request, await measured(request, env, ctx), Date.now() - started);
  },

  async scheduled(controller: ScheduledController, bare: Env, ctx: ExecutionContext): Promise<void> {
    const env = withStorageLimit(bare);
    await ensureSchema(env.DB);
    const host = env.NETWORK_HOST?.trim().toLowerCase() || "";
    const context = contextFor(env, host, Math.floor(controller.scheduledTime / 1000), (work) => ctx.waitUntil(work));
    await settleAdmin(context);
    await hourly(context);
  },
} satisfies ExportedHandler<Env>;

/**
 * The answer, and for local cost tests (COST_HEADERS on localhost) what it cost in D1 rows, round trips,
 * and which statements it ran, so tests can hold each route to a budget and check every statement's query plan.
 */
async function measured(request: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
  if (env.COST_HEADERS !== "1") return answer(request, env, ctx);
  const url = new URL(request.url);
  if (!/^(localhost|127\.0\.0\.1)$/.test(url.hostname)) return answer(request, env, ctx);
  // Migrations first, unmeasured: they aren't the route's, and their statements would overflow a header.
  await ensureSchema(env.DB);
  const cost: Usage = { read: 0, written: 0, sql: new Set(), trips: noTrips() };
  const metered: Env = { ...env, DB: meter(env.DB, cost) };
  let response: Response;
  // The apps' speed samples, as perf.test.ts reads them (perf.ts, readPerf).
  if (url.pathname === "/__test/perf") {
    const days = url.searchParams.get("days");
    const context = contextFor(env, env.NETWORK_HOST?.trim().toLowerCase() || "", Math.floor(Date.now() / 1000), (work) => ctx.waitUntil(work));
    return json(await readPerf(context, days === null ? undefined : Number(days)));
  }
  if (url.pathname === "/__test/hourly" && request.method === "POST") {
    const at = Number(url.searchParams.get("at")) || Math.floor(Date.now() / 1000);
    const context = contextFor(metered, metered.NETWORK_HOST?.trim().toLowerCase() || "", at, (work) => ctx.waitUntil(work));
    await settleAdmin(context);
    await hourly(context);
    response = new Response(null, { status: 204 });
  } else if (url.pathname === "/__test/daily" && request.method === "POST") {
    // Spends a member's day but `left` at once, so a test reaches a daily limit without a million reads.
    const kind = url.searchParams.get("kind") ?? "";
    if (!Object.hasOwn(DAILY, kind)) return new Response(null, { status: 400 });
    const context = contextFor(metered, metered.NETWORK_HOST?.trim().toLowerCase() || "", Math.floor(Date.now() / 1000), (work) => ctx.waitUntil(work));
    await countDaily(context, Number(url.searchParams.get("fid")), kind as keyof typeof DAILY,
      DAILY[kind as keyof typeof DAILY] - Number(url.searchParams.get("left"))).run();
    response = new Response(null, { status: 204 });
  } else {
    response = await answer(request, metered, ctx);
  }
  const answered = new Response(response.body, response);
  answered.headers.set("x-rows-read", String(cost.read));
  answered.headers.set("x-rows-written", String(cost.written));
  answered.headers.set("x-d1-trips", String(cost.trips!.calls));
  answered.headers.set("x-d1-waits", String(cost.trips!.waits));
  answered.headers.set("x-sql", base64(new TextEncoder().encode(JSON.stringify([...cost.sql!]))));
  return answered;
}

/**
 * Everything the Worker answers, in order, each with the limit a minute by address that comes before
 * anything is read. The API's routes have their own. A handler that gives null leaves the request to
 * the ones after it.
 */
interface Surface {
  path: RegExp;
  methods?: string[];
  limit: "REQUESTS" | "PICTURES" | "JOINS" | "none";
  /** It reads the database, so the schema must be ready. */
  database: boolean;
  handler: (context: Context, request: Request, match: string[]) => Promise<Response | null> | Response | null;
}

/** The web app's own pages, besides a post's and an invite's links. One document answers them all. */
const WEB_PAGE = /^\/(?:|(?:saved|search)(?:\/p\/0x[0-9a-fA-F]{40})?|activity(?:\/p\/0x[0-9a-fA-F]{40})?|members(?:\/\d{1,16})?|chats(?:\/0x[0-9a-fA-F]{64})?|settings(?:\/(?:browsers|passkeys|profile|sign-out|leave))?)$/;

const surfaces: Surface[] = [
  { path: /^\/api\/v1(\/.*)?$/, limit: "none", database: true, handler: (c, r, m) => api(c, r, m[1] || "/") },
  // The web app: the pages on a computer, a pointer to the
  // iPhone app on a phone. Each reads nothing, and gives null anywhere else, which ends in a 404.
  { path: WEB_PAGE, methods: ["GET", "HEAD"], limit: "none", database: false, handler: async (c, r) => (await webPage(c, r, c.env.PUBLIC_WELCOME === "on" && new URL(r.url).pathname === "/")) ?? phonePage(c, r) },
  { path: /^\/app\/[A-Za-z0-9._-]+$/, methods: ["GET", "HEAD"], limit: "none", database: false, handler: (c, r, m) => webFile(c, r, m[0]!) },
  { path: /^\/sw\.js$/, methods: ["GET", "HEAD"], limit: "none", database: false, handler: (c, r) => webWorker(c, r) },
  // A post's link opens in the web app on a computer; a phone falls through to openPage below.
  { path: /^\/p\/0x[0-9a-fA-F]{40}$/, methods: ["GET", "HEAD"], limit: "none", database: false, handler: (c, r) => webPage(c, r) },
  // An invite's link opens the web join on phones and computers alike. A live code's page names the network for
  // link previews, which reads the invite and the settings.
  {
    path: /^\/i\/([^/]{1,200})$/, methods: ["GET", "HEAD"], limit: "REQUESTS", database: true,
    handler: (c, r, m) => webInvitePage(c, r, m[1]!),
  },
  // App-initiated passkey sign-in for self-hosted networks (ASWebAuthenticationSession).
  { path: /^\/app-signin$/, methods: ["GET", "HEAD"], limit: "none", database: false, handler: (c, r) => webPage(c, r, true) },
  // The pages look up a cookie or a one-time link on every request.
  { path: /^\/admin(\/.*)?$/, limit: "REQUESTS", database: true, handler: (c, r, m) => adminPages(c, r, m[0]!) },
  // Anyone with a link can load it, and each load reads D1 and R2.
  {
    path: /^\/media\/([^/]+)\/(display|thumb|original|poster|loop)$/, methods: ["GET", "HEAD"], limit: "PICTURES", database: true,
    handler: (c, r, m) => (MEDIA_ID.test(m[1]!) ? serve(c, r, m[1]!, m[2] as Size) : null),
  },
  { path: /^\/i\/([^/]{1,200})\/card\.png$/, methods: ["GET", "HEAD"], limit: "PICTURES", database: true, handler: (c, r, m) => inviteCard(c, r, m[1]!) },
  { path: /^\/icon$/, methods: ["GET", "HEAD"], limit: "PICTURES", database: false, handler: (c, r) => serveIcon(c.env, r) },
  { path: /^\/icon-dark$/, methods: ["GET", "HEAD"], limit: "PICTURES", database: false, handler: (c, r) => serveIcon(c.env, r, "dark") },
  // The web app's fonts, which read nothing.
  { path: /^\/i\/fonts\/([^/]+)$/, methods: ["GET", "HEAD"], limit: "none", database: false, handler: (_c, _r, m) => fontResponse(m[1]!) },
  { path: /^\/p\/(0x[0-9a-fA-F]{40})$/, methods: ["GET"], limit: "none", database: false, handler: (c, r, m) =>
    onPhone(r) && !iphoneApp(c.env) ? computerPage("This post is in a private Fatline network. Open the link in a computer's browser.") : openPage(c.host, m[1]!.toLowerCase()) },
  // A welcome-back link, whose code rides after the #. Reads nothing.
  { path: /^\/b$/, methods: ["GET"], limit: "none", database: false, handler: (c, r) =>
    // Before the link is spent, on a phone with no way in.
    onPhone(r) && !iphoneApp(c.env) ? computerPage("This link signs you back in to a private Fatline network. Open it in a computer's browser.") : backPage(c.host) },
  // Where that page sends the code on, still after the #, to the web app: on a phone too, for one
  // without Fatline. Reads nothing.
  { path: /^\/welcome-back$/, methods: ["GET", "HEAD"], limit: "none", database: false, handler: (c, r) => webPage(c, r, true) },
  // A browser's sign-in link, where no app opened it. Reads nothing.
  {
    path: new RegExp(`^/w/${KEY}$`), methods: ["GET"], limit: "none", database: false,
    handler: (c, r, m) => browserPage(c.host, m[1]!.toLowerCase(), new URL(r.url).searchParams),
  },
  // Apple's CDN fetches it with no cookies, and it reads nothing. A 404 without APPLE_APP_ID.
  {
    path: /^\/\.well-known\/apple-app-site-association$/, methods: ["GET", "HEAD"], limit: "none", database: false,
    handler: (c) => appSiteAssociation(c.env),
  },
];

async function answer(request: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
  // An address the network had before it moved answers only with where it went, and reads nothing.
  const moved = movedAnswer(env, request);
  if (moved) return moved;
  const pathname = new URL(request.url).pathname;
  const context = contextFor(env, hostFor(env, request), Math.floor(Date.now() / 1000), (work) => ctx.waitUntil(work));
  try {
    for (const surface of surfaces) {
      const match = surface.path.exec(pathname);
      if (!match || (surface.methods && !surface.methods.includes(request.method))) continue;
      if (surface.limit !== "none") await limit(context, env[surface.limit], address(request));
      if (surface.database) await readyDatabase(context);
      const response = await surface.handler(context, request, match);
      if (response) return response;
    }
    // Includes /m/{id}, the address an image has inside a signed message, which serves nothing.
    throw notFound();
  } catch (error) {
    if (error instanceof HttpError) return errorResponse(error);
    console.error(error);
    return json({ message: "Something went wrong on the server." }, 500);
  }
}
