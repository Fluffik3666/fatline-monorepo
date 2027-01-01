import { iphoneApp } from "./env.ts";
import type { Context, Env } from "./env.ts";
import { escape, hashOfScript } from "./http.ts";
import { previewTags } from "./invite.ts";
import { computerPage, OPEN_SCRIPT } from "./links.ts";

/**
 * The web app (docs/NETWORK.md, Browsers): a network serves it from its own address, so the
 * app's requests are same-origin and its key works only here. The files are built from network/web
 * into web/dist and reach the Worker as static assets (wrangler.jsonc).
 */

/** A phone or a tablet, which gets the page that points to the iPhone app instead: the web app is for computers. */
export const onPhone = (request: Request) => /Mobi|iPhone|iPad|iPod|Android/i.test(request.headers.get("user-agent") ?? "");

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
 * One of the app's pages. Every one is the same document, which reads the address itself. Null on a
 * phone, unless `phones`: a welcome-back link, which a phone without
 * Fatline may go on with here (links.ts, backPage). Its `<head>` says where the network's iPhone app is,
 * if it has one to offer, so the app knows as it draws (web/src/lib/iphone.ts).
 */
export async function webPage(context: Context, request: Request, phones = false): Promise<Response | null> {
  if (!phones && onPhone(request)) return null;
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
  const [page, tags] = await Promise.all([webPage(context, request, true), request.method === "HEAD" ? "" : previewTags(context, code)]);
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

/**
 * What a phone gets at the app's address: the network is in Fatline for iPhone, and on the web from a
 * computer. Without an app to offer (IPHONE_DOWNLOAD_URL), it only says to use a computer. Null on a computer. Reads nothing.
 */
export async function phonePage(context: Context, request: Request): Promise<Response | null> {
  if (!onPhone(request)) return null;
  const open = `fatline://open?network=${encodeURIComponent(context.host)}`;
  const get = iphoneApp(context.env);
  if (!get) return computerPage("This private network is for computers. Open this address in a computer's browser.");
  const html = `<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex"><title>Fatline</title>
<style>
:root { color-scheme: light dark; --paper: #ffffff; --ink: #1b1c1e; --outline: #d4d5d9; --action: #5e6ad2; --action-ink: #ffffff; }
@media (prefers-color-scheme: dark) { :root { --paper: #08090a; --ink: #f7f8f8; --outline: #2e2f34; } }
body { margin: 0; min-height: 100vh; display: grid; place-items: center; background: var(--paper); color: var(--ink);
  font: 14px/20px Inter, -apple-system, system-ui, sans-serif; }
main { padding: 32px; max-width: 326px; display: flex; flex-direction: column; gap: 8px; }
p { margin: 0 0 16px; }
a { height: 40px; border-radius: 6px; line-height: 40px; text-align: center; text-decoration: none; font-weight: 600; color: var(--ink);
  box-shadow: inset 0 0 0 1px var(--outline); }
a#open { background: var(--action); color: var(--action-ink); box-shadow: none; }
</style></head>
<body><main><p>On a phone, this private network is in Fatline for iPhone. On a computer, open this address in a browser.</p>
<a id="open" href="${open}">Open in Fatline</a><a href="${get.replace(/&/g, "&amp;")}">Get Fatline for iPhone</a></main>
<script>${OPEN_SCRIPT}</script>
</body></html>`;
  return new Response(html, {
    headers: {
      "content-type": "text/html; charset=utf-8",
      "cache-control": "no-store",
      "content-security-policy": `default-src 'none'; style-src 'unsafe-inline'; script-src 'sha256-${await hashOfScript(OPEN_SCRIPT)}'; frame-ancestors 'none'`,
      "x-content-type-options": "nosniff",
    },
  });
}
