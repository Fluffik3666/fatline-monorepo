/**
 * The push relay's HTTP helpers: JSON answers, a body read to a limit, the address a rate limit counts by,
 * and HTTPS only. The network Worker has its own (network/src/server/http.ts, transport.ts).
 */

/** Worker requests only. The relay sends no cookies and lets no other site read it. */
export const BASE_HEADERS = { "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff" };

export function json(body: object, status: number, headers: Record<string, string> = {}) {
  return Response.json(body, { status, headers: { ...BASE_HEADERS, ...headers } });
}

export const fail = (message: string, status: number, headers?: Record<string, string>) => json({ message }, status, headers);

/** The request's body, or null past `limit` bytes, whatever its Content-Length says. */
export async function readLimited(request: Request, limit: number) {
  const declared = Number(request.headers.get("content-length") ?? 0);
  if (declared > limit) return null;
  if (!request.body) return new Uint8Array();
  const reader = request.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    total += value.length;
    if (total > limit) {
      await reader.cancel();
      return null;
    }
    chunks.push(value);
  }
  const bytes = new Uint8Array(total);
  let at = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, at);
    at += chunk.length;
  }
  return bytes;
}

/** Someone with one IPv6 address usually controls its whole /64, so that's the unit to limit. */
export function rateLimitKey(ip: string) {
  if (!ip.includes(":")) return ip;
  if (/^::ffff:\d+\.\d+\.\d+\.\d+$/i.test(ip)) return ip.slice(7);
  const [head = "", tail] = ip.split("::");
  const left = head ? head.split(":") : [];
  const right = tail ? tail.split(":") : [];
  const groups = tail === undefined ? left : [...left, ...Array<string>(Math.max(0, 8 - left.length - right.length)).fill("0"), ...right];
  return groups.slice(0, 4).map((group) => group.toLowerCase().replace(/^0+(?=.)/, "")).join(":");
}

/** `wrangler dev` answers on this computer over plain HTTP. */
const LOCAL = /^(localhost|127\.0\.0\.1|\[::1\])$/;

/**
 * HTTPS only, except on this computer. A plain HTTP request is refused before anything is checked or
 * forwarded, so a client pointed at http:// fails instead of sending an invite code, a secret or a
 * device token in the clear every time. The network Worker's rule (`network/src/server/transport.ts`),
 * minus its page redirects: nothing here is a page.
 */
export function insecure(request: Request) {
  const url = new URL(request.url);
  if (url.protocol !== "http:" || LOCAL.test(url.hostname)) return null;
  return fail("This server only answers over HTTPS.", 403);
}

/** Answers over HTTPS tell browsers to use nothing else for a year. */
export function secured(request: Request, response: Response) {
  if (new URL(request.url).protocol !== "https:") return response;
  const answer = new Response(response.body, response);
  answer.headers.set("Strict-Transport-Security", "max-age=31536000");
  return answer;
}
