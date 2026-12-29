import { roleOf } from "./env.ts";
import type { Context } from "./env.ts";
import { displayUsername } from "./identity.ts";
import { LINK_BUCKET_SECONDS } from "./media.ts";
import type { MediaLinks } from "./media.ts";
import { sha256Hex } from "./http.ts";

export { LINK_BUCKET_SECONDS } from "./media.ts";

/** Small reads and writes most handlers share. */

export type Retention = "14 days" | "30 days" | "forever";

/** How long each retention keeps a post, in seconds. */
export const KEEPS: Record<Retention, number | null> = { forever: null, "30 days": 30 * 86400, "14 days": 14 * 86400 };

/** What a screenshot of the network shows in its apps: everything, posts without names and pictures, or no posts. */
export type Screenshots = "allowed" | "names" | "posts";
export const SCREENSHOTS = ["allowed", "names", "posts"] as const;

export interface Settings {
  name: string;
  retention: Retention;
  /** Posts that say @feedback are copied for the admin (feedback.ts). Off unless the admin turns it on. */
  feedback: boolean;
  /** Allowed unless the admin chooses otherwise. Apps hide what this says from screenshots and recordings. */
  screenshots: Screenshots;
  /** Stories and the Lobby, as the admin set them on the admin pages: on unless turned off. */
  stories: boolean;
  lobby: boolean;
}

/**
 * Which of Stories and the Lobby the admin turned off, kept in one setting, `features_off`, as a list
 * such as "stories,lobby", so the routes they gate check it with one lookup by key: with the session
 * (join.ts, `viewer`), or alone (`featureOn`). No row is every feature on.
 */
export const FEATURES = ["stories", "lobby"] as const;
export type Feature = (typeof FEATURES)[number];
export const FEATURES_OFF_KEY = "features_off";

/** The column `viewer` reads with the session for the routes Stories and the Lobby gate. */
export const FEATURES_OFF_SQL = `(SELECT value FROM settings WHERE key = '${FEATURES_OFF_KEY}')`;

const offList = (value: string | null | undefined) => (value ?? "").split(",");

const settingsMapCache = new WeakMap<Context, Promise<Map<string, string>>>();
const settingsCache = new WeakMap<Context, Promise<Settings>>();
const usernamesCache = new WeakMap<Context, Promise<Map<number, string>>>();
const mutesCache = new WeakMap<Context, Map<number, string>>();

function parseSettings(context: Context, values: Map<string, string>): Settings {
  const retention = values.get("retention");
  return {
    name: values.get("name") || context.host,
    retention: retention === "14 days" || retention === "30 days" ? retention : "forever",
    feedback: values.get("feedback") === "on",
    screenshots: SCREENSHOTS.find((choice) => choice === values.get("screenshots")) ?? "allowed",
    stories: !offList(values.get(FEATURES_OFF_KEY)).includes("stories"),
    lobby: !offList(values.get(FEATURES_OFF_KEY)).includes("lobby"),
  };
}

function settingsMap(context: Context): Promise<Map<string, string>> {
  let cached = settingsMapCache.get(context);
  if (!cached) {
    cached = context.db.prepare("SELECT key, value FROM settings").all<{ key: string; value: string }>()
      .then((rows) => new Map(rows.results.map((row) => [row.key, row.value])))
      .catch((error) => {
        settingsMapCache.delete(context);
        throw error;
      });
    settingsMapCache.set(context, cached);
  }
  return cached;
}

/** Primes the per-request settings map when a handler already fetched `SELECT key, value FROM settings` in a batch. */
export function primeSettings(context: Context, rows: readonly { key: string; value: string }[]) {
  const values = new Map(rows.map((row) => [row.key, row.value]));
  settingsMapCache.set(context, Promise.resolve(values));
  settingsCache.set(context, Promise.resolve(parseSettings(context, values)));
}

/** Reads a single raw value from `settings`, sharing the per-request `SELECT key, value FROM settings` read. */
export async function settingValue(context: Context, key: string): Promise<string | undefined> {
  return (await settingsMap(context)).get(key);
}

export function invalidateSettings(context: Context) {
  settingsMapCache.delete(context);
  settingsCache.delete(context);
  context.featuresOff = undefined;
}

/**
 * Whether Stories or the Lobby is on: the admin hasn't turned it off. Costs no read of its own on a request that already has the settings, or the session's
 * word on them (`featuresOff`, for the routes they gate); anything else looks up `features_off` once.
 */
async function featureOn(context: Context, feature: Feature): Promise<boolean> {
  const loaded = settingsCache.get(context);
  if (loaded) return (await loaded)[feature];
  if (context.featuresOff === undefined) {
    context.featuresOff = (await context.db.prepare(`SELECT ${FEATURES_OFF_SQL} AS off`).first<{ off: string | null }>())?.off ?? "";
  }
  return !offList(context.featuresOff).includes(feature);
}

/** `features_off` for these choices: what's off, in FEATURES' order. */
export const featuresOff = (on: Record<Feature, boolean>) => FEATURES.filter((feature) => !on[feature]).join(",");

/** Whether this network takes stories now (docs/NETWORK.md, Stories). */
export const storiesOn = (context: Context) => featureOn(context, "stories");

/** Whether this network has the Lobby now (docs/NETWORK.md, Lobby). */
export const lobbyOn = (context: Context) => featureOn(context, "lobby");

export function invalidateUsernames(context: Context) {
  usernamesCache.delete(context);
}

export function settings(context: Context): Promise<Settings> {
  let cached = settingsCache.get(context);
  if (!cached) {
    cached = settingsMap(context)
      .then((values) => parseSettings(context, values))
      .catch((error) => {
        settingsCache.delete(context);
        throw error;
      });
    settingsCache.set(context, cached);
  }
  return cached;
}

export function setSetting(context: Context, key: string, value: string) {
  invalidateSettings(context);
  return context.db.prepare("INSERT INTO settings (key, value) VALUES (?, ?) ON CONFLICT (key) DO UPDATE SET value = excluded.value").bind(key, value);
}

/**
 * What a read's tag follows. "feed", for feeds and threads: the network's `version`, which every post,
 * like, and preview moves, and every member's name or picture. "activity": the member's own `activity`
 * count, which moves with anything done to a post their Activity lists and with anything they do, and
 * `people`, which names, pictures, joins, and leaving move. "stories": `stories`, which stories and their
 * likes move, `people`, and the member's own `stories` count, which views of their stories move.
 * "people": `people`, `profiles`, which bios and roles move, and `active`, which each member's latest post, like or
 * Lobby line moves, for `GET /members`. All of it kept by triggers (migrations.ts),
 * so a check whose answer didn't change is a 304 or a cached answer, which a member's daily reads don't count.
 */
export type TagScope = "feed" | "activity" | "stories" | "people";

const SCOPE_KEYS: Record<TagScope, string[]> = {
  feed: ["version"],
  activity: ["people"],
  stories: ["people", "stories"],
  people: ["active", "people", "profiles"],
};

export interface VersionTagOptions {
  scope?: TagScope;
  browsers?: boolean;
  withShared?: boolean;
  /**
   * For a feed's shared answer: the member has a post of their own sent to feedback (posts.to_feedback),
   * which their feed shows and nobody else's but the admin's does, so they share none (posts.ts).
   */
  ownFeedback?: boolean;
}

export interface VersionTagInfo {
  tag: string;
  sharedTag?: string;
  mutes: string;
}

type VersionRow = { versions: string | null; own: number | string | null; browsers: string | null; mutes: string | null; own_feedback: number };

function rememberMutes(context: Context, fid: number, mutes: string) {
  let byFid = mutesCache.get(context);
  if (!byFid) {
    byFid = new Map();
    mutesCache.set(context, byFid);
  }
  byFid.set(fid, mutes);
}

/** Returns `fid`'s sorted comma-separated muted FIDs if `versionTag` already read them on `context`. */
export function viewerMutes(context: Context, fid: number): string | undefined {
  return mutesCache.get(context)?.get(fid);
}

function versionColumns(fid: "?1" | "s.fid", keys: string, own: TagScope | null, browsers?: boolean, ownFeedback?: boolean) {
  // A single version needs just the primary-key lookup. Keep ordering for multi-key tags.
  const versions = keys.includes(",")
    ? `SELECT group_concat(key || '=' || value) FROM (SELECT key, value FROM settings WHERE key IN (${keys}) ORDER BY key)`
    : `SELECT key || '=' || value FROM settings WHERE key = ${keys}`;
  return `(${versions}) AS versions,
      ${own ? `(SELECT ${own} FROM member_versions WHERE fid = ${fid})` : "''"} AS own,
      ${browsers
        ? `(SELECT count(*) || '.' || ifnull(max(added), 0) || '.' || count(revoked) || '.' || ifnull(max(revoked), 0)
            FROM network_keys WHERE fid = ${fid} AND label IS NOT NULL)`
        : "''"} AS browsers,
      ${ownFeedback ? `EXISTS (SELECT 1 FROM posts INDEXED BY posts_to_feedback WHERE fid = ${fid} AND to_feedback = 1)` : "0"} AS own_feedback,
      (SELECT group_concat(muted) FROM (SELECT muted FROM mutes WHERE fid = ${fid} ORDER BY muted)) AS mutes`;
}

function versionSelectStatement(context: Context, fid: number, keys: string, own: TagScope | null, browsers?: boolean, ownFeedback?: boolean) {
  return context.db.prepare(`SELECT ${versionColumns("?1", keys, own, browsers, ownFeedback)}`).bind(fid);
}

export type ReadAhead = "feed" | "thread" | "people" | "activity";
export interface SessionVersion {
  fid: number;
  scope: TagScope;
  browsers: boolean;
  ownFeedback: boolean;
  row: VersionRow;
  reads: number;
  seen: number;
}

function versionKeys(scope: TagScope) {
  return SCOPE_KEYS[scope].map((key) => `'${key}'`).join(", ");
}

/** Same snapshot as the session check. Keep the second statement separate for D1 row accounting. */
export function sessionVersion(context: Context, request: Request, kind: ReadAhead, hashed: string) {
  const scope = kind === "thread" ? "feed" : kind;
  const params = kind === "activity" ? new URL(request.url).searchParams : undefined;
  const browsers = params?.get("browsers") === "1" && !params.has("cursor");
  const ownFeedback = kind === "feed";
  const columns = versionColumns("s.fid", versionKeys(scope), scope === "activity" ? scope : null, browsers, ownFeedback);
  const statement = context.db.prepare(`SELECT s.fid, ${columns} FROM sessions s WHERE s.token = ?1 AND s.expires > ?2`)
    .bind(hashed, context.now);
  return { scope, browsers, ownFeedback, statement } as const;
}

async function finishVersionTag(
  context: Context,
  fid: number,
  what: string,
  scope: TagScope,
  keys: string,
  own: TagScope | null,
  row: VersionRow | null | undefined,
  options: VersionTagOptions,
): Promise<VersionTagInfo> {
  const rawVersions = row?.versions ?? "";
  const pairs = rawVersions ? rawVersions.split(",") : [];
  const hasOddSetting = pairs.some((pair) => {
    const eq = pair.indexOf("=");
    return eq !== -1 && Math.abs(Number(pair.slice(eq + 1))) % 2 === 1;
  });
  const missingOwn = own !== null && (row?.own === null || row?.own === undefined);
  const oddOwn = own !== null && !missingOwn && Math.abs(Number(row!.own)) % 2 === 1;

  const writes: D1PreparedStatement[] = [];
  if (hasOddSetting) {
    writes.push(context.db.prepare(`UPDATE settings SET value = CAST(value AS INTEGER) + 1 WHERE key IN (${keys}) AND CAST(value AS INTEGER) % 2 = 1`));
  }
  if (missingOwn) {
    writes.push(context.db.prepare("INSERT OR IGNORE INTO member_versions (fid) VALUES (?1)").bind(fid));
  } else if (oddOwn) {
    writes.push(context.db.prepare(`UPDATE member_versions SET ${own} = ${own} + 1 WHERE fid = ?1 AND ${own} % 2 = 1`).bind(fid));
  }
  if (writes.length === 1) await writes[0]!.run();
  else if (writes.length > 1) await context.db.batch(writes);

  const evenVersions = !hasOddSetting ? rawVersions : pairs.map((pair) => {
    const eq = pair.indexOf("=");
    const value = Number(pair.slice(eq + 1));
    return `${pair.slice(0, eq)}=${Math.abs(value) % 2 === 1 ? value + 1 : value}`;
  }).join(",");
  const evenOwn = own === null
    ? ""
    : missingOwn
      ? 0
      : oddOwn
        ? Number(row!.own) + 1
        : Number(row!.own);

  const mutes = row?.mutes ?? "";
  rememberMutes(context, fid, mutes);

  // A browser signed in or out moves no trigger, so Activity with browsers in it carries their count and times.
  const version = `${scope}:${evenVersions}+${evenOwn}${options.browsers ? `+b${row?.browsers ?? ""}` : ""}`;
  const bucket = Math.floor(context.now / LINK_BUCKET_SECONDS);
  // The shared answer holds only what every member with these mutes sees: not one with a post of their own in it.
  const shared = options.withShared && !(options.ownFeedback && row?.own_feedback);
  const personal = sha256Hex(`${version}/${bucket}/${fid}/${mutes}/${what}`);
  if (!shared) return { tag: `"${(await personal).slice(0, 32)}"`, mutes };
  const [tagHex, sharedHex] = await Promise.all([personal, sha256Hex(`${version}/${bucket}/${mutes}/${what}`)]);
  return {
    tag: `"${tagHex.slice(0, 32)}"`,
    sharedTag: sharedHex.slice(0, 32),
    mutes,
  };
}

/**
 * The ETag for `what` as `viewer` sees it: the versions its scope follows, the hour's media link bucket,
 * the viewer, whom they've muted, and what was asked. Triggers move each version with every change to
 * what it covers, from even to odd (migrations.ts); this reads first and only writes to move an odd
 * version on to even (or initialize `member_versions`), so steady-state reads write zero rows.
 */
export async function versionTagInfo(context: Context, fid: number, what: string, options: VersionTagOptions = {}): Promise<VersionTagInfo> {
  const scope = options.scope ?? "feed";
  const keys = versionKeys(scope);
  const own = scope === "feed" || scope === "people" ? null : scope;
  const saved = context.sessionVersion;
  let row: VersionRow | null;
  if (saved && saved.fid === fid && saved.scope === scope &&
      saved.browsers === !!options.browsers && (!options.ownFeedback || saved.ownFeedback)) {
    context.sessionVersion = undefined;
    if (context.usage) context.usage.read += saved.reads;
    row = saved.row;
  } else {
    row = await versionSelectStatement(context, fid, keys, own, options.browsers, options.ownFeedback).first<VersionRow>();
  }
  return finishVersionTag(context, fid, what, scope, keys, own, row, options);
}

export async function versionTag(context: Context, fid: number, what: string, options: VersionTagOptions = {}) {
  return (await versionTagInfo(context, fid, what, options)).tag;
}

/** Batches `extra` alongside `versionTag`'s initial read in one D1 round trip, then builds the tag from `formatWhat`. */
export async function versionTagWith<T>(
  context: Context,
  fid: number,
  extra: D1PreparedStatement,
  formatWhat: (extraRow: T | null) => string,
  options: VersionTagOptions = {},
): Promise<VersionTagInfo> {
  const scope = options.scope ?? "feed";
  const keys = versionKeys(scope);
  const own = scope === "feed" || scope === "people" ? null : scope;
  const [extraRes, versionRes] = await context.db.batch([extra, versionSelectStatement(context, fid, keys, own, options.browsers, options.ownFeedback)]);
  const extraRow = ((extraRes!.results as T[])[0] ?? null);
  const versionRow = ((versionRes!.results as VersionRow[])[0] ?? null);
  return finishVersionTag(context, fid, formatWhat(extraRow), scope, keys, own, versionRow, options);
}

export function logStatement(context: Context, admin: number | null, action: string, detail: Record<string, unknown>) {
  return context.db
    .prepare("INSERT INTO admin_log (time, admin, action, detail) VALUES (?, ?, ?, ?)")
    .bind(context.now, admin, action, JSON.stringify(detail));
}

export interface MemberRow {
  fid: number;
  /** The Fatline account's ID on this network (fatline-account.ts), which goes to nobody. */
  fatline_account: string | null;
  /**
   * "network": every account is the network's own (accounts.ts). Only the unique-username index reads it
   * (members_by_own_username).
   */
  identity: string;
  username: string | null;
  display_name: string;
  bio: string;
  avatar_media: string | null;
  /**
   * The picture an older deploy copied in for an older member, in this network's own storage: the
   * picture shown when they've uploaded none (`avatar_media`). Nothing writes it now; it stays as their
   * picture.
   */
  farcaster_media: string | null;
  role: "admin" | "member";
  /** Empty for every account the network opens. Kept while the column is. */
  custody: string;
  joined: number;
  /** When they last posted, liked or spoke in the Lobby, or null if never (migrations.ts). */
  active: number | null;
}

export const memberRow = (context: Context, fid: number) =>
  context.db.prepare("SELECT * FROM members WHERE fid = ?").bind(fid).first<MemberRow>();

/** Every member's name, for mentions. Networks are small, so this is one cheap read, memoized per request. */
export function usernames(context: Context): Promise<Map<number, string>> {
  let cached = usernamesCache.get(context);
  if (!cached) {
    cached = context.db.prepare("SELECT fid, username FROM members").all<{ fid: number; username: string | null }>()
      .then((rows) => new Map(rows.results.map((row) => [row.fid, displayUsername(row.fid, row.username)])))
      .catch((error) => {
        usernamesCache.delete(context);
        throw error;
      });
    usernamesCache.set(context, cached);
  }
  return cached;
}

export function memberJSON(context: Context, row: MemberRow, muted: boolean, links: MediaLinks) {
  // A picture they uploaded here, or else the one an older deploy copied in, or else none.
  const avatar = row.avatar_media ?? row.farcaster_media;
  return {
    fid: row.fid,
    username: displayUsername(row.fid, row.username),
    displayName: row.display_name,
    bio: row.bio,
    avatar: avatar ? links.link(avatar, "thumb") : null,
    /** Whether the picture is one they uploaded here, rather than the one copied in. */
    ownAvatar: row.avatar_media !== null,
    role: roleOf(context, row.fid),
    joined: row.joined,
    muted,
  };
}
