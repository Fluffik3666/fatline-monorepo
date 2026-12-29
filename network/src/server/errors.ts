import { appHeader } from "./appversion.ts";
import { diagnosticsOn } from "./env.ts";
import type { Context, Viewer } from "./env.ts";
import { badRequest, noContent, readJSON } from "./http.ts";

/**
 * Errors from the apps (docs/NETWORK.md, Diagnostics), kept only with DIAGNOSTICS=on. Each time the app of a
 * member who shares diagnostics shows an error from this network, or can't read its answer, it sends one line:
 * what it said, the request, and the status. Nothing when it couldn't reach the network. The newest KEPT stay
 * in `app_errors`, for an agent with the Cloudflare account to read (client/feedback.ts); no page or app shows
 * them. `done` is when one was marked done, and null while it's new.
 */

/** Lines a day per member. Past that, the route still answers 204 and keeps nothing. */
export const DAILY_ERRORS = 100;
/** The most kept. Each new one past it takes the oldest. */
const KEPT = 1000;
const MESSAGE_CHARACTERS = 300;
const REQUEST_CHARACTERS = 120;
const DAY = 24 * 60 * 60;

/**
 * Text on one line: controls, line breaks, and characters that hide or reverse text become spaces, runs
 * of spaces become one, and past `characters` it's cut with an ellipsis. An app's error is never refused
 * for its words, only kept tidy.
 */
export function oneLine(value: unknown, characters: number): string {
  if (typeof value !== "string") return "";
  const tidy = value.replace(/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}ᅟᅠㅤﾠ]/gu, " ").replace(/\s+/g, " ").trim();
  const each = [...tidy];
  return each.length > characters ? `${each.slice(0, characters - 1).join("").trimEnd()}…` : tidy;
}

/** POST /errors: `{ "message", "request", "status" }`. Answers 204, kept or not. */
export async function reportError(context: Context, viewer: Viewer, request: Request) {
  if (!diagnosticsOn(context.env)) return noContent();
  const body = await readJSON(request, 4 * 1024);
  const message = oneLine(body.message, MESSAGE_CHARACTERS);
  if (!message) throw badRequest("message should be the error's words.");
  const requested = oneLine(body.request, REQUEST_CHARACTERS);
  const status = body.status ?? null;
  if (status !== null && !(Number.isInteger(status) && (status as number) >= 0 && (status as number) <= 999)) {
    throw badRequest("status should be a number from 0 to 999.");
  }
  const db = context.db;
  const today = await db.prepare("SELECT COUNT(*) AS n FROM app_errors WHERE fid = ? AND time > ?").bind(viewer.fid, context.now - DAY)
    .first<{ n: number }>();
  if ((today?.n ?? 0) >= DAILY_ERRORS) return noContent();
  await db.batch([
    db.prepare("INSERT INTO app_errors (fid, time, app, request, status, message) VALUES (?, ?, ?, ?, ?, ?)")
      .bind(viewer.fid, context.now, appHeader(request), requested, status, message),
    // Ids only grow while the newest is kept, so this reads only what it deletes.
    db.prepare(`DELETE FROM app_errors WHERE id <= (SELECT MAX(id) FROM app_errors) - ${KEPT}`),
  ]);
  return noContent();
}
