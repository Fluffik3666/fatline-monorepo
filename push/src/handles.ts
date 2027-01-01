import type { Environment } from "./apns";
import { SENDER_DAYS } from "./approved";
import { NOTES_PER_HOUR, REGISTRATIONS_PER_DAY, UNUSED_DAYS, type Note, type Registration } from "./wire";

/**
 * One row per handle (`migrations/`): the handle, its secret's SHA-256, the device token, the app and
 * environment, the last use, and this hour's count for the hourly limit. No log of notes.
 */
export interface Target {
  token: string;
  env: Environment;
  app: string;
}

const b64url = (bytes: Uint8Array) =>
  btoa(String.fromCharCode(...bytes)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");

const random = (size: number) => b64url(crypto.getRandomValues(new Uint8Array(size)));

export async function hashSecret(secret: string) {
  const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(secret)));
  return Array.from(digest, (byte) => byte.toString(16).padStart(2, "0")).join("");
}

/** Compares every character, so timing says nothing about how much matched. */
function same(left: string, right: string) {
  let difference = left.length ^ right.length;
  for (let index = 0; index < right.length; index++) difference |= (left.charCodeAt(index) || 0) ^ right.charCodeAt(index);
  return difference === 0;
}

const list = (count: number) => Array<string>(count).fill("?").join(", ");

export async function create(db: D1Database, registration: Registration, nowS: number) {
  const handle = random(16);
  const secret = random(32);
  await db.prepare("INSERT INTO handles (handle, secret, token, env, app, used) VALUES (?, ?, ?, ?, ?, ?)")
    .bind(handle, await hashSecret(secret), registration.token, registration.env, registration.app, nowS).run();
  return { handle, secret };
}

/** The address as stored for the daily count: a hash, so the table holds no addresses. */
async function addressKey(address: string, day: number) {
  return hashSecret(`${day}:${address}`);
}

/**
 * Counts one registration for this address today, unless it has made `REGISTRATIONS_PER_DAY`
 * already: then false, and nothing changes. One statement, so racing calls can't pass the cap
 * between them. Each handle is a row kept 60 days, so a leaked device token can't fill the table.
 */
export async function countRegistration(db: D1Database, address: string, nowS: number) {
  const day = Math.floor(nowS / 86_400);
  const row = await db.prepare(
    `INSERT INTO registrations (address, day, count) VALUES (?1, ?2, 1)
     ON CONFLICT (address, day) DO UPDATE SET count = count + 1 WHERE count < ?3 RETURNING count`)
    .bind(await addressKey(address, day), day, REGISTRATIONS_PER_DAY).first<{ count: number }>();
  return row !== null;
}

/** `missing` if there's no such handle, `refused` if the secret is wrong. */
export async function check(db: D1Database, handle: string, secret: string) {
  const row = await db.prepare("SELECT secret FROM handles WHERE handle = ?").bind(handle).first<{ secret: string }>();
  if (!row) return "missing";
  return same(await hashSecret(secret), row.secret) ? "ok" : "refused";
}

/**
 * Updates `handle`'s device token when `secret` matches, in one round trip on the happy path; checks
 * whether the handle exists only when no row matched, to distinguish 404 from 401.
 */
export async function setToken(db: D1Database, handle: string, secret: string, token: string, nowS: number): Promise<"ok" | "missing" | "refused"> {
  const updated = await db.prepare("UPDATE handles SET token = ?1, used = ?2 WHERE handle = ?3 AND secret = ?4")
    .bind(token, nowS, handle, await hashSecret(secret)).run();
  if ((updated.meta.changes ?? 0) > 0) return "ok";
  const exists = await db.prepare("SELECT 1 AS ok FROM handles WHERE handle = ?1").bind(handle).first<{ ok: number }>();
  return exists ? "refused" : "missing";
}

/**
 * Deletes `handle` when `secret` matches, in one round trip on the happy path; checks whether the
 * handle still exists only when no row was deleted, so an already-deleted handle still answers 204.
 */
export async function removeWithSecret(db: D1Database, handle: string, secret: string): Promise<"ok" | "refused"> {
  const deleted = await db.prepare("DELETE FROM handles WHERE handle = ?1 AND secret = ?2")
    .bind(handle, await hashSecret(secret)).run();
  if ((deleted.meta.changes ?? 0) > 0) return "ok";
  const exists = await db.prepare("SELECT 1 AS ok FROM handles WHERE handle = ?1").bind(handle).first<{ ok: number }>();
  return exists ? "refused" : "ok";
}

export async function remove(db: D1Database, handles: string[]) {
  if (!handles.length) return;
  await db.prepare(`DELETE FROM handles WHERE handle IN (${list(handles.length)})`).bind(...handles).run();
}

export type Claimed =
  | { status: "ok"; target: Target }
  | { status: "hourly-limit" }
  | { status: "unknown-handle" };

/**
 * Takes one of this hour's sends for each note, in order, in one transaction, so calls racing for the
 * same handle can't pass the limit between them. Allowing `sent` to step once to `NOTES_PER_HOUR + 1`
 * distinguishes an over-limit handle (`sent > NOTES_PER_HOUR`) from a missing one (no row returned)
 * without a second query.
 */
export async function claim(db: D1Database, notes: Note[], nowS: number): Promise<Claimed[]> {
  if (!notes.length) return [];
  const hour = Math.floor(nowS / 3600);
  const statement = db.prepare(
    `UPDATE handles SET
       sent = CASE WHEN hour != ?2 THEN 1 WHEN sent <= ?4 THEN sent + 1 ELSE sent END,
       hour = ?2,
       used = CASE WHEN hour != ?2 OR sent < ?4 THEN ?3 ELSE used END
     WHERE handle = ?1
     RETURNING token, env, app, sent`);
  const results = await db.batch<Target & { sent: number }>(notes.map((note) => statement.bind(note.handle, hour, nowS, NOTES_PER_HOUR)));
  return results.map((result) => {
    const row = result.results?.[0];
    if (!row) return { status: "unknown-handle" };
    if (row.sent > NOTES_PER_HOUR) return { status: "hourly-limit" };
    return { status: "ok", target: { token: row.token, env: row.env, app: row.app } };
  });
}

/** The daily cleanup: handles nothing sent to or refreshed in 60 days, past days' registration counts, and senders' counts after 30 days. */
export async function cleanup(db: D1Database, nowS: number) {
  const [handles] = await db.batch([
    db.prepare("DELETE FROM handles WHERE used < ?").bind(nowS - UNUSED_DAYS * 86_400),
    // Days before today, which no count reads again.
    db.prepare("DELETE FROM registrations WHERE day < ?").bind(Math.floor(nowS / 86_400)),
    db.prepare("DELETE FROM senders WHERE day < ?").bind(Math.floor(nowS / 86_400) - SENDER_DAYS),
  ]);
  return handles!.meta.changes ?? 0;
}
