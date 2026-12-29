import type { Environment } from "./apns";

/** The network sends 40 notes per call and the relay sends 40 to Apple per call: a free Worker makes at most 50 outside requests a run. */
export const MAX_NOTES = 40;
/** Per handle, so one network can't flood a phone. */
export const NOTES_PER_HOUR = 60;
/** A handle nobody sent to or refreshed for this long goes in the daily cleanup. */
export const UNUSED_DAYS = 60;
/** New handles a day from one address (an IPv6 address by its /64). A phone makes one per network it joins. */
export const REGISTRATIONS_PER_DAY = 100;
/** The sealed note is under 3 KB, so Apple's payload stays inside its 4 KB with the handle and fallback text. */
export const MAX_SEALED = 3072;
/** Apple's limit for `apns-collapse-id`. */
const MAX_COLLAPSE = 64;

/** 16 random bytes, base64url. */
export const HANDLE = /^[A-Za-z0-9_-]{22}$/;
/** 32 random bytes, base64url. */
export const SECRET = /^[A-Za-z0-9_-]{43}$/;
/** A device token in hex. Apple's are 32 bytes today and may grow, so up to 100. */
const TOKEN = /^(?:[0-9a-f]{2}){32,100}$/;
const SEALED = new RegExp(`^[A-Za-z0-9_-]{1,${MAX_SEALED}}$`);
/** URL-safe (RFC 3986's unreserved characters), so it passes through a header untouched. */
const COLLAPSE = new RegExp(`^[A-Za-z0-9._~-]{1,${MAX_COLLAPSE}}$`);

export interface Registration {
  token: string;
  env: Environment;
  app: string;
}

export interface Note {
  handle: string;
  sealed: string;
  /** Opaque. The network computes it, the relay passes it to Apple as `apns-collapse-id`, and never reads it. */
  collapse?: string;
}

const isObject = (value: unknown): value is Record<string, unknown> =>
  typeof value === "object" && value !== null && !Array.isArray(value);

/** Lowercase hex, or null. */
export function deviceToken(value: unknown) {
  if (typeof value !== "string") return null;
  const token = value.toLowerCase();
  return TOKEN.test(token) ? token : null;
}

/** The bundle IDs the relay sends for, from the `APPS` setting. */
export function allowedApps(setting: string | undefined) {
  return new Set((setting ?? "").split(",").map((app) => app.trim()).filter(Boolean));
}

export function parseRegistration(body: unknown, apps: Set<string>): Registration | null {
  if (!isObject(body)) return null;
  const token = deviceToken(body.token);
  const env = body.env === "sandbox" || body.env === "production" ? body.env : null;
  const app = typeof body.app === "string" && apps.has(body.app) ? body.app : null;
  return token && env && app ? { token, env, app } : null;
}

type NotesResult = { notes: Note[] } | { error: string };

export function parseNotes(body: unknown): NotesResult {
  if (!isObject(body) || !Array.isArray(body.notes)) return { error: "Invalid request." };
  if (body.notes.length > MAX_NOTES) return { error: `At most ${MAX_NOTES} notes.` };
  const notes: Note[] = [];
  for (const note of body.notes as unknown[]) {
    if (!isObject(note)) return { error: "Invalid note." };
    const { handle, sealed, collapse } = note;
    if (typeof handle !== "string" || !HANDLE.test(handle)) return { error: "Invalid handle." };
    if (typeof sealed !== "string" || !SEALED.test(sealed)) return { error: "Invalid sealed note." };
    if (collapse !== undefined && (typeof collapse !== "string" || !COLLAPSE.test(collapse))) {
      return { error: "Invalid collapse." };
    }
    notes.push(collapse === undefined ? { handle, sealed } : { handle, sealed, collapse });
  }
  return { notes };
}
