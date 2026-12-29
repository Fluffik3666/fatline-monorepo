/**
 * HTTPS only, except on this computer. Over plain HTTP, pages move to HTTPS and everything else is
 * refused, so a token or form isn't sent in the clear a second time. Answers over HTTPS tell browsers
 * to use nothing else for a year.
 */

const LOCAL = /^(localhost|127\.0\.0\.1|\[::1\])$/;
const HSTS = "max-age=31536000";

/** The answer to a request that came over plain HTTP from elsewhere, or null when it may go on. */
export function insecure(request: Request): Response | null {
  const url = new URL(request.url);
  if (url.protocol !== "http:" || LOCAL.test(url.hostname)) return null;
  if (!url.pathname.startsWith("/api/") && (request.method === "GET" || request.method === "HEAD")) {
    url.protocol = "https:";
    return new Response(null, { status: 301, headers: { location: url.toString(), "cache-control": "no-store" } });
  }
  return Response.json(
    { message: "This network only answers over HTTPS." },
    { status: 403, headers: { "cache-control": "no-store", "x-content-type-options": "nosniff" } },
  );
}

/**
 * Adds Strict-Transport-Security to an answer sent over HTTPS, and to an API answer how long the network
 * took to make it (`Server-Timing: app;dur=…`), so the apps can tell the network's time from the trip's. A
 * Worker's clock moves only while it waits (on D1, R2, another service), so that's most of what it counts.
 */
export function secured(request: Request, response: Response, took?: number): Response {
  // A WebSocket's answer can't be copied, and a socket needs no HSTS.
  if (response.status === 101) return response;
  const url = new URL(request.url);
  const https = url.protocol === "https:";
  const timed = took !== undefined && url.pathname.startsWith("/api/");
  if (!https && !timed) return response;
  const answer = new Response(response.body, response);
  if (https) answer.headers.set("strict-transport-security", HSTS);
  if (timed) answer.headers.set("server-timing", `app;dur=${Math.max(0, Math.round(took))}`);
  return answer;
}
