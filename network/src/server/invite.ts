import { INVITE_CODE, networkOrigin } from "../protocol/approvals.ts";
import { canDraw, CARD, card, cardVersion } from "./card.ts";
import { isAdminCode } from "./env.ts";
import type { Context } from "./env.ts";
import interRegular from "./fonts/Inter-Regular.woff2";
import interSemiBold from "./fonts/Inter-SemiBold.woff2";
import { escape, notFound } from "./http.ts";
import { iconPath } from "./icon.ts";
import { liveInvite } from "./members.ts";
import { settings } from "./store.ts";

/**
 * What the server adds to an invite's link, `/i/<code>`, which opens the web join (web.ts): the tags a
 * link preview reads, and the web app's fonts, at `/i/fonts/`. The link isn't in the app links (links.ts),
 * so it always opens a web page. Loading it spends nothing, since link previews and link checkers load it
 * too; joining does.
 */

/** Fatline's public TestFlight link, where iPhones go without IPHONE_DOWNLOAD_URL. */
export const PUBLIC_IPHONE_DOWNLOAD = "https://testflight.apple.com/join/SnTSSbrE";
const FONTS: Record<string, ArrayBuffer> = { "Inter-Regular.woff2": interRegular, "Inter-SemiBold.woff2": interSemiBold };

/** One of the web app's fonts, kept for a year, or null when `file` isn't one. */
export function fontResponse(file: string): Response | null {
  const font = FONTS[file];
  if (!font) return null;
  return new Response(font, {
    headers: { "content-type": "font/woff2", "cache-control": "public, max-age=31536000, immutable", "x-content-type-options": "nosniff" },
  });
}

/**
 * What a link preview shows for an invite's link when the web app serves it, as `<meta>` tags for its
 * `<head>`: that you're invited to join the network, by name, and a picture that says so with the network's
 * own (card.ts). A name Inter can't draw here gets the network's picture by itself, where it has one. Only for a code that can let someone
 * in now, a live invite or the admin code until someone uses it (members.ts, `invite`), so a dead or
 * made-up code shows nothing of the network's. Empty otherwise. Reads the settings and the invite.
 */
export async function previewTags(context: Context, code: string): Promise<string> {
  if (!(await letsIn(context, code))) return "";
  const [{ name }, icon] = await Promise.all([settings(context), iconPath(context)]);
  const origin = networkOrigin(context.host);
  const title = `You’re invited to join ${name}`;
  const tag = (property: string, content: string) => `<meta property="${property}" content="${escape(content)}">\n`;
  if (!canDraw(name) || (icon && !context.env.IMAGES)) return tag("og:title", title) + (icon ? tag("og:image", origin + icon) : "");
  return tag("og:title", title)
    + tag("og:image", `${origin}/i/${code}/card.png?v=${await cardVersion(name, icon)}`)
    + tag("og:image:width", String(CARD.width)) + tag("og:image:height", String(CARD.height)) + tag("og:image:alt", title)
    + `<meta name="twitter:card" content="summary_large_image">\n`;
}

const letsIn = async (context: Context, code: string) =>
  INVITE_CODE.test(code) && (isAdminCode(context, code) || Boolean(await liveInvite(context, code)));

/** GET /i/<code>/card.png: the picture `previewTags` names, for the same codes, since it says the network's name. Spends nothing. */
export async function inviteCard(context: Context, request: Request, code: string): Promise<Response> {
  if (!(await letsIn(context, code))) throw notFound();
  const [{ name }, icon] = await Promise.all([settings(context), iconPath(context)]);
  const png = canDraw(name) ? await card(context, name, icon) : null;
  // The network's own picture couldn't be read into the card, so it goes by itself.
  if (!png && icon) return new Response(null, { status: 302, headers: { location: icon, "cache-control": "no-store" } });
  if (!png) throw notFound();
  return new Response(request.method === "HEAD" ? null : png, {
    headers: {
      "content-type": "image/png", "content-length": String(png.length), "cache-control": "private, max-age=3600",
      "x-content-type-options": "nosniff", "content-security-policy": "default-src 'none'",
    },
  });
}
