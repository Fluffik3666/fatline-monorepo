import { fromHex } from "../protocol/protobuf.ts";
import { joinMentions } from "../protocol/text.ts";
import { collapseFor, hourOf, noteBytes, seal } from "../protocol/push.ts";
import type { Note, NoteKind } from "../protocol/push.ts";
import type { TestPushResult } from "../protocol/api.ts";
import { checkDaily, countDaily } from "./daily.ts";
import { fatlineAccountOn } from "./env.ts";
import type { Context, Env, Viewer } from "./env.ts";
import { badRequest, booleanField, choiceField, field, json, noContent, problem, readJSON } from "./http.ts";
import { displayUsername } from "./identity.ts";
import { HERE_SECONDS, LOBBY_ALERT_EVERY, TALK_SECONDS } from "./lobby.ts";
import { mediaLinks } from "./media.ts";
import type { MediaLinks } from "./media.ts";
import { DIGEST_CAP, withinCap } from "./pushcap.ts";
import { PUSH_SQL } from "./pushsql.ts";
import { dayIn, knownZone, lastSlot } from "./slots.ts";
import { usernames as allUsernames } from "./store.ts";

/**
 * Notifications, as docs/NETWORK.md describes: where each device hears from this network, and the
 * sealed notes sent there through a relay. Each trigger runs behind the answer, once its write is in.
 * Nothing is tried again: a note that doesn't get through is a missed notification, never a lost post.
 */

/** The most notes a relay takes in one call. */
const NOTES_PER_CALL = 40;
/** Calls to relays for one event, well inside the 50 requests a Worker on the free plan may make. */
const CALLS_PER_EVENT = 20;
/** Relay chunks in flight at once. */
const RELAY_CONCURRENCY = 6;
const RELAY_TIMEOUT_MS = 10_000;
/** 16 random bytes from the relay, as base64url. The relay refuses a whole call with one malformed handle in it. */
const HANDLE = /^[A-Za-z0-9_-]{22}$/;
/** "digest", twice a day, is the default: new posts in a summary at 9 a.m. and 9 p.m., replies and mentions at once. */
const LEVELS = ["digest", "all", "replies", "off"] as const;
/** Relay calls the hourly job's summaries may make, ahead of everything else it fetches: 320 devices an hour. */
export const DIGEST_CALLS = 8;

export interface PushTarget {
  relay: string;
  handle: string;
  /** The device's 32-byte key for this network, as 0x-prefixed hex. */
  key: string;
  /** Where the device is, such as America/New_York, for when its summaries go. Kept as it was when not sent. */
  tz?: string;
}

export interface PushChoices {
  level: (typeof LEVELS)[number];
  requests: boolean;
  reports: boolean;
  /** Lobby alerts: a note when two or more are talking in the Lobby. Off unless the app says so. */
  lobby: boolean;
  /** Whether the app can show that a new device signed in as the member. */
  devices: boolean;
  /** Whether the app can show that a chat has a message. */
  chats: boolean;
}

/** A relay as the server compares them: an http(s) URL with no query, fragment, or trailing slash. */
function normalRelay(text: string): string | null {
  let url: URL;
  try {
    url = new URL(text.trim());
  } catch {
    return null;
  }
  if ((url.protocol !== "https:" && url.protocol !== "http:") || url.search || url.hash || url.username || url.password) return null;
  return url.href.replace(/\/+$/, "");
}

/** The relays PUSH_RELAYS lists, none unless set, read on every use, so taking one off stops notes to it at once. */
export function relays(env: Env): string[] {
  const value = env.PUSH_RELAYS?.trim();
  if (!value || value.toLowerCase() === "none") return [];
  return value.split(",").flatMap((item) => normalRelay(item) ?? []);
}

/** `push`'s relay, handle, and key, checked. A relay this network doesn't list answers `unknown-relay`. */
export function pushFields(env: Env, push: Record<string, unknown>): PushTarget {
  const relayText = push.relay;
  if (typeof relayText !== "string" || relayText.length > 512) throw badRequest("relay should be a link of at most 512 characters.");
  const handle = push.handle;
  if (typeof handle !== "string" || !HANDLE.test(handle)) throw badRequest("handle should be 22 characters from A-Z a-z 0-9 - _");
  const key = field.hex(push, "key", 32);
  const tz = zoneField(push.tz);
  const relay = normalRelay(relayText);
  if (!relay || !relays(env).includes(relay)) throw problem("unknown-relay");
  return { relay, handle, key, ...(tz ? { tz } : {}) };
}

/**
 * `tz`: a time zone's name. One this server's clock doesn't know, as a newer phone might send, is UTC,
 * so the device still hears its summaries, at the wrong hour, rather than its whole request failing.
 */
function zoneField(value: unknown): string | undefined {
  if (value === undefined || value === null) return undefined;
  if (typeof value !== "string" || !/^[A-Za-z][A-Za-z0-9_+/-]{0,63}$/.test(value)) throw badRequest("tz should be a time zone, such as America/New_York.");
  return knownZone(value) ?? "UTC";
}

/**
 * Keeps `push` as where `networkKey` hears from this network, while that key is live. A handle is one
 * device's, so another of the same account's keys that had it lets it go. Another account's keeps it:
 * otherwise a member who learned a device's handle could take it, and that device would stop hearing.
 * Without `choices`, as when joining, a new device
 * hears new posts twice a day, without Lobby alerts, and one that chose already keeps its choices. A new
 * device's first summary is at the first slot after it was added.
 */
export function targetStatements(context: Context, fid: number, networkKey: string, push: PushTarget, choices?: PushChoices): D1PreparedStatement[] {
  const db = context.db;
  const chosen = choices ? ", level = excluded.level, requests = excluded.requests, reports = excluded.reports, lobby = excluded.lobby, devices = excluded.devices, chats = excluded.chats" : "";
  return [
    db.prepare("DELETE FROM push_targets WHERE handle = ?1 AND relay = ?2 AND network_key != ?3 AND fid = ?4").bind(push.handle, push.relay, networkKey, fid),
    db.prepare(`INSERT INTO push_targets (network_key, fid, relay, handle, key, level, requests, reports, added, tz, digest_slot, lobby, devices, chats)
        SELECT ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, COALESCE(?10, 'UTC'), ?9, ?11, ?12, ?13
        WHERE EXISTS (SELECT 1 FROM network_keys WHERE key = ?1 AND fid = ?2 AND revoked IS NULL)
        ON CONFLICT (network_key) DO UPDATE SET relay = excluded.relay, handle = excluded.handle, key = excluded.key,
          tz = COALESCE(?10, push_targets.tz)${chosen}`)
      .bind(networkKey, fid, push.relay, push.handle, push.key, choices?.level ?? "digest", choices?.requests === false ? 0 : 1,
        choices?.reports === false ? 0 : 1, context.now, push.tz ?? null, choices?.lobby ? 1 : 0, choices?.devices ? 1 : 0, choices?.chats ? 1 : 0),
  ];
}

/** PUT /me/push. */
export async function setPush(context: Context, viewer: Viewer, request: Request) {
  const body = await readJSON(request);
  const push = pushFields(context.env, body);
  const choices: PushChoices = {
    level: choiceField(body.level, "level", LEVELS) ?? "digest",
    requests: booleanField(body.requests, "requests") ?? true,
    reports: booleanField(body.reports, "reports") ?? true,
    // Only apps that know the `lobby` note say so, so an older one never gets a note it can't open.
    lobby: booleanField(body.lobby, "lobby") ?? false,
    // The same for the `device` note.
    devices: booleanField(body.devices, "devices") ?? false,
    // And the `chat` note.
    chats: booleanField(body.chats, "chats") ?? false,
  };
  await context.db.batch(targetStatements(context, viewer.fid, viewer.networkKey, push, choices));
  return noContent();
}

/** DELETE /me/push. */
export async function removePush(context: Context, viewer: Viewer) {
  await context.db.prepare("DELETE FROM push_targets WHERE network_key = ?").bind(viewer.networkKey).run();
  return noContent();
}

/**
 * PUT /me/seen: `time` is the newest post this member has had on screen, and `activity` the newest of
 * Activity, on whichever device; either or both. Each only moves forward, and never past now, so one
 * device can't hide what another hasn't shown. Activity read further than before is read on the
 * member's other devices too: each hears a quiet note saying so, behind the answer, so the replies and
 * mentions it shows can leave Notification Center.
 */
export async function setSeen(context: Context, viewer: Viewer, request: Request) {
  const body = await readJSON(request);
  const seenTime = (value: unknown, name: string, what: string) => {
    if (value === undefined) return undefined;
    if (typeof value !== "number" || !Number.isSafeInteger(value) || value < 0) throw badRequest(`${name} should be ${what}, in seconds.`);
    return value;
  };
  const time = seenTime(body.time, "time", "a post's time");
  const activity = seenTime(body.activity, "activity", "the time of something in Activity");
  if (time === undefined && activity === undefined) throw badRequest("time should be a post's time, in seconds.");
  const writes = [
    ...(time === undefined ? [] : [context.db.prepare("UPDATE members SET seen = MAX(seen, MIN(?1, ?2)) WHERE fid = ?3").bind(time, context.now, viewer.fid)]),
    ...(activity === undefined ? [] : [context.db.prepare(`UPDATE members SET activity_seen = MIN(?1, ?2)
        WHERE fid = ?3 AND activity_seen < MIN(?1, ?2) RETURNING activity_seen`).bind(activity, context.now, viewer.fid)]),
  ];
  const written = await context.db.batch(writes);
  const moved = activity === undefined ? undefined : (written.at(-1)!.results as { activity_seen: number }[])[0]?.activity_seen;
  if (moved !== undefined) notifySeen(context, viewer, moved);
  return noContent();
}

/**
 * The member read Activity up to `time` on the device whose key is `viewer.networkKey`: each of their
 * other devices hears a quiet note, which iOS hands to the app without showing anything, so the replies
 * and mentions up to it leave that device's Notification Center. A relay from before quiet notes
 * answers 404 to them, and they go nowhere.
 */
function notifySeen(context: Context, viewer: Viewer, time: number) {
  later(context, "seen", async () => {
    const targets = await select(context, PUSH_SQL.others, viewer.fid, viewer.networkKey);
    if (!targets.length) return;
    const note: Note = { ...plain("seen", viewer.fid, ""), time };
    await deliver(context, targets.map((target) => ({ target, note })), CALLS_PER_EVENT, "quiet");
  });
}

/**
 * POST /me/push/test: a test note to the device whose network key asks, from Debug in the app. It goes
 * now, not behind the answer, so the app can say what the relay said. 20 a day per member.
 */
export async function testPush(context: Context, viewer: Viewer) {
  await checkDaily(context, viewer.fid, "tests", "That's enough test notifications for today. Try again tomorrow.");
  const target = await context.db.prepare("SELECT network_key, fid, relay, handle, key, level, tz FROM push_targets WHERE network_key = ?")
    .bind(viewer.networkKey).first<Target>();
  const key = target ? fromHex(target.key) : null;
  if (!target || key?.length !== 32) throw problem("no-push");
  if (!relays(context.env).includes(target.relay)) throw problem("unknown-relay");
  await countDaily(context, viewer.fid, "tests").run();
  const note = plain("test", viewer.fid, await username(context, viewer.fid));
  const answer = await send(context, target.relay, [{ handle: target.handle, sealed: await seal(key, noteBytes(note)) }]);
  let result: TestPushResult;
  if ("refused" in answer) result = { result: "failed", reason: answer.refused };
  else if (answer.gone.includes(target.handle)) result = { result: "gone", reason: answer.failed.get(target.handle) ?? "unknown-handle" };
  else if (answer.failed.has(target.handle)) result = { result: "failed", reason: answer.failed.get(target.handle)! };
  else result = { result: "sent" };
  return json(result);
}

// MARK: Who hears what

interface Target {
  network_key: string;
  fid: number;
  relay: string;
  handle: string;
  key: string;
  /** What the device chose, and where it is, as the statement that found it read them. */
  level: string;
  tz: string;
}

interface Outgoing {
  target: Target;
  note: Note;
  collapse?: string;
}

/**
 * The cap, where every note but Debug's test leaves: whatever found these devices, a device set to twice a day is sent
 * at most DIGEST_CAP notes about new posts a day, counted in the database as each goes. One over is
 * dropped and logged, never sent late.
 */
async function capped(context: Context, outgoing: Outgoing[]): Promise<Outgoing[]> {
  const counting = outgoing.filter(({ target, note }) => note.kind === "post" && target.level === "digest");
  let counted = new Set<string>();
  if (counting.length) {
    const days = [...new Map(counting.map(({ target }) => [target.network_key, dayIn(target.tz, context.now)]))];
    const rows = await context.db.prepare(PUSH_SQL.capped).bind(JSON.stringify(days), DIGEST_CAP).all<{ network_key: string }>();
    counted = new Set(rows.results.map((row) => row.network_key));
  }
  const going = withinCap(outgoing, counted);
  if (going.length < outgoing.length) console.error(`held back ${outgoing.length - going.length} notes about new posts: past a device's cap`);
  return going;
}

async function select(context: Context, sql: string, ...params: unknown[]): Promise<Target[]> {
  return (await context.db.prepare(sql).bind(...params).all<Target>()).results;
}

async function username(context: Context, fid: number) {
  const row = await context.db.prepare(PUSH_SQL.username).bind(fid).first<{ username: string | null }>();
  return displayUsername(fid, row?.username ?? null);
}

/**
 * How long a note's links to its face and picture last. Apple keeps a note for a phone that's off, so
 * these outlast the hour or two an answer's links get. A week on, the note shows its words alone.
 */
const NOTE_LINK_HOURS = 7 * 24;

/**
 * What a note says of pictures, for one event: the face of who it's about, when they have a picture
 * here, and the post's first picture. A face is looked up once, and nothing is read or signed until a
 * note needs it.
 */
function noteLinks(context: Context) {
  let links: Promise<MediaLinks> | undefined;
  const faces = new Map<number, Promise<string | null>>();
  return async (fid: number, picture: string | null = null): Promise<Pick<Note, "face" | "picture">> => {
    let face = faces.get(fid);
    if (!face) {
      face = context.db.prepare(PUSH_SQL.face).bind(fid).first<{ media: string | null }>().then((row) => row?.media ?? null);
      faces.set(fid, face);
    }
    const media = await face;
    if (!media && !picture) return {};
    const made = await (links ??= mediaLinks(context, NOTE_LINK_HOURS));
    return { ...(media ? { face: made.path(media, "thumb") } : {}), ...(picture ? { picture: made.path(picture, "display") } : {}) };
  };
}

/** A note about no post. */
const plain = (kind: NoteKind, fid: number, name: string, text = "", post: string | null = null, thread: string | null = null): Note =>
  ({ v: 1, kind, fid, username: name, text, pictures: 0, post, thread });

/** Runs `work` behind the answer. What fails is logged, not tried again. */
function later(context: Context, what: string, work: () => Promise<void>) {
  context.waitUntil(work().catch((error) => console.error(`${what} notifications failed`, String(error))));
}

export interface NewPost {
  fid: number;
  hash: string;
  parent: string | null;
  /** The post a reply's conversation started from, which a tapped note opens. */
  root: string | null;
  parentFid: number | null;
  /** For a reply to a story, the story's author, who hears of it as a reply. */
  storyFid?: number | null;
  /** With mentions as @username. */
  text: string;
  /** Members it mentions, without its author. */
  mentioned: number[];
  pictures: number;
  /** Its first picture's ID, or null. */
  picture: string | null;
  /** Every member's username, as the post was checked with. */
  names: Map<number, string>;
  /** Its time, as Activity has it, which replies and mentions carry so a device can tell what's been read. */
  time: number;
  /** A post sent to feedback (posts.to_feedback): only the admin has it in their feed, so only they hear of it as a new post. */
  toFeedback?: boolean;
}

/**
 * A new post or reply. The post's author hears of a reply, the members it mentions of a mention, and
 * everyone set to all posts of a post, grouped by the hour. One note per event: a reply that also
 * mentions you is a reply, and a post that mentions you is a mention. Nobody hears of their own post,
 * or of one from someone they muted.
 */
export function notifyPost(context: Context, post: NewPost) {
  later(context, "post", async () => {
    const author = post.names.get(post.fid) ?? displayUsername(post.fid, null);
    const note = (kind: NoteKind): Note =>
      ({ v: 1, kind, fid: post.fid, username: author, text: post.text, pictures: post.pictures, post: post.hash, thread: post.root ?? post.parent ?? post.hash });
    const links = noteLinks(context);
    /** One post from one person: the note carries their face and the post's picture. */
    const pictured = async (kind: NoteKind): Promise<Note> => ({ ...note(kind), ...(await links(post.fid, post.picture)) });
    /** A reply or mention, with the post's time. */
    const timed = async (kind: NoteKind): Promise<Note> => ({ ...(await pictured(kind)), time: post.time });
    const outgoing: Outgoing[] = [];
    const told = new Set([post.fid]);
    if (post.parentFid !== null && !told.has(post.parentFid)) {
      const targets = await select(context, PUSH_SQL.reply, post.parentFid, post.fid);
      if (targets.length) {
        const replyNote = await timed("reply");
        for (const target of targets) outgoing.push({ target, note: replyNote });
      }
      told.add(post.parentFid);
    }
    // A reply to a story is a reply to its author, with `story` so an app can say so. Older apps read a reply.
    const storyFid = post.storyFid ?? null;
    if (storyFid !== null && !told.has(storyFid)) {
      const targets = await select(context, PUSH_SQL.reply, storyFid, post.fid);
      if (targets.length) {
        const storyNote: Note = { ...(await timed("reply")), story: true };
        for (const target of targets) outgoing.push({ target, note: storyNote });
      }
      told.add(storyFid);
    }
    const mentioned = [...new Set(post.mentioned)].filter((fid) => !told.has(fid));
    if (mentioned.length) {
      const targets = await select(context, PUSH_SQL.mention, JSON.stringify(mentioned), post.fid);
      if (targets.length) {
        const mentionNote = await timed("mention");
        for (const target of targets) outgoing.push({ target, note: mentionNote });
      }
      for (const fid of mentioned) told.add(fid);
    }
    // A post sent to feedback is in its author's feed and the admin's alone, so of everyone set to all
    // posts only the admin hears of it: nobody, when the admin wrote it, was told another way, or isn't.
    const admin = context.adminFid;
    const everyone = !post.toFeedback;
    if (post.parent === null && (everyone || (admin !== null && !told.has(admin)))) {
      const hour = hourOf(context.now);
      const counted = await (everyone
        ? context.db.prepare(PUSH_SQL.countPost).bind(hour, post.fid, JSON.stringify([...told]))
        : context.db.prepare(PUSH_SQL.countFeedbackPost).bind(hour, post.fid, JSON.stringify([...told]), admin)
      ).all<Target & { post_count: number; post_fids: string }>();
      // A post costs what it writes, so its author's day counts the row it moves for each device it reaches.
      const written = counted.meta.rows_written ?? 0;
      if (written > 0) await countDaily(context, post.fid, "writes", written).run();
      if (counted.results.length) {
        const parsedFids = counted.results.map((row) => JSON.parse(row.post_fids) as number[]);
        const missingFids = [...new Set(parsedFids.flat())].filter((fid) => !post.names.has(fid));
        if (missingFids.length) {
          const extra = await context.db
            .prepare("SELECT fid, username FROM members WHERE fid IN (SELECT value FROM json_each(?1))")
            .bind(JSON.stringify(missingFids))
            .all<{ fid: number; username: string | null }>();
          for (const row of extra.results) post.names.set(row.fid, displayUsername(row.fid, row.username));
        }
        // The hour's first post shows as its author's; after that the note counts posts, with no one face.
        const firstNote = counted.results.some((row) => row.post_count === 1) ? await pictured("post") : undefined;
        const multiNote = note("post");
        const collapses = await Promise.all(counted.results.map((row) => collapseFor(row.handle, hour)));
        counted.results.forEach((row, index) => {
          const usernames = parsedFids[index]!.map((fid) => post.names.get(fid) ?? displayUsername(fid, null));
          const one = row.post_count === 1 ? firstNote! : multiNote;
          outgoing.push({ target: row, note: { ...one, count: row.post_count, usernames }, collapse: collapses[index]! });
        });
      }
    }
    await deliver(context, outgoing);
  });
}

/**
 * A line said in the Lobby (lobby.ts, `say`): when two or more members have spoken in the last
 * TALK_SECONDS, everyone who chose Lobby alerts hears of it, at most once an hour, unless they spoke in
 * those minutes, have the room open, or muted one of the speakers (PUSH_SQL.lobbyClaim). The note is
 * about the line just said, and names up to three of the speakers, most recent first.
 */
export function notifyLobbyTalk(context: Context, line: { fid: number; text: string }) {
  later(context, "lobby", async () => {
    const db = context.db;
    // Who spoke, most recent first.
    const latest = new Map<number, number>();
    for (const said of (await db.prepare(PUSH_SQL.lobbySpeakers).bind(context.now - TALK_SECONDS).all<{ id: number; fid: number }>()).results) {
      latest.set(said.fid, Math.max(latest.get(said.fid) ?? 0, said.id));
    }
    const speakers = [...latest].sort((a, b) => b[1] - a[1]).map(([fid]) => fid);
    if (speakers.length < 2) return;
    const claimed = (await db.prepare(PUSH_SQL.lobbyClaim)
      .bind(context.now, JSON.stringify(speakers), context.now - HERE_SECONDS, context.now - LOBBY_ALERT_EVERY).all<{ fid: number }>()).results;
    if (!claimed.length) return;
    // This line's speaker is the newest, so among the first three; named once.
    const named = [...new Set([line.fid, ...speakers.slice(0, 3)])];
    const [targetsResult, namesResult] = await db.batch([
      db.prepare(PUSH_SQL.lobby).bind(JSON.stringify(claimed.map((row) => row.fid))),
      db.prepare(PUSH_SQL.usernames).bind(JSON.stringify(named)),
    ]);
    const targets = targetsResult!.results as Target[];
    if (!targets.length) return;
    const names = new Map((namesResult!.results as { fid: number; username: string | null }[]).map((row) => [row.fid, row.username]));
    const name = (fid: number) => displayUsername(fid, names.get(fid) ?? null);
    const note: Note = {
      ...plain("lobby", line.fid, name(line.fid), line.text),
      usernames: speakers.slice(0, 3).map(name),
      ...(await noteLinks(context)(line.fid)),
    };
    await deliver(context, targets.map((target) => ({ target, note })));
  });
}

// MARK: Twice a day

interface Due extends Target {
  slot: number;
  digest_mark: number;
  count: number;
  newest: number | null;
  post: string | null;
  fids: string;
}

/**
 * The hourly job's summaries: each device set to twice a day whose 9 or 21 o'clock has come since it
 * was last due hears how many posts it hasn't read, if any came since its last summary. Nothing new,
 * nothing sent, even with posts still unread. Each summary replaces the device's last one. A device
 * past the first 320 waits for the next run. Answers how many relay calls it made, for the job's budget.
 */
export async function sendDigests(context: Context): Promise<number> {
  const zones = (await context.db.prepare(PUSH_SQL.zones).all<{ tz: string }>()).results;
  if (!zones.length) return 0;
  const slots = zones.map(({ tz }) => [tz, lastSlot(tz, context.now)]);
  const due = (await context.db.prepare(PUSH_SQL.digests).bind(JSON.stringify(slots), DIGEST_CALLS * NOTES_PER_CALL, context.adminFid).all<Due>()).results;
  if (!due.length) return 0;
  const going = due.filter((row) => row.count > 0 && row.newest !== null && row.newest > row.digest_mark && row.post !== null);
  const names = going.length ? await allUsernames(context) : new Map<number, string>();
  const name = (fid: number) => names.get(fid) ?? displayUsername(fid, null);
  // A summary of one post says what it says, as a new post's note does.
  const single = [...new Set(going.filter((row) => row.count === 1).map((row) => row.post!))];
  const posts = new Map<string, { text: string; pictures: number; picture: string | null }>();
  if (single.length) {
    const rows = await context.db.prepare(PUSH_SQL.digestPosts).bind(JSON.stringify(single))
      .all<{ hash: string; text: string; mentions: string; embeds: string }>();
    for (const row of rows.results) {
      const mentions = JSON.parse(row.mentions) as { fid: number; position: number }[];
      const text = joinMentions({ text: row.text, fids: mentions.map((item) => item.fid), positions: mentions.map((item) => item.position) }, names);
      const pictures = (JSON.parse(row.embeds) as { kind: string; id?: string }[]).flatMap((item) => (item.kind === "image" && item.id ? [item.id] : []));
      posts.set(row.hash, { text, pictures: pictures.length, picture: pictures[0] ?? null });
    }
  }
  const links = noteLinks(context);
  const outgoing: Outgoing[] = await Promise.all(going.map(async (row) => {
    const authors = JSON.parse(row.fids) as number[];
    const shown = row.count === 1 ? posts.get(row.post!) : undefined;
    const [media, collapse] = await Promise.all([
      shown ? links(authors[0]!, shown.picture) : Promise.resolve({}),
      collapseFor(row.handle, "digest"),
    ]);
    const note: Note = {
      v: 1, kind: "post", fid: authors[0]!, username: name(authors[0]!), text: shown?.text ?? "", pictures: shown?.pictures ?? 0,
      post: row.post, thread: row.post, count: row.count, usernames: authors.map(name),
      ...media,
    };
    return { target: row, note, collapse };
  }));
  // Due once, whether or not a summary went, so a device isn't looked at again until its next slot.
  const goingSet = new Set(going);
  const marks = due.map((row) => [row.network_key, row.slot, goingSet.has(row) ? row.newest : 0]);
  await context.db.prepare(PUSH_SQL.digested).bind(JSON.stringify(marks)).run();
  return deliver(context, outgoing, DIGEST_CALLS);
}

/** Someone opened an account with an invite: the admin hears of it, unless they turned join notes off. */
export function notifyJoined(context: Context, fid: number, name: string | null) {
  const admin = context.adminFid;
  if (admin === null || admin === fid) return;
  later(context, "joined", async () => {
    const targets = await select(context, PUSH_SQL.requests, admin);
    if (!targets.length) return;
    const note = { ...plain("joined", fid, displayUsername(fid, name)), ...(await noteLinks(context)(fid)) };
    await deliver(context, targets.map((target) => ({ target, note })));
  });
}

/**
 * A device signed in as `fid`, with a passkey or a welcome-back link: the member's other devices hear of it,
 * whatever their level, since it may not have been them. The new one has no target yet. Only with Fatline
 * passkeys on, as one passkey then opens every network.
 */
export function notifyNewDevice(context: Context, fid: number) {
  if (!fatlineAccountOn(context.env)) return;
  later(context, "device", async () => {
    const targets = await select(context, PUSH_SQL.newDevice, fid);
    if (!targets.length) return;
    const note = plain("device", fid, await username(context, fid));
    await deliver(context, targets.map((target) => ({ target, note })));
  });
}

/** A message in an end-to-end encrypted chat: its other members hear who sent it, which is all this network knows. */
export function notifyChat(context: Context, fid: number, others: number[]) {
  later(context, "chat", async () => {
    const targets = await select(context, PUSH_SQL.chat, JSON.stringify(others), fid);
    if (!targets.length) return;
    const note: Note = { ...plain("chat", fid, await username(context, fid)), ...(others.length > 1 ? { group: true } : {}), ...(await noteLinks(context)(fid)) };
    await deliver(context, targets.map((target) => ({ target, note })));
  });
}

/** A member reported a post: the admin hears of it, unless they turned reports off or reported it. */
export function notifyReport(context: Context, report: { fid: number; post: string; thread: string; note: string }) {
  const admin = context.adminFid;
  if (admin === null || admin === report.fid) return;
  later(context, "report", async () => {
    const targets = await select(context, PUSH_SQL.reports, admin);
    if (!targets.length) return;
    const note = { ...plain("report", report.fid, await username(context, report.fid), report.note, report.post, report.thread), ...(await noteLinks(context)(report.fid)) };
    await deliver(context, targets.map((target) => ({ target, note })));
  });
}

// MARK: Sending

interface Sealed {
  handle: string;
  sealed: string;
  collapse?: string;
}

/**
 * Seals each note for its device and sends them, 40 to a call, to relays this network still lists,
 * in at most `calls` calls. Answers how many it made. Notes about new posts pass the cap first.
 */
async function deliver(context: Context, outgoing: Outgoing[], most = CALLS_PER_EVENT, route: "send" | "quiet" = "send"): Promise<number> {
  const listed = new Set(relays(context.env));
  const seen = new Set<string>();
  const encoded = new Map<Note, Uint8Array>();
  const pending: { relay: string; handle: string; key: Uint8Array; bytes: Uint8Array; collapse?: string }[] = [];
  for (const { target, note, collapse } of await capped(context, outgoing)) {
    const key = fromHex(target.key);
    const id = `${target.relay} ${target.handle}`;
    if (!listed.has(target.relay) || seen.has(id) || key?.length !== 32) continue;
    seen.add(id);
    let bytes = encoded.get(note);
    if (!bytes) {
      bytes = noteBytes(note);
      encoded.set(note, bytes);
    }
    pending.push({ relay: target.relay, handle: target.handle, key, bytes, ...(collapse ? { collapse } : {}) });
  }
  const sealedAll = await Promise.all(
    pending.map(async (item): Promise<{ relay: string; note: Sealed }> => ({
      relay: item.relay,
      note: { handle: item.handle, sealed: await seal(item.key, item.bytes), ...(item.collapse ? { collapse: item.collapse } : {}) },
    })),
  );
  const byRelay = new Map<string, Sealed[]>();
  for (const { relay, note } of sealedAll) {
    const notes = byRelay.get(relay) ?? [];
    notes.push(note);
    byRelay.set(relay, notes);
  }
  const chunks: { relay: string; notes: Sealed[] }[] = [];
  for (const [relay, notes] of byRelay) {
    for (let at = 0; at < notes.length && chunks.length < most; at += NOTES_PER_CALL) {
      chunks.push({ relay, notes: notes.slice(at, at + NOTES_PER_CALL) });
    }
  }
  let index = 0;
  await Promise.all(
    Array.from({ length: Math.min(RELAY_CONCURRENCY, chunks.length) }, async () => {
      while (index < chunks.length) {
        const chunk = chunks[index++]!;
        await send(context, chunk.relay, chunk.notes, route);
      }
    }),
  );
  return chunks.length;
}

/** What a relay said of a call: the handles it says are gone, and why each note it didn't pass on didn't go. */
type RelayAnswer = { gone: string[]; failed: Map<string, string> } | { refused: string };

/**
 * One call to a relay: `send` for notes that show, `quiet` for notes iOS hands to the app without
 * showing. Handles it says are gone, of those sent, go here too.
 */
async function send(context: Context, relay: string, notes: Sealed[], route: "send" | "quiet" = "send"): Promise<RelayAnswer> {
  let response: Response;
  try {
    response = await fetch(`${relay}/${route}`, {
      method: "POST",
      headers: { "content-type": "application/json", "user-agent": "FatlineNetwork/1 (notifications)" },
      body: JSON.stringify({ notes }),
      redirect: "manual",
      signal: AbortSignal.timeout(RELAY_TIMEOUT_MS),
    });
  } catch (error) {
    console.error("relay unreachable", relay, String(error));
    return { refused: "relay-unreachable" };
  }
  if (!response.ok) {
    console.error(`relay refused ${route === "quiet" ? "quiet " : ""}notes`, relay, response.status);
    await response.body?.cancel();
    return { refused: `relay-${response.status}` };
  }
  const answer = (await response.json().catch(() => null)) as { gone?: unknown; failed?: unknown } | null;
  const sent = new Set(notes.map((note) => note.handle));
  const gone = Array.isArray(answer?.gone) ? answer.gone.filter((handle): handle is string => typeof handle === "string" && sent.has(handle)) : [];
  if (gone.length) await context.db.prepare(PUSH_SQL.gone).bind(relay, JSON.stringify(gone)).run();
  // Newer relays say why; a reason is a short word of letters, digits, and hyphens, or it's left out.
  const failed = new Map<string, string>();
  for (const item of Array.isArray(answer?.failed) ? answer.failed : []) {
    const { handle, reason } = (item ?? {}) as { handle?: unknown; reason?: unknown };
    if (typeof handle === "string" && sent.has(handle) && typeof reason === "string" && /^[A-Za-z0-9-]{1,64}$/.test(reason)) failed.set(handle, reason);
  }
  return { gone, failed };
}
