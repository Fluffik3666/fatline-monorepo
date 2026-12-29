// The service worker. It keeps the app's own document and files, so a later visit starts with no
// network at all, and each picture by its ID, since a picture's signed link changes every hour.
// Everything else (the API, the admin pages, invites) goes straight to the network, untouched.

interface FetchEventLike extends Event {
  request: Request;
  respondWith(response: Promise<Response>): void;
  waitUntil(work: Promise<unknown>): void;
}
const worker = self as unknown as {
  addEventListener(type: string, listener: (event: FetchEventLike) => void): void;
  skipWaiting(): Promise<void>;
  clients: { claim(): Promise<void> };
};

const SHELL = "fatline-shell-1";
// Keep one previous build for tabs that opened just before an update, including
// tabs still running the version that first requested signing on focus.
const MANIFEST = "/.fatline-shell-files";
const PICTURES = "fatline-pictures-1";
/** How long a picture is kept, by when the network sent it, so one that was deleted doesn't stay on this computer. */
const PICTURE_LIFE = 7 * 24 * 60 * 60 * 1000;
/** The app's own pages (never phonePage, invite links, welcome-back, or /app-signin). */
const PAGE = /^\/(?:|(?:saved|search)(?:\/p\/0x[0-9a-fA-F]{40})?|activity(?:\/p\/0x[0-9a-fA-F]{40})?|members(?:\/\d{1,16})?|settings(?:\/(?:browsers|passkeys|profile|sign-out|leave))?|p\/0x[0-9a-fA-F]{40})$/;

/** This build's files, filled in as it's built (vite.config.ts): the script, the styles, and the code loaded on first use. */
const FILES: string[] = ["__FATLINE_APP_FILES__"];

/**
 * Fetches the document and every file this build has, and keeps them alongside the last build.
 * Run once, as this worker installs: a new build is a new worker, so the document and its files are
 * always from the same one. Never caches phonePage (only the web app's own document).
 */
async function keepShell() {
  const response = await fetch("/", { cache: "no-cache" });
  if (!response.ok || !(response.headers.get("content-type") ?? "").includes("text/html")) throw new Error("No app to keep");
  const named = [...(await response.clone().text()).matchAll(/"(\/app\/[^"]+)"/g)].map((match) => match[1]!);
  if (!named.length) throw new Error("Not the web app");
  // Just after a deploy the document can still be the last build's. The browser tries this worker again later.
  if (named.some((file) => !FILES.includes(file))) throw new Error("Another build's document");
  const cache = await caches.open(SHELL);
  const files = FILES;
  const manifest = await cache.match(MANIFEST);
  // Before the first manifest, the shell contains only the last build.
  const previous: string[] = manifest ? await manifest.json() : (await cache.keys()).map((request) => new URL(request.url).pathname);
  await Promise.all(files.map(async (file) => (await cache.match(file)) ?? cache.add(file)));
  await cache.put("/", response);
  await cache.put(MANIFEST, new Response(JSON.stringify(files)));
  const keep = new Set(["/", MANIFEST, ...files, ...previous]);
  for (const request of await cache.keys()) {
    const path = new URL(request.url).pathname;
    if (!keep.has(path)) await cache.delete(request);
  }
}

/** Takes out pictures past their life. Once each time the browser starts this worker, which is often. */
let swept: Promise<void> | undefined;
async function sweepPictures(cache: Cache) {
  for (const request of await cache.keys()) {
    const kept = await cache.match(request);
    // One without a date can't be told apart from an old one.
    if (kept && !(Date.now() - Date.parse(kept.headers.get("date") ?? "") < PICTURE_LIFE)) await cache.delete(request);
  }
}

worker.addEventListener("install", (event) => event.waitUntil(keepShell().then(() => worker.skipWaiting())));
worker.addEventListener("activate", (event) => event.waitUntil(worker.clients.claim()));

worker.addEventListener("fetch", (event) => {
  const { request } = event;
  const url = new URL(request.url);
  if (request.method !== "GET" || url.origin !== location.origin) return;
  if (request.mode === "navigate" && PAGE.test(url.pathname)) {
    // The kept document at once. A newer build arrives as a newer worker, which the browser checks for on each visit.
    event.respondWith((async () => (await (await caches.open(SHELL)).match("/")) ?? fetch(request))());
  } else if (url.pathname.startsWith("/app/")) {
    event.respondWith((async () => (await (await caches.open(SHELL)).match(url.pathname)) ?? fetch(request))());
  } else if (/^\/media\/[^/]+\/(display|thumb|original|poster)$/.test(url.pathname)) {
    event.respondWith((async () => {
      const cache = await caches.open(PICTURES);
      event.waitUntil((swept ??= sweepPictures(cache).catch(() => undefined)));
      const kept = await cache.match(url.pathname);
      if (kept) return kept;
      const response = await fetch(request);
      if (response.ok) await cache.put(url.pathname, response.clone());
      return response;
    })());
  }
});
