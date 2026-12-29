import { features, pqRequiredOn } from "./env.ts";
import type { Context } from "./env.ts";
import { HttpError } from "./http.ts";
import { settings } from "./store.ts";

/** The 426 a build without `pq` gets where it's required, naming the network, which takes a read. */
export async function updateRequired(context: Context): Promise<HttpError> {
  const { name } = await settings(context);
  return new HttpError(426, `Update Fatline to keep using ${name}. Get it at fatline.tech.`);
}

/**
 * The Mac app's version from its request, "0" for a Mac build from before the `Fatline-App` header (it
 * only says `Fatline/<build>` in its user agent), or null for anything else.
 */
export function macVersion(request: Request): string | null {
  const header = request.headers.get("fatline-app");
  if (header !== null) return /^mac\/(\d+(?:\.\d+){0,3})(?:\+[0-9A-Za-z.-]+)?$/i.exec(header.trim())?.[1] ?? null;
  return /^Fatline\/\d/.test(request.headers.get("user-agent") ?? "") ? "0" : null;
}

/** The app and build a request names in its `Fatline-App` header, such as `iphone/0.5`, or "": what errors and speed samples keep. */
export function appHeader(request: Request): string {
  const header = request.headers.get("fatline-app")?.trim() ?? "";
  return /^[a-z]{1,16}\/[0-9A-Za-z.+-]{1,24}$/i.test(header) ? header : "";
}

/**
 * Which of the apps a request comes from, by `Fatline-App` and `Fatline-Features`: "iphone" for an iPhone build
 * that sends `left-farcaster`, which says it takes the network's word on its members' devices, "iphone-old" for
 * one that doesn't; "mac-new" for a Mac app that sends it, "mac" for an older one, which doesn't; or null for
 * anything else, such as the web app, which the network serves, or a script.
 */
export type App = "iphone" | "iphone-old" | "mac" | "mac-new";

export function appOf(request: Request): App | null {
  const header = request.headers.get("fatline-app")?.trim().toLowerCase() ?? "";
  if (/^iphone\/\d/.test(header)) return features(request).has("left-farcaster") ? "iphone" : "iphone-old";
  if (macVersion(request) === null) return null;
  return features(request).has("left-farcaster") ? "mac-new" : "mac";
}

/**
 * The app a request names, when it's one every network asks to update: an iPhone build that doesn't say
 * `left-farcaster`, which would check members' keys on a blockchain and hide every post from a device a passkey
 * let in, or an older Mac app. Reads nothing. Null for anything else: an app that says it,
 * the web app, or a script.
 */
export function turnedAway(request: Request): "iphone-old" | "mac" | null {
  const app = appOf(request);
  return app === "iphone-old" || app === "mac" ? app : null;
}

/** The 426 such an app gets, naming the network, which takes a read. Builds show its text. */
export async function turnedAwayAnswer(context: Context, app: "iphone-old" | "mac"): Promise<HttpError> {
  const { name } = await settings(context);
  return new HttpError(426, app === "mac"
    ? `This Fatline for Mac has ended. Use ${name} on the web at ${context.host}.`
    : `Update Fatline to keep using ${name}.`);
}

/**
 * Whether a request is from an iPhone build older than MIN_IPHONE_BUILD, by the build in its `Fatline-App`
 * header, `iphone/<version>+<build>`. An iPhone that names no build counts as older. Reads nothing.
 */
export function tooOld(env: Context["env"], request: Request): boolean {
  if (!/^\d{1,9}$/.test(env.MIN_IPHONE_BUILD ?? "")) return false;
  const header = request.headers.get("fatline-app")?.trim() ?? "";
  if (!/^iphone\/\d/i.test(header)) return false;
  return Number(/\+(\d{1,9})$/.exec(header)?.[1] ?? 0) < Number(env.MIN_IPHONE_BUILD);
}

/**
 * With PQ_REQUIRED=on, native apps that don't say `pq` in `Fatline-Features` get 426 before a way-in
 * handler runs. The web app and scripts (`appOf` is null) pass.
 */
export async function pqUpdateRequired(context: Context, request: Request): Promise<void> {
  if (!pqRequiredOn(context.env)) return;
  if (appOf(request) !== null && !features(request).has("pq")) throw await updateRequired(context);
}
