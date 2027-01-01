import { iphoneApp } from "./env.ts";
import type { Context, Env } from "./env.ts";
import { escape } from "./http.ts";
import { previewTags } from "./invite.ts";

/**
 * The web app (docs/NETWORK.md, Browsers): a network serves it from its own address, so the
 * app's requests are same-origin and its key works only here. The files are built from network/web
 * into web/dist and reach the Worker as static assets (wrangler.jsonc).
 */

/**
 * The app loads only its own files and talks only to this network: no inline script or style, nothing
 * from another origin, and no page may frame it. `blob:` is for pictures picked to post, before they upload.
 * The one other address it asks is X's oEmbed, for a card for a member's own link to a post on X
 * (web/src/lib/xcards.ts), since a browser can't read x.com's page as the apps do.
 */
export const WEB_CSP = [
  "default-src 'none'", "script-src 'self'", "style-src 'self'", "img-src 'self' blob:", "media-src 'self' blob:", "font-src 'self'", "connect-src 'self' https://publish.x.com",
  "worker-src 'self'", "manifest-src 'self'", "base-uri 'none'", "form-action 'none'", "frame-ancestors 'none'",
].join("; ");

async function asset(env: Env, request: Request, path: string, headers: Record<string, string>): Promise<Response | null> {
  // A local run before the web app is built has nothing to serve: a 404.
  if (!env.ASSETS) return null;
  const response = await env.ASSETS.fetch(new Request(new URL(path, request.url), { method: request.method === "HEAD" ? "HEAD" : "GET" }));
  if (response.status !== 200) return null;
  const answer = new Response(response.body, response);
  for (const [name, value] of Object.entries({ "x-content-type-options": "nosniff", ...headers })) answer.headers.set(name, value);
  return answer;
}

/**
 * One of the app's pages. Every one is the same document, on a computer and a phone alike, which reads
 * the address itself. Its `<head>` says where the network's iPhone app is,
 * if it has one to offer, so the app knows as it draws (web/src/lib/iphone.ts).
 */
export async function webPage(context: Context, request: Request): Promise<Response | null> {
  const app = iphoneApp(context.env);
  const page = await asset(context.env, request, "/index.html", {
    "content-type": "text/html; charset=utf-8",
    "content-security-policy": WEB_CSP,
    // Always asked for again, so a new build shows on the next visit; the service worker shows the kept one meanwhile.
    "cache-control": "no-cache",
    "referrer-policy": "no-referrer",
    "cross-origin-opener-policy": "same-origin",
  });
  return page && app ? withHead(page, `<meta name="iphone-app" content="${escape(app)}">`) : page;
}

/** The page with `tags` at the end of its `<head>`. */
async function withHead(page: Response, tags: string): Promise<Response> {
  return changed(page, (await page.text()).replace("</head>", () => `${tags}</head>`));
}

/** One of the app's files, saying `body` instead. */
function changed(file: Response, body: string): Response {
  const headers = new Headers(file.headers);
  // They described the file as it was kept.
  headers.delete("content-length");
  headers.delete("etag");
  return new Response(body, { status: file.status, headers });
}

/**
 * An invite's link, `/i/<code>`, as the web join: the app's page, on a phone too, with what a link
 * preview shows (Telegram's, Messages') in its `<head>` for a code that can let someone in. A dead or
 * made-up code gets the page as it is. `code` is as it is in the path.
 */
export async function webInvitePage(context: Context, request: Request, code: string): Promise<Response | null> {
  const [page, tags] = await Promise.all([webPage(context, request), request.method === "HEAD" ? "" : previewTags(context, code)]);
  return page && tags ? withHead(page, tags) : page;
}

/** The app's own files, named by their contents, so they never change. */
export function webFile(context: Context, request: Request, path: string): Promise<Response | null> | null {
  return asset(context.env, request, path, { "cache-control": "public, max-age=31536000, immutable" });
}

/**
 * The service worker, at the root so it can answer for the app's pages. Asked for again each time, as
 * browsers do anyway. It ends with the iPhone app's address, so a browser that keeps the page gets it
 * again when that changes: it's in the page's `<head>` (webPage).
 */
export async function webWorker(context: Context, request: Request): Promise<Response | null> {
  const app = iphoneApp(context.env);
  const worker = await asset(context.env, request, "/sw.js", { "cache-control": "no-cache", "content-security-policy": "default-src 'none'; connect-src 'self'" });
  return worker && app ? changed(worker, `${await worker.text()}\n// iphone-app: ${app}\n`) : worker;
}

/** What a phone keeps the app by on its Home Screen. Named by its address, since the network's name is its members'. */
export const webManifest = (context: Context) => new Response(JSON.stringify({
  name: context.host, short_name: context.host.split(".")[0], id: "/", start_url: "/", scope: "/", display: "standalone", background_color: "#ffffff", theme_color: "#f7f7f8",
  icons: [{ src: "/icon", sizes: "any", purpose: "any" }],
}), { headers: { "content-type": "application/manifest+json", "cache-control": "no-cache", "x-content-type-options": "nosniff" } });
