import { networkOrigin } from "../protocol/approvals.ts";
import type { Context, Env, Viewer } from "./env.ts";
import { notFound, problem } from "./http.ts";
import { sizeProblem, sniff, stripMetadata } from "./imagebytes.ts";
import { logStatement, setSetting, settingValue } from "./store.ts";

/**
 * The network's picture, which the apps and the invite page show in place of its first letter, and
 * its version for dark mode, which they show instead when the screen is dark (a white mark where the
 * main one is dark ink, say). The admin sets the main one on the Settings page. They live at
 * `network/icon` and `network/icon-dark` in the media bucket, and anyone can load them at `/icon` and
 * `/icon-dark`: they're on the invite page, which people see before they join. No page sets a dark one now. One
 * set earlier stays until the main picture changes, and goes with it.
 */

export type IconKind = "light" | "dark";

/** An invite's picture (card.ts), which has the network's picture in it, so it goes when that does. */
export const CARD_KEY = "network/card";

const SLOTS = {
  light: { key: "network/icon", setting: "icon_v" },
  dark: { key: "network/icon-dark", setting: "icon_dark_v" },
} as const;

export const MAX_ICON_BYTES = 2_000_000;

/**
 * Isolate fallback for networks created before `icon_v` was stored in `settings`, avoiding live R2
 * HEADs. Only the main picture: the dark one is newer than `icon_dark_v`, so a missing setting means
 * there's none. Cleared by `saveIcon` and `removeIcon`, which set it for this host.
 */
const legacyIcons = new Map<string, string>();

/** Test-only reset for the warm Miniflare pool; never imported by index.ts (tree-shaken in production). */
export function resetLegacyIconsForTests() {
  legacyIcons.clear();
}

/** `/icon?v=…`, where the version changes with the picture, or null when there's none. */
export async function iconPath(context: Context): Promise<string | null> {
  if (!context.env.MEDIA) return null;
  const stored = await settingValue(context, "icon_v");
  if (stored === "none") return null;
  if (stored) return `/icon?v=${encodeURIComponent(stored)}`;

  let version = legacyIcons.get(context.host);
  if (version === undefined) {
    const object = await context.env.MEDIA.head(SLOTS.light.key);
    version = object ? (object.httpEtag.replace(/\W/g, "").slice(0, 16) || "1") : "none";
    legacyIcons.set(context.host, version);
    if (context.env.COST_HEADERS !== "1") {
      context.waitUntil(
        context.env.DB.prepare("INSERT INTO settings (key, value) VALUES ('icon_v', ?) ON CONFLICT (key) DO NOTHING").bind(version).run(),
      );
    }
  }
  return version === "none" ? null : `/icon?v=${encodeURIComponent(version)}`;
}

/** `/icon-dark?v=…`, or null when there's no dark mode picture, or no main picture for it to stand in for. */
export async function iconDarkPath(context: Context): Promise<string | null> {
  if (!context.env.MEDIA) return null;
  const stored = await settingValue(context, SLOTS.dark.setting);
  if (!stored || stored === "none") return null;
  return (await iconPath(context)) && `/icon-dark?v=${encodeURIComponent(stored)}`;
}

/** The full links answers carry, or null: `icon`, and `iconDark` for dark mode. */
export async function iconLinks(context: Context): Promise<{ icon: string | null; iconDark: string | null }> {
  const [light, dark] = await Promise.all([iconPath(context), iconDarkPath(context)]);
  const origin = networkOrigin(context.host);
  return { icon: light && `${origin}${light}`, iconDark: dark && `${origin}${dark}` };
}

/** GET /icon and /icon-dark. A versioned link never changes, so it can be kept for a year. */
export async function serveIcon(env: Env, request: Request, kind: IconKind = "light"): Promise<Response> {
  const object = await env.MEDIA?.get(SLOTS[kind].key);
  if (!object) throw notFound();
  const versioned = new URL(request.url).searchParams.has("v");
  return new Response(request.method === "HEAD" ? null : object.body, {
    headers: {
      "content-type": object.httpMetadata?.contentType ?? "image/png",
      "content-length": String(object.size),
      etag: object.httpEtag,
      "cache-control": versioned ? "public, max-age=31536000, immutable" : "public, max-age=300",
      "x-content-type-options": "nosniff",
    },
  });
}

/** Sets the picture from an uploaded JPEG, PNG, or GIF, without its metadata. A dark one made for the old picture goes. */
export async function saveIcon(context: Context, viewer: Viewer, file: unknown) {
  if (!context.env.MEDIA) throw problem("no-storage");
  if (!(file instanceof File) || file.size === 0) throw problem("no-picture");
  if (file.size > MAX_ICON_BYTES) throw problem("picture-too-large");
  const bytes = new Uint8Array(await file.arrayBuffer());
  const image = sniff(bytes);
  if (!image) throw problem("not-an-image");
  if (Math.min(image.width, image.height) < 32) throw problem("picture-too-small");
  const tooBig = sizeProblem(bytes, image);
  if (tooBig) throw problem(tooBig);
  const cleaned = stripMetadata(bytes, image.type);
  if (!cleaned) throw problem("not-an-image");
  const object = await context.env.MEDIA.put(SLOTS.light.key, cleaned, { httpMetadata: { contentType: image.type } });
  await context.env.MEDIA.delete(SLOTS.dark.key);
  const version = `${object?.httpEtag.replace(/\W/g, "").slice(0, 12) || "v"}${context.now}`;
  legacyIcons.set(context.host, version);
  await context.db.batch([
    setSetting(context, SLOTS.light.setting, version),
    setSetting(context, SLOTS.dark.setting, "none"),
    logStatement(context, viewer.fid, "changed the picture", {}),
  ]);
}

/** Removes the picture, and a dark one with it. */
export async function removeIcon(context: Context, viewer: Viewer) {
  await context.env.MEDIA?.delete([SLOTS.light.key, SLOTS.dark.key, CARD_KEY]);
  legacyIcons.set(context.host, "none");
  await context.db.batch([
    setSetting(context, SLOTS.light.setting, "none"),
    setSetting(context, SLOTS.dark.setting, "none"),
    logStatement(context, viewer.fid, "removed the picture", {}),
  ]);
}
