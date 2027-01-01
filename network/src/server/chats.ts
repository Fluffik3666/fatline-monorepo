import {
  CHAT_PUBLIC_KEY_BYTES, CHAT_SECONDS, CHAT_WRAP_BYTES, chatID, chatMembers, MAX_CHAT_BODY_BYTES, MAX_CHAT_MEMBERS, MAX_CHAT_WRAPS,
} from "../protocol/chats.ts";
import type { ChatDevice, ChatKeys, ChatMessage, ChatMessages } from "../protocol/api.ts";
import { fromHex } from "../protocol/protobuf.ts";
import { chatKeyIsValid, chatMessageIsValid } from "../protocol/verify.ts";
import type { Context, Viewer } from "./env.ts";
import { badRequest, base64url, booleanField, field, fromBase64url, HttpError, json, noContent, notFound, problem, readBytes, readJSON } from "./http.ts";
import { checkDaily, countDaily } from "./daily.ts";
import { displayUsername } from "./identity.ts";
import { openSocket, pokeChats } from "./lobby.ts";
import { notifyChat } from "./push.ts";

/**
 * Chats (docs/NETWORK.md, Chats): messages between two or more members, sealed on the sender's device for
 * each device that may read them. This server checks who sent one and passes it on. It never has a key that
 * opens one: what it knows is who wrote to whom, when, and about how much.
 */

/** How far a signed time may be from this clock, as for every other approval. */
const CLOCK = 10 * 60;
/** Messages a read answers, at most. */
const PAGE = 50;
/** A sender's messages to one chat notify its members once in this long, well inside a relay's 60 notes an hour. */
const NOTE_EVERY = 2 * 60;
/** 160 sealed secrets and the longest body, as base64url in JSON, come to about 290 KB. */
const MAX_REQUEST_BYTES = 320 * 1024;

const KEY = /^0x[0-9a-f]{64}$/;

/** Base64url of exactly `size` bytes, or of at most it with `atMost`. */
function sealed(value: unknown, name: string, size: number, atMost = false): { text: string; bytes: Uint8Array } {
  const bytes = typeof value === "string" && value.length <= Math.ceil((size * 4) / 3) ? fromBase64url(value) : null;
  if (!bytes || (atMost ? bytes.length < 29 : bytes.length !== size)) throw badRequest(`${name} should be ${atMost ? "at most " : ""}${size} bytes as base64url.`);
  return { text: value as string, bytes };
}

function near(context: Context, time: number) {
  if (Math.abs(time - context.now) > CLOCK) throw new HttpError(401, "That was signed too long ago, or this device's clock is off.");
}

/** PUT /chats/key: the key this device's messages are sealed for from now on, signed by its network key. */
export async function setKey(context: Context, viewer: Viewer, request: Request) {
  // A browser a phone signed in runs this server's own code, which could read what it opened.
  if (viewer.browser) throw new HttpError(403, "Chats are only in the iPhone app.");
  const body = await readJSON(request);
  const key = sealed(body.chat, "chat", CHAT_PUBLIC_KEY_BYTES);
  const issued = field.integer(body, "issued");
  const signature = field.hex(body, "signature", 64);
  near(context, issued);
  if (!chatKeyIsValid(signature, context.host, viewer.fid, fromHex(viewer.networkKey)!, key.bytes, issued)) {
    throw new HttpError(401, "That signature doesn't check out.");
  }
  await context.db.prepare(`INSERT INTO chat_keys (key, fid, public, issued, signature) VALUES (?1, ?2, ?3, ?4, ?5)
      ON CONFLICT (key) DO UPDATE SET public = excluded.public, issued = excluded.issued, signature = excluded.signature
      WHERE excluded.issued >= chat_keys.issued`)
    .bind(viewer.networkKey, viewer.fid, key.text, issued, signature).run();
  return noContent();
}

/** GET /chats/keys?fids=1,2: each member's devices that can read chats, with what an app needs to check them. */
export async function keys(context: Context, request: Request) {
  const text = new URL(request.url).searchParams.get("fids") ?? "";
  if (!/^\d{1,16}(,\d{1,16}){0,15}$/.test(text)) throw badRequest(`fids should be 1 to ${MAX_CHAT_MEMBERS} member numbers.`);
  const fids = chatMembers(text.split(",").map(Number));
  const rows = await context.db.prepare(`SELECT m.fid, m.username, n.key, n.device_key, n.issued AS approved, n.signature AS approval,
        c.public, c.issued, c.signature
      FROM members m LEFT JOIN chat_keys c ON c.fid = m.fid
        LEFT JOIN network_keys n ON n.key = c.key AND n.fid = m.fid AND n.revoked IS NULL
      WHERE m.fid IN (SELECT value FROM json_each(?1)) ORDER BY m.fid, n.added`)
    .bind(JSON.stringify(fids))
    .all<{ fid: number; username: string | null; key: string | null; device_key: string; approved: number; approval: string; public: string; issued: number; signature: string }>();
  const members = new Map<number, { fid: number; username: string; devices: ChatDevice[] }>();
  for (const row of rows.results) {
    let member = members.get(row.fid);
    if (!member) members.set(row.fid, (member = { fid: row.fid, username: displayUsername(row.fid, row.username), devices: [] }));
    if (!row.key) continue;
    member.devices.push({
      key: row.key, deviceKey: row.device_key, approved: row.approved, approval: row.approval,
      chat: row.public, issued: row.issued, signature: row.signature,
    });
  }
  return json({ members: [...members.values()] } satisfies ChatKeys);
}

/**
 * POST /chats/messages: one sealed message. Its members hash to its chat, so there's nothing to set up: the
 * first message makes the chat. Sent again with the same ID, as after a lost answer, it's kept once. `quiet`
 * is the sender's word that nobody need be told, as for a reaction.
 */
export async function send(context: Context, viewer: Viewer, request: Request) {
  if (viewer.browser) throw new HttpError(403, "Chats are only in the iPhone app.");
  const body = await readJSON(request, MAX_REQUEST_BYTES);
  const given = body.members;
  if (!Array.isArray(given) || given.length < 2 || given.length > MAX_CHAT_MEMBERS || !given.every((fid) => Number.isSafeInteger(fid) && fid >= 1)) {
    throw badRequest(`members should be 2 to ${MAX_CHAT_MEMBERS} member numbers.`);
  }
  const fids = chatMembers(given as number[]);
  if (fids.length !== given.length || !fids.includes(viewer.fid)) throw badRequest("members should name each person once, and you.");
  const chat = chatID(context.host, fids);
  const id = field.hex(body, "id", 16);
  const time = field.integer(body, "time");
  const secret = field.hex(body, "secret", 32);
  const signature = field.hex(body, "signature", 64);
  const quiet = booleanField(body.quiet, "quiet") ?? false;
  // How long the network keeps it: its chat's own time, which the sender says, or 30 days.
  const keep = body.keep === undefined ? CHAT_SECONDS : field.integer(body, "keep");
  if (keep < 60 || keep > CHAT_SECONDS) throw badRequest("keep should be a minute to 30 days, in seconds.");
  const words = sealed(body.body, "body", MAX_CHAT_BODY_BYTES, true);
  const wraps = Object.entries(field.object(body, "wraps"));
  if (wraps.length < 1 || wraps.length > MAX_CHAT_WRAPS) throw badRequest(`wraps should be for 1 to ${MAX_CHAT_WRAPS} devices.`);
  for (const [key, wrap] of wraps) {
    if (!KEY.test(key)) throw badRequest("wraps should be named by network keys.");
    sealed(wrap, "Each wrap", CHAT_WRAP_BYTES);
  }
  near(context, time);
  if (!chatMessageIsValid(signature, context.host, { chat, id, fid: viewer.fid, key: viewer.networkKey, time, secret }, words.bytes)) {
    throw new HttpError(401, "That signature doesn't check out.");
  }

  const db = context.db;
  const list = JSON.stringify(fids);
  const [present, existing, devices, recent, own] = await db.batch([
    db.prepare("SELECT fid FROM members WHERE fid IN (SELECT value FROM json_each(?1))").bind(list),
    db.prepare("SELECT 1 FROM chats WHERE id = ?1").bind(chat),
    db.prepare(`SELECT key FROM network_keys WHERE fid IN (SELECT m.fid FROM members m WHERE m.fid IN (SELECT value FROM json_each(?1))) AND revoked IS NULL`).bind(list),
    db.prepare("SELECT 1 FROM chat_messages WHERE chat = ?1 AND fid = ?2 AND added > ?3 LIMIT 1").bind(chat, viewer.fid, context.now - NOTE_EVERY),
    db.prepare("SELECT device_key, issued, signature FROM network_keys WHERE key = ?1").bind(viewer.networkKey),
  ]);
  const here = new Set((present!.results as { fid: number }[]).map((row) => row.fid));
  // A chat goes on without someone who left. A new one can't start with a person who isn't here.
  if (!existing!.results.length && here.size !== fids.length) throw problem("no-member");
  const live = new Set((devices!.results as { key: string }[]).map((row) => row.key));
  const kept = Object.fromEntries(wraps.filter(([key]) => live.has(key)));
  if (!Object.keys(kept).length) throw badRequest("None of those devices can read this.");
  const approval = (own!.results as { device_key: string; issued: number; signature: string }[])[0]!;

  const results = await db.batch([
    db.prepare("INSERT INTO chats (id, members, created) VALUES (?1, ?2, ?3) ON CONFLICT (id) DO NOTHING").bind(chat, list, context.now),
    // Everyone who's still here. Someone who left and came back is a new member number, so never an old chat's.
    db.prepare("INSERT INTO chat_members (fid, chat) SELECT m.fid, ?2 FROM members m WHERE m.fid IN (SELECT value FROM json_each(?1)) ON CONFLICT DO NOTHING").bind(list, chat),
    db.prepare(`INSERT INTO chat_messages (chat, id, fid, key, time, added, secret, body, signature, sender, wraps, expires)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12) ON CONFLICT (key, id) DO NOTHING`)
      .bind(chat, id, viewer.fid, viewer.networkKey, time, context.now, secret, words.text, signature,
        JSON.stringify({ deviceKey: approval.device_key, approved: approval.issued, approval: approval.signature }), JSON.stringify(kept), context.now + keep),
    db.prepare("SELECT seq FROM chat_messages WHERE key = ?1 AND id = ?2").bind(viewer.networkKey, id),
  ]);
  const seq = (results[3]!.results as { seq: number }[])[0]!.seq;
  if (results[2]!.meta.changes > 0) {
    context.waitUntil(pokeChats(context, [...here]));
    if (!quiet && !recent!.results.length) notifyChat(context, viewer.fid, [...here].filter((fid) => fid !== viewer.fid));
  }
  return json({ seq }, 201);
}

/**
 * GET /chats/messages?after=: messages after `after` in the viewer's chats that were sealed for the device
 * asking, oldest first, without people the viewer muted. Each comes with this device's sealed secret alone.
 */
export async function messages(context: Context, viewer: Viewer, request: Request) {
  const text = new URL(request.url).searchParams.get("after") ?? "0";
  if (!/^\d{1,16}$/.test(text)) throw badRequest("after should be a message's seq.");
  // The network key came from this server's own sessions table, and is 0x and hex, so it's safe in the path.
  const path = `$."${viewer.networkKey}"`;
  const rows = await context.db.prepare(`SELECT m.seq, m.chat, c.members, m.id, m.fid, m.key, m.time, m.secret, m.body, m.signature, m.sender,
        json_extract(m.wraps, ?1) AS wrap
      FROM chat_members mine CROSS JOIN chat_messages m ON m.chat = mine.chat AND m.seq > ?2 JOIN chats c ON c.id = m.chat
      WHERE mine.fid = ?3 AND m.expires > ?4 AND json_type(m.wraps, ?1) = 'text'
        AND m.fid NOT IN (SELECT muted FROM mutes WHERE fid = ?3)
      ORDER BY m.seq LIMIT ${PAGE + 1}`)
    .bind(path, Number(text), viewer.fid, context.now)
    .all<Omit<ChatMessage, "members" | "sender"> & { members: string; sender: string }>();
  const response = json({
    messages: rows.results.slice(0, PAGE).map((row) => ({ ...row, members: JSON.parse(row.members), sender: JSON.parse(row.sender) })),
    more: rows.results.length > PAGE,
  } satisfies ChatMessages);
  response.headers.set("cache-control", "no-store");
  return response;
}

/** GET /chats/live: a WebSocket that says "new" when a chat of the viewer's has a message, and nothing else. */
export function live(context: Context, viewer: Viewer, request: Request) {
  return openSocket(context, viewer, request, "chats");
}

/** The hourly job: messages past their time, and keys of devices that have gone. */
export function expireChatStatements(context: Context): D1PreparedStatement[] {
  return [
    context.db.prepare("DELETE FROM chat_messages WHERE expires <= ?").bind(context.now),
    context.db.prepare("DELETE FROM chat_keys WHERE NOT EXISTS (SELECT 1 FROM network_keys n WHERE n.key = chat_keys.key AND n.revoked IS NULL)"),
  ];
}

/** POST /chats/{chat}/typing: the viewer is typing. Their chat's other members hear it if they're listening; nothing is kept. */
export async function typing(context: Context, viewer: Viewer, chat: string) {
  const rows = await context.db.prepare(`SELECT o.fid FROM chat_members mine JOIN chats c ON c.id = mine.chat JOIN json_each(c.members) j
      JOIN chat_members o ON o.fid = j.value AND o.chat = mine.chat
      WHERE mine.fid = ?1 AND mine.chat = ?2 AND o.fid != ?1 AND NOT EXISTS (SELECT 1 FROM mutes WHERE fid = o.fid AND muted = ?1)`)
    .bind(viewer.fid, chat).all<{ fid: number }>();
  const hub = context.env.LOBBY_HUB;
  if (hub && rows.results.length) {
    context.waitUntil(hub.get(hub.idFromName("lobby")).typing(chat, viewer.fid, rows.results.map((row) => row.fid)).catch((error: unknown) => console.error(error)));
  }
  return noContent();
}

// MARK: Sealed files

/** A sealed photo is about as large as a post's, and five minutes of speech 2 MB. */
const MAX_FILE_BYTES = 11 * 1024 * 1024;
/** Years of words. Photos and voice messages aren't in one. The app reads at most 16 MB of any answer. */
const MAX_BACKUP_BYTES = 15 * 1024 * 1024;
const MAX_BACKUP_EVERY_DAY = "That's a lot of files for one day. Try again tomorrow.";

const fileKey = (id: string) => `chats/${id}`;
const newID = () => base64url(crypto.getRandomValues(new Uint8Array(16)));

function bucket(context: Context): R2Bucket {
  if (!context.env.MEDIA) throw new HttpError(503, "This network has nowhere to keep files.");
  return context.env.MEDIA;
}

function noBrowsers(viewer: Viewer) {
  if (viewer.browser) throw new HttpError(403, "Chats are only in the iPhone app.");
}

const sealedResponse = (body: ReadableStream | null) => new Response(body, {
  headers: { "content-type": "application/octet-stream", "cache-control": "no-store", "x-content-type-options": "nosniff", "content-disposition": "attachment" },
});

/** POST /chats/files?keep=: one sealed photo or voice message, kept as long as the message it goes with. */
export async function putFile(context: Context, viewer: Viewer, request: Request) {
  noBrowsers(viewer);
  const files = bucket(context);
  const text = new URL(request.url).searchParams.get("keep") ?? String(CHAT_SECONDS);
  const keep = /^\d{1,8}$/.test(text) ? Number(text) : 0;
  if (keep < 60 || keep > CHAT_SECONDS) throw badRequest("keep should be a minute to 30 days, in seconds.");
  await checkDaily(context, viewer.fid, "chatfiles", MAX_BACKUP_EVERY_DAY);
  const bytes = await readBytes(request, MAX_FILE_BYTES);
  if (bytes.length < 29) throw badRequest("Send a sealed file.");
  const id = newID();
  // The row first: a file with no row would never be deleted, and a row with no file is harmless.
  await context.db.batch([
    context.db.prepare("INSERT INTO chat_files (id, fid, expires) VALUES (?1, ?2, ?3)").bind(id, viewer.fid, context.now + keep),
    countDaily(context, viewer.fid, "chatfiles"),
  ]);
  await files.put(fileKey(id), bytes);
  return json({ id }, 201);
}

/**
 * GET /chats/files/{id}. Any member with its ID, which is random and only in the sealed message: this server
 * can't tell whose chat a file belongs to, and what it gives opens only with the key beside the ID.
 */
export async function getFile(context: Context, id: string) {
  const files = bucket(context);
  const row = await context.db.prepare("SELECT 1 FROM chat_files WHERE id = ?1 AND expires > ?2").bind(id, context.now).first();
  const file = row && (await files.get(fileKey(id)));
  if (!file) throw notFound("That file has gone.");
  return sealedResponse(file.body);
}

/** PUT /chats/backup: the viewer's chats, sealed with a key made from a code only they have. It replaces the last. */
export async function putBackup(context: Context, viewer: Viewer, request: Request) {
  noBrowsers(viewer);
  const files = bucket(context);
  await checkDaily(context, viewer.fid, "chatfiles", MAX_BACKUP_EVERY_DAY);
  const bytes = await readBytes(request, MAX_BACKUP_BYTES);
  if (bytes.length < 29) throw badRequest("Send a sealed backup.");
  const id = newID();
  await files.put(fileKey(id), bytes);
  // The new one is in the bucket before the old one is let go, so there's always a whole one.
  await context.db.batch([
    context.db.prepare("INSERT INTO chat_files (id, fid, expires) SELECT id, fid, 0 FROM chat_backups WHERE fid = ?1").bind(viewer.fid),
    context.db.prepare(`INSERT INTO chat_backups (fid, id, bytes, made) VALUES (?1, ?2, ?3, ?4)
        ON CONFLICT (fid) DO UPDATE SET id = excluded.id, bytes = excluded.bytes, made = excluded.made`).bind(viewer.fid, id, bytes.length, context.now),
    countDaily(context, viewer.fid, "chatfiles"),
  ]);
  return noContent();
}

/** GET /chats/backup: the viewer's own, or 404. */
export async function getBackup(context: Context, viewer: Viewer) {
  noBrowsers(viewer);
  const files = bucket(context);
  const row = await context.db.prepare("SELECT id FROM chat_backups WHERE fid = ?").bind(viewer.fid).first<{ id: string }>();
  const file = row && (await files.get(fileKey(row.id)));
  if (!file) throw notFound("You have no backup here.");
  return sealedResponse(file.body);
}

/** DELETE /chats/backup. */
export async function deleteBackup(context: Context, viewer: Viewer) {
  noBrowsers(viewer);
  await context.db.batch([
    context.db.prepare("INSERT INTO chat_files (id, fid, expires) SELECT id, fid, 0 FROM chat_backups WHERE fid = ?1").bind(viewer.fid),
    context.db.prepare("DELETE FROM chat_backups WHERE fid = ?1").bind(viewer.fid),
  ]);
  return noContent();
}

/** The hourly job: files past their time leave the bucket, then their rows go. 1,000 a run; the rest wait for the next. */
export async function collectChatFiles(context: Context) {
  if (!context.env.MEDIA) return;
  const rows = await context.db.prepare("SELECT id FROM chat_files WHERE expires <= ? LIMIT 1000").bind(context.now).all<{ id: string }>();
  if (!rows.results.length) return;
  await context.env.MEDIA.delete(rows.results.map((row) => fileKey(row.id)));
  await context.db.prepare("DELETE FROM chat_files WHERE id IN (SELECT value FROM json_each(?))").bind(JSON.stringify(rows.results.map((row) => row.id))).run();
}
