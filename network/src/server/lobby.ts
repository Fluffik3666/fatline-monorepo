import { characterCount, hasStrayMarks, MAX_LOBBY_CHARACTERS, reversesText } from "../protocol/text.ts";
import { features } from "./env.ts";
import type { Context, Viewer } from "./env.ts";
import { badRequest, HttpError, json, noContent, notFound, readJSON } from "./http.ts";
import { mediaLinks } from "./media.ts";
import { notifyLobbyTalk } from "./push.ts";
import { lobbyOn } from "./store.ts";
import { buildFaces, FACE_COLUMNS, faceOf, faces, facesStatement } from "./stories.ts";
import type { FaceColumns, MemberFace } from "./stories.ts";

/**
 * The Lobby (docs/NETWORK.md, Lobby): one standing chat room per network, text only, where each line
 * goes 24 hours after it's sent. A line can answer another, which reads quote while it's there, and who's
 * typing shows. Someone who leaves stays counted, away, for five minutes, Home's read says when two or more are
 * talking, and a member who chose Lobby alerts hears of it (push.ts, notifyLobbyTalk). These routes answer 404
 * while the admin has the Lobby turned off (store.ts, lobbyOn).
 *
 * Lines aren't signed messages, as posts are: the network could make one up.
 */

/** How long a line lasts. Reads leave older ones out at once; the hourly job deletes them. */
export const LOBBY_SECONDS = 24 * 60 * 60;
/**
 * What an app that says `lobby-6h` but not `lobby-24h` in Fatline-Features gets: lines from the last six
 * hours, each ending six hours after it's sent. Such builds drop any line whose end is more than six hours on.
 */
const SIX_HOUR_SECONDS = 6 * 60 * 60;
/**
 * What an app that says neither gets: lines from the last hour, each ending an hour after it's sent.
 * The oldest builds drop any line whose end isn't exactly an hour on.
 */
const OLD_LOBBY_SECONDS = 60 * 60;
/** Who has the room open's marks go once nobody has renewed them in this long. */
const HERE_KEPT = 60 * 60;
/** Who has the room open: a member whose app asked with `here=1` in the last minute, and whose live room hasn't closed. */
export const HERE_SECONDS = 60;
/**
 * Who's here at all: a member who had the room open in the last five minutes. Those who no longer have it
 * open show as `away`, so short visits overlap.
 */
export const HERE_LINGER = 5 * 60;
/** A conversation: lines from two or more members within this long (`talk` in reads, and Lobby alerts). */
export const TALK_SECONDS = 5 * 60;
/** Presence is written at most this often a member, so a room polled every few seconds writes little. */
const HERE_EVERY = 20;
/** Lines one read sends at most: the newest, when there are more. */
const MOST = 200;
/** How long a live socket lasts before the app must sign in for another (lobby-hub.ts, `until`). */
const LIVE_SECONDS = 15 * 60;
/** Someone shows as typing this long after they last said so. Apps say it every 4 seconds while typing. */
export const TYPING_SECONDS = 6;
/** Typing is written at most this often a member. */
const TYPING_EVERY = 2;
/** A member hears of a conversation in the Lobby at most this often (push.ts, notifyLobbyTalk). */
export const LOBBY_ALERT_EVERY = 60 * 60;

async function requireLobby(context: Context) {
  if (!(await lobbyOn(context))) throw notFound();
}

/** How long lines last for the app asking: 24 hours, or six or one for older builds. */
function lasts(request: Request) {
  const said = features(request);
  return said.has("lobby-24h") ? LOBBY_SECONDS : said.has("lobby-6h") ? SIX_HOUR_SECONDS : OLD_LOBBY_SECONDS;
}

interface LineRow {
  id: number;
  fid: number;
  time: number;
  text: string;
  /** The line it answers, when that's still there and its author isn't muted. */
  reply_id: number | null;
  reply_fid: number | null;
  reply_text: string | null;
}

/** A line as reads send it: its quoted line's name comes from `named`, and a quote without one is left out. */
function lineOf(line: LineRow, named: Map<number, { username: string; avatar: string | null }>, seconds: number) {
  const face = named.get(line.fid);
  if (!face) return null;
  const quoted = line.reply_id !== null && line.reply_fid !== null ? named.get(line.reply_fid) : undefined;
  return {
    id: line.id, fid: line.fid, username: face.username, avatar: face.avatar, time: line.time, text: line.text, ends: line.time + seconds,
    ...(quoted ? { reply: { id: line.reply_id!, fid: line.reply_fid!, username: quoted.username, text: line.reply_text! } } : {}),
  };
}

/**
 * GET /lobby?after=&here=1: the last 24 hours' lines after `after` (a line's id, 0 or none for all),
 * oldest first, without people the viewer muted, each quoting the line it answers while that's there,
 * who's here, those who left in the last five minutes marked `away`, and who of the rest is typing, but
 * the viewer. `here=1` says the viewer has the room open, so they count among them; Home's bar asks
 * without it, and gets `talk` when two or more others are talking. An app from before `lobby-24h` gets
 * the last six hours' or hour's (`lasts`). Not cached: it's read every few seconds while the room is open.
 */
export async function lobby(context: Context, viewer: Viewer, request: Request) {
  await requireLobby(context);
  const parameters = new URL(request.url).searchParams;
  const afterText = parameters.get("after") ?? "0";
  if (!/^\d{1,16}$/.test(afterText)) throw badRequest("after should be a line's id.");
  const after = Number(afterText);
  const seconds = lasts(request);
  const db = context.db;
  const statements = [
    // Newest first, so a busy hour sends its newest MOST; turned around below.
    // The line it answers by its id, so a reply costs one row more. A line with a `kind` (migrations.ts) is
    // never sent.
    db.prepare(`SELECT line.id, line.fid, line.time, line.text,
        quoted.id AS reply_id, quoted.fid AS reply_fid, quoted.text AS reply_text
      FROM lobby line LEFT JOIN lobby quoted ON quoted.id = line.reply AND quoted.time > ?2
        AND quoted.fid NOT IN (SELECT muted FROM mutes WHERE fid = ?3)
      WHERE line.id > ?1 AND line.time > ?2 AND line.kind IS NULL
      AND line.fid NOT IN (SELECT muted FROM mutes WHERE fid = ?3) ORDER BY line.id DESC LIMIT ${MOST}`)
      .bind(after, context.now - seconds, viewer.fid),
    // With their faces, a row each, which the faces read after would otherwise take. Those with the room
    // open first, then those away (their live room closed, or no read in a minute), each newest first.
    db.prepare(`SELECT h.fid, h.typing, (h.left IS NOT NULL OR h.seen <= ?3) AS away, ${FACE_COLUMNS}
      FROM lobby_here h INDEXED BY lobby_here_by_seen LEFT JOIN members m ON m.fid = h.fid WHERE h.seen > ?1
      AND h.fid NOT IN (SELECT muted FROM mutes WHERE fid = ?2) ORDER BY away, h.seen DESC LIMIT 50`)
      .bind(context.now - HERE_LINGER, viewer.fid, context.now - HERE_SECONDS),
  ];
  const here = parameters.get("here") === "1";
  if (here) {
    // Writes only when the last mark is older than HERE_EVERY, or the member's live room had closed.
    statements.push(
      db.prepare(`INSERT INTO lobby_here (fid, seen) VALUES (?1, ?2)
        ON CONFLICT (fid) DO UPDATE SET seen = excluded.seen, left = NULL
        WHERE lobby_here.seen < excluded.seen - ${HERE_EVERY} OR lobby_here.left IS NOT NULL`)
        .bind(viewer.fid, context.now),
    );
  } else {
    statements.push(...talkStatements(context, viewer));
  }
  const [linesResult, hereResult, talkResult, newestResult] = await db.batch(statements);
  const lines = (linesResult!.results as LineRow[]).reverse();
  const hereRows = hereResult!.results as ({ fid: number; typing: number; away: number } & FaceColumns)[];
  // Opening the room, the viewer is here, first, and not away.
  const opening = (fid: number) => here && fid === viewer.fid;
  const hereFids = hereRows.map((row) => row.fid).filter((fid) => !opening(fid));
  if (here) hereFids.unshift(viewer.fid);
  const away = new Set(hereRows.flatMap((row) => (row.away && !opening(row.fid) ? [row.fid] : [])));
  const typing = hereRows.filter((row) => row.fid !== viewer.fid && !row.away && row.typing > context.now - TYPING_SECONDS);
  const talking = here ? null : talkingOf(talkResult!.results as TalkLine[], (newestResult!.results as NewestLine[])[0], viewer);
  const quotedFids = lines.flatMap((line) => (line.reply_fid === null ? [] : [line.reply_fid]));
  // Who's here came with their faces. Anyone else a line names, or the viewer opening the room, is a
  // second round trip, which a quiet poll and a line from someone here never take. Those talking have
  // almost always had the room open in the last five minutes, so they're here too.
  const read = new Set(hereRows.map((row) => row.fid));
  const others = [...new Set([...lines.map((line) => line.fid), ...quotedFids, ...hereFids, ...(talking?.fids ?? [])])].filter((fid) => !read.has(fid));
  const [links, rest] = hereRows.length || others.length
    ? await Promise.all([mediaLinks(context), faces(context, others)])
    : [null, new Map<number, { username: string; avatar: string | null }>()];
  const named = new Map([
    ...(links ? buildFaces(hereRows.flatMap((row) => faceOf(row.fid, row)), links) : []),
    ...rest,
  ]);
  const talk = talking && talkOf(talking, named);
  const response = json({
    lines: lines.flatMap((line) => lineOf(line, named, seconds) ?? []),
    here: hereFids.flatMap((fid) => {
      const face = named.get(fid);
      return face ? [{ fid, username: face.username, avatar: face.avatar, ...(away.has(fid) ? { away: true } : {}) }] : [];
    }),
    typing: typing.flatMap((row) => {
      const face = named.get(row.fid);
      return face ? [{ fid: row.fid, username: face.username, avatar: face.avatar, until: row.typing + TYPING_SECONDS }] : [];
    }),
    ...(talk ? { talk } : {}),
  });
  response.headers.set("cache-control", "no-store");
  return response;
}

/** A line in the last TALK_SECONDS, as `lobby_talk` holds it. */
interface TalkLine {
  id: number;
  fid: number;
  time: number;
}

/** The newest of them, with its words. */
interface NewestLine {
  fid: number;
  text: string;
}

/**
 * Home's read of who's talking: the last TALK_SECONDS' lines, without anyone the viewer muted, read from
 * `lobby_talk` alone, so a busy five minutes costs a row a line, and the newest of them with its words.
 * A line with a `kind` is never sent, as in reads.
 */
function talkStatements(context: Context, viewer: Viewer) {
  const window = "l.time > ?1 AND l.kind IS NULL AND l.fid NOT IN (SELECT muted FROM mutes WHERE fid = ?2)";
  return [
    context.db.prepare(`SELECT l.id, l.fid, l.time FROM lobby l INDEXED BY lobby_talk WHERE ${window}`)
      .bind(context.now - TALK_SECONDS, viewer.fid),
    context.db.prepare(`SELECT l.fid, l.text FROM lobby l INDEXED BY lobby_talk WHERE ${window} ORDER BY l.time DESC LIMIT 1`)
      .bind(context.now - TALK_SECONDS, viewer.fid),
  ];
}

/**
 * Two or more members talking, the viewer not among them: when the window's oldest line was said, the
 * first three of them, most recent first, and the newest line. Null otherwise.
 */
function talkingOf(lines: TalkLine[], newest: NewestLine | undefined, viewer: Viewer) {
  const latest = new Map<number, number>();
  for (const line of lines) latest.set(line.fid, Math.max(latest.get(line.fid) ?? 0, line.id));
  if (!newest || latest.size < 2 || latest.has(viewer.fid)) return null;
  // The quoted line's author leads, so two lines in the same second never name one person first and quote the other.
  const ranked = [...latest].sort((a, b) => b[1] - a[1]).map(([fid]) => fid);
  const fids = [newest.fid, ...ranked.filter((fid) => fid !== newest.fid)].slice(0, 3);
  return { since: Math.min(...lines.map((line) => line.time)), fids, newest };
}

/** `talk` in Home's read, as docs/NETWORK.md has it, or null when fewer than two of those talking are still members. */
function talkOf(talking: NonNullable<ReturnType<typeof talkingOf>>, named: Map<number, { username: string; avatar: string | null }>) {
  const people = talking.fids.flatMap((fid) => {
    const face = named.get(fid);
    return face ? [{ fid, username: face.username, avatar: face.avatar }] : [];
  });
  const author = named.get(talking.newest.fid);
  if (people.length < 2 || !author) return null;
  return { since: talking.since, people, line: { fid: talking.newest.fid, username: author.username, text: talking.newest.text } };
}

/**
 * POST /lobby: `{ "text", "reply" }`, one line of up to 280 characters, kept for 24 hours, answering
 * the line `reply` names, if any. Line breaks become spaces. A reply to a line that has gone goes as a
 * plain line. The speaker stops showing as typing. Answers the line as GET /lobby sends it, to the same app.
 * Behind the answer, members who chose Lobby alerts hear of a conversation (push.ts, notifyLobbyTalk).
 */
export async function say(context: Context, viewer: Viewer, request: Request) {
  await requireLobby(context);
  const body = await readJSON(request, 4 * 1024);
  if (typeof body.text !== "string") throw badRequest("text should be the line.");
  const reply = body.reply ?? null;
  if (reply !== null && !(Number.isSafeInteger(reply) && (reply as number) > 0)) throw badRequest("reply should be a line's id.");
  const text = body.text.replace(/[\r\n\u2028\u2029]+/g, " ").replace(/\p{Cc}/gu, "").trim();
  if (!text) throw badRequest("Say something first.");
  if (characterCount(text) > MAX_LOBBY_CHARACTERS) throw badRequest("That line is over 280 characters.");
  if (reversesText(text) || hasStrayMarks(text)) throw badRequest("A line can't have characters that reverse or hide text.");
  const seconds = lasts(request);
  const db = context.db;
  // The line it answers, while that's still there for this app: the insert keeps its id, and the answer
  // quotes it. The speaker's face and the quoted line's come in the same batch, for the answer.
  const statements = [
    db.prepare(`INSERT INTO lobby (fid, time, text, reply) VALUES (?1, ?2, ?3, (SELECT id FROM lobby WHERE id = ?4 AND time > ?5))
      RETURNING id`).bind(viewer.fid, context.now, text, reply, context.now - seconds),
    db.prepare("UPDATE lobby_here SET typing = 0 WHERE fid = ? AND typing > 0").bind(viewer.fid),
    facesStatement(context, [viewer.fid]),
  ];
  if (reply !== null) {
    statements.push(db.prepare(`SELECT l.id AS reply_id, l.fid AS reply_fid, l.text AS reply_text, ${FACE_COLUMNS}
      FROM lobby l LEFT JOIN members m ON m.fid = l.fid WHERE l.id = ? AND l.time > ?`)
      .bind(reply, context.now - seconds));
  }
  const [[inserted, , speaker, quotedResult], links] = await Promise.all([db.batch(statements), mediaLinks(context)]);
  const id = (inserted!.results as { id: number }[])[0]!.id;
  const found = (quotedResult?.results as (Pick<LineRow, "reply_id" | "reply_fid" | "reply_text"> & FaceColumns)[] | undefined)?.[0];
  const quoted = found && { reply_id: found.reply_id, reply_fid: found.reply_fid, reply_text: found.reply_text };
  // Everyone with the room open reads now, rather than at their next read. After the answer, not before it.
  context.waitUntil(pokeLobby(context));
  notifyLobbyTalk(context, { fid: viewer.fid, text });
  const row: LineRow = { id, fid: viewer.fid, time: context.now, text, reply_id: null, reply_fid: null, reply_text: null, ...quoted };
  const named = buildFaces([...(speaker!.results as MemberFace[]), ...(found?.reply_fid ? faceOf(found.reply_fid, found) : [])], links);
  return json(lineOf(row, named, seconds) ?? { id, fid: viewer.fid, username: "", avatar: null, time: context.now, text, ends: context.now + seconds }, 201);
}

/**
 * POST /lobby/typing: the viewer is typing a line. They show as typing to the others in the room for
 * TYPING_SECONDS, or until their line comes, and the room is told to read. Typing means the room is open,
 * so it ends being away. Written at most every TYPING_EVERY seconds, or when they were away; the room
 * isn't told when nothing was. Answers 204.
 */
export async function typing(context: Context, viewer: Viewer) {
  await requireLobby(context);
  const result = await context.db
    .prepare(`INSERT INTO lobby_here (fid, seen, typing) VALUES (?1, ?2, ?2)
      ON CONFLICT (fid) DO UPDATE SET typing = excluded.typing, left = NULL
      WHERE lobby_here.typing < excluded.typing - ${TYPING_EVERY} OR lobby_here.left IS NOT NULL`)
    .bind(viewer.fid, context.now)
    .run();
  if (result.meta.changes > 0) context.waitUntil(pokeLobby(context));
  return noContent();
}

/**
 * GET /lobby/live: a WebSocket that says "new" whenever the room changes, for an app with the room open
 * (lobby-hub.ts). The app reads GET /lobby when told, so this sends nothing a read wouldn't. 404 on a
 * network without the Lobby or the hub; 426 to anything but a WebSocket upgrade.
 */
export async function live(context: Context, viewer: Viewer, request: Request) {
  await requireLobby(context);
  return openSocket(context, viewer, request, new URL(request.url).searchParams.get("scope") === "feed" ? "feed" : "lobby");
}

/** A socket at the hub for `viewer`, on `scope`. Chats use it too, whether or not the Lobby is on (chats.ts). */
export function openSocket(context: Context, viewer: Viewer, request: Request, scope: "lobby" | "feed" | "chats") {
  const hub = context.env.LOBBY_HUB;
  if (!hub) throw notFound();
  if (request.headers.get("upgrade")?.toLowerCase() !== "websocket") throw new HttpError(426, "Ask for a WebSocket.");
  const address = `https://lobby/live?fid=${viewer.fid}&until=${context.now + LIVE_SECONDS}&scope=${scope}`;
  return hub.get(hub.idFromName("lobby")).fetch(address, { headers: { upgrade: "websocket" } });
}

/** Tells the live room it changed. Quiet when it fails: apps read every 20 seconds besides. */
export async function pokeLobby(context: Context) {
  const hub = context.env.LOBBY_HUB;
  if (!hub) return;
  try {
    await hub.get(hub.idFromName("lobby")).poke("lobby");
  } catch (error) {
    console.error(error);
  }
}

/** Tells Home feed listeners that a post, reply, story, or delete landed. Quiet when it fails: apps still poll. */
export async function pokeFeed(context: Context) {
  const hub = context.env.LOBBY_HUB;
  if (!hub) return;
  try {
    await hub.get(hub.idFromName("lobby")).poke("feed");
  } catch (error) {
    console.error(error);
  }
}

/** Tells these members' open apps that a chat of theirs has a message. Quiet when it fails: apps still poll. */
export async function pokeChats(context: Context, fids: number[]) {
  const hub = context.env.LOBBY_HUB;
  if (!hub) return;
  try {
    await hub.get(hub.idFromName("lobby")).poke("chats", fids);
  } catch (error) {
    console.error(error);
  }
}

/** The hourly job: lines past their 24 hours, presence nobody has renewed in an hour, and Lobby alerts' hours that are up. */
export function expireLobbyStatements(context: Context): D1PreparedStatement[] {
  return [
    context.db.prepare("DELETE FROM lobby WHERE time <= ?").bind(context.now - LOBBY_SECONDS),
    context.db.prepare("DELETE FROM lobby_here WHERE seen <= ?").bind(context.now - HERE_KEPT),
    context.db.prepare("DELETE FROM lobby_alerts WHERE sent <= ?").bind(context.now - LOBBY_ALERT_EVERY),
  ];
}
