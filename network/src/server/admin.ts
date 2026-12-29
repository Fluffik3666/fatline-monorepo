import { INVITE_CODE } from "../protocol/approvals.ts";
import { pokeFeed, pokeLobby } from "./lobby.ts";
import { deletionStatements, removalStatements, signOutStatements } from "./deletion.ts";
import { sendOutbox } from "./fatline-account.ts";
import type { Context, Viewer } from "./env.ts";
import { badRequest, booleanField, choiceField, field, HttpError, json, noContent, problem, readJSON, TEXT, textField } from "./http.ts";
import { networkOrigin } from "../protocol/approvals.ts";
import { collect } from "./media.ts";
import { FEATURES_OFF_KEY, featuresOff, logStatement, memberRow, SCREENSHOTS, setSetting, settings } from "./store.ts";

/**
 * What the admin can do, as JSON. The admin pages use the same operations. Every change
 * is written to the admin log.
 */

/** A code the admin types is at least this long, so it can't be guessed in a few tries. Made-up codes are 10. */
const MIN_CHOSEN_CODE = 8;

function fidFrom(text: string) {
  const fid = Number(text);
  if (!Number.isSafeInteger(fid) || fid < 1) throw problem("no-person");
  return fid;
}

export function requireAdmin(viewer: Viewer) {
  if (viewer.role !== "admin") throw new HttpError(403, "Only the admin can do that.");
}

/** POST /admin/members/{fid}/remove. Removing someone also blocks them until the admin unblocks them, and answers the reports of their posts. */
export async function remove(context: Context, viewer: Viewer, fidText: string) {
  const fid = fidFrom(fidText);
  if (fid === viewer.fid || fid === context.adminFid) throw problem("not-the-admin");
  const member = await memberRow(context, fid);
  if (!member) throw problem("no-member");
  await context.db.batch([
    ...removalStatements(context, fid, { block: true, by: viewer.fid, username: member.username }),
    context.db.prepare("UPDATE reports SET resolved = ? WHERE post_fid = ? AND resolved IS NULL").bind(context.now, fid),
    logStatement(context, viewer.fid, "removed", { fid, username: member.username }),
  ]);
  // Anyone in the Lobby reads now, so a removed member's lines go from their screens at once.
  context.waitUntil(pokeLobby(context));
  context.waitUntil(sendOutbox(context));
  await collect(context, fid);
  return noContent();
}

/**
 * POST /admin/members/{fid}/sign-out. Signs someone out on every device, for a lost or stolen one.
 * Their posts stay and they aren't blocked: a welcome-back link from the admin lets them in again.
 */
export async function signOut(context: Context, viewer: Viewer, fidText: string) {
  const fid = fidFrom(fidText);
  const member = await memberRow(context, fid);
  if (!member) throw problem("no-member");
  // The admin has no phrase to come back with, and nobody else can make them a link: signing themselves
  // out is done with one in hand (welcomeback.ts, `signOut`).
  if (fid === context.adminFid) {
    throw problem("admin-needs-link");
  }
  await context.db.batch([
    ...signOutStatements(context, fid),
    logStatement(context, viewer.fid, "signed out", { fid, username: member.username }),
  ]);
  context.waitUntil(sendOutbox(context));
  return noContent();
}

/** POST /admin/posts/{hash}/delete. Deletes one post or reply, as its author deleting it would: a post with replies leaves a placeholder. Reports of it are answered. */
export async function deletePost(context: Context, viewer: Viewer, hashText: string) {
  const hash = hashText.toLowerCase();
  const row = await context.db.prepare("SELECT fid, deleted FROM posts WHERE hash = ?").bind(hash).first<{ fid: number; deleted: number | null }>();
  if (!row || row.deleted !== null) throw problem("no-post");
  await context.db.batch([
    ...deletionStatements(context, "hash = ?", [hash]),
    context.db.prepare("UPDATE reports SET resolved = ? WHERE post = ? AND resolved IS NULL").bind(context.now, hash),
    logStatement(context, viewer.fid, "deleted a post by", { fid: row.fid, post: hash }),
  ]);
  await collect(context);
  context.waitUntil(pokeFeed(context));
  return noContent();
}

/** GET /admin/blocks. */
export async function blocks(context: Context) {
  const rows = await context.db.prepare("SELECT fid, username, blocked FROM blocks ORDER BY blocked DESC").all();
  return json({ blocks: rows.results });
}

/** DELETE /admin/blocks/{fid}. An invite lets them in again. */
export async function unblock(context: Context, viewer: Viewer, fidText: string) {
  const fid = fidFrom(fidText);
  await context.db.batch([
    context.db.prepare("DELETE FROM blocks WHERE fid = ?").bind(fid),
    logStatement(context, viewer.fid, "unblocked", { fid }),
  ]);
  return noContent();
}

export interface InviteRow {
  code: string;
  uses_left: number | null;
  expires: number | null;
  created: number;
  used: number;
  revoked: number | null;
  /** Who it's for, as a name only the admin sees. */
  note: string | null;
  /** Whoever used it last. */
  used_by: number | null;
  /** Their username, from the members, when they're still one. */
  used_by_username?: string | null;
}

/**
 * When each member last took part: their newest post or reply still up, like, or poll vote, as
 * `last`. A member who hasn't has no row. A network that keeps posts 14 or 30 days has lost what's older.
 */
export const LAST_TOOK_PART_SQL = `SELECT fid, MAX(time) AS last FROM (
  SELECT fid, MAX(time) AS time FROM posts WHERE deleted IS NULL GROUP BY fid
  UNION ALL SELECT fid, MAX(time) FROM likes GROUP BY fid
  UNION ALL SELECT fid, MAX(time) FROM votes GROUP BY fid) GROUP BY fid`;

/** Every invite, newest first, with who used each one last. */
export const INVITES_SQL = `SELECT i.*, m.username AS used_by_username FROM invites i LEFT JOIN members m ON m.fid = i.used_by
  ORDER BY i.created DESC`;

/** An invite's link. It always opens a web page, never the app: the web join. */
export const inviteLink = (context: Context, code: string) => `${networkOrigin(context.host)}/i/${encodeURIComponent(code)}`;

const inviteJSON = (context: Context, row: InviteRow) => ({
  code: row.code, usesLeft: row.uses_left, expires: row.expires, created: row.created, used: row.used, revoked: row.revoked,
  note: row.note, usedBy: row.used_by, usedByUsername: row.used_by_username ?? null,
  link: inviteLink(context, row.code),
});

/** GET /admin/invites. */
export async function invites(context: Context) {
  const rows = await context.db.prepare(INVITES_SQL).all<InviteRow>();
  return json({ invites: rows.results.map((row) => inviteJSON(context, row)) });
}

/** A code that's easy to read aloud: no 0, O, 1, I, or L. */
function newCode() {
  const alphabet = "23456789ABCDEFGHJKMNPQRSTUVWXYZ";
  return Array.from(crypto.getRandomValues(new Uint8Array(10)), (byte) => alphabet[byte % alphabet.length]).join("");
}

/**
 * POST /admin/invites: `{ code?, uses?, expires?, note? }`. One use and no expiry unless given.
 * `uses: null` is unlimited. `note` says who it's for, for the admin's eyes. An invite is for whoever
 * has it; `for`, which once locked one to an older member's account, is ignored.
 */
export async function createInvite(context: Context, viewer: Viewer, request: Request) {
  const body = await readJSON(request);
  const code = field.optionalString(body, "code", 128);
  const uses = body.uses === null ? null : body.uses === undefined ? 1 : field.integer(body, "uses");
  const expires = body.expires === undefined || body.expires === null ? null : field.integer(body, "expires");
  const note = field.text(body, "note", TEXT.inviteNote);
  return json(inviteJSON(context, await makeInvite(context, viewer, { code, uses, expires, note })), 201);
}

/** Makes an invite code. The admin pages and the JSON route both use this. */
export async function makeInvite(
  context: Context, viewer: Viewer, options: { code?: string; uses: number | null; expires: number | null; note?: string },
) {
  const chosen = options.code?.trim();
  const code = chosen || newCode();
  const { uses, expires } = options;
  if (!INVITE_CODE.test(code) || (chosen && chosen.length < MIN_CHOSEN_CODE)) throw badRequest("A code is 8 to 128 characters from A-Z a-z 0-9 - . _ ~");
  if (uses !== null && uses < 1) throw badRequest("uses should be at least 1, or null for unlimited.");
  if (expires !== null && expires <= context.now) throw badRequest("expires should be in the future.");
  const note = options.note?.trim() || null;
  const added = await context.db
    .prepare(`INSERT INTO invites (code, uses_left, expires, created, created_by, note) VALUES (?, ?, ?, ?, ?, ?)
      ON CONFLICT (code) DO NOTHING`)
    .bind(code, uses, expires, context.now, viewer.fid, note)
    .run();
  if (added.meta.changes === 0) throw problem("code-exists");
  await logStatement(context, viewer.fid, "made invite code", { code, uses, expires }).run();
  return (await context.db.prepare("SELECT * FROM invites WHERE code = ?").bind(code).first<InviteRow>())!;
}

/** DELETE /admin/invites/{code}. */
export async function revokeInvite(context: Context, viewer: Viewer, code: string) {
  const changed = await context.db.prepare("UPDATE invites SET revoked = ? WHERE code = ? AND revoked IS NULL").bind(context.now, code).run();
  if (changed.meta.changes === 0) throw problem("no-code");
  await logStatement(context, viewer.fid, "revoked invite code", { code }).run();
  return noContent();
}

/** GET /admin/settings. */
export async function getSettings(context: Context) {
  return json(await settings(context));
}

/** PATCH /admin/settings: `{ name?, retention?, feedback?, screenshots?, stories?, lobby? }`. */
export async function updateSettings(context: Context, viewer: Viewer, request: Request) {
  const body = await readJSON(request);
  await changeSettings(context, viewer, {
    name: body.name, retention: body.retention, feedback: body.feedback, screenshots: body.screenshots, stories: body.stories, lobby: body.lobby,
  });
  return json(await settings(context));
}

/**
 * Changes the network's name, retention, feedback, screenshots, stories or Lobby. The admin pages and the
 * JSON route both use this.
 */
export async function changeSettings(context: Context, viewer: Viewer, change: {
  name?: unknown; retention?: unknown; feedback?: unknown; screenshots?: unknown; stories?: unknown; lobby?: unknown;
}) {
  const name = textField(change.name, "name", TEXT.networkName)?.trim();
  const retention = choiceField(change.retention, "retention", ["14 days", "30 days", "forever"] as const);
  const feedback = booleanField(change.feedback, "feedback");
  const screenshots = choiceField(change.screenshots, "screenshots", SCREENSHOTS);
  const stories = booleanField(change.stories, "stories");
  const lobby = booleanField(change.lobby, "lobby");
  const statements = [];
  if (name !== undefined) statements.push(setSetting(context, "name", name));
  if (retention !== undefined) statements.push(setSetting(context, "retention", retention));
  if (feedback !== undefined) statements.push(setSetting(context, "feedback", feedback ? "on" : "off"));
  if (screenshots !== undefined) statements.push(setSetting(context, "screenshots", screenshots));
  if (stories !== undefined || lobby !== undefined) {
    // Written only when it changes, so a Save that leaves both alone keeps the row unset (no read for it).
    const current = await settings(context);
    const off = featuresOff({ stories: stories ?? current.stories, lobby: lobby ?? current.lobby });
    if (off !== featuresOff({ stories: current.stories, lobby: current.lobby })) statements.push(setSetting(context, FEATURES_OFF_KEY, off));
  }
  if (statements.length) {
    await context.db.batch([...statements, logStatement(context, viewer.fid, "changed settings", { name, retention, feedback, screenshots, stories, lobby })]);
  }
}

/** GET /admin/reports. */
export async function reports(context: Context) {
  const rows = await context.db
    .prepare(`SELECT r.id, r.post, r.post_fid AS postFid, r.fid, r.note, r.created, r.resolved,
      EXISTS (SELECT 1 FROM posts p WHERE p.hash = r.post AND p.deleted IS NULL) AS here
      FROM reports r ORDER BY r.created DESC LIMIT 500`)
    .all<Record<string, unknown>>();
  return json({ reports: rows.results.map((row) => ({ ...row, here: row.here === 1 })) });
}

/** POST /admin/reports/{id}/resolve. */
export async function resolveReport(context: Context, viewer: Viewer, idText: string) {
  const id = Number(idText);
  const changed = await context.db.prepare("UPDATE reports SET resolved = ? WHERE id = ? AND resolved IS NULL").bind(context.now, id).run();
  if (changed.meta.changes === 0) throw problem("no-report");
  await logStatement(context, viewer.fid, "resolved report", { id }).run();
  return noContent();
}

/** Undo, on the admin pages: a report just answered is waiting again. */
export async function reopenReport(context: Context, viewer: Viewer, idText: string) {
  const id = Number(idText);
  const changed = await context.db.prepare("UPDATE reports SET resolved = NULL WHERE id = ? AND resolved IS NOT NULL").bind(id).run();
  if (changed.meta.changes === 0) throw problem("no-report");
  await logStatement(context, viewer.fid, "reopened report", { id }).run();
}

/** GET /admin/log. */
export async function log(context: Context) {
  const rows = await context.db.prepare("SELECT id, time, admin, action, detail FROM admin_log ORDER BY id DESC LIMIT 500")
    .all<{ id: number; time: number; admin: number | null; action: string; detail: string }>();
  return json({ entries: rows.results.map((row) => ({ ...row, detail: JSON.parse(row.detail) })) });
}

