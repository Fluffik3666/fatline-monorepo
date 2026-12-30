import type { Code } from "./env.ts";

/** The app API's HTTP helpers, after the push relay's (push/src/http.ts). No cookies, and no other site can read it. */

const BASE_HEADERS = { "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff" };

export function json(body: object, status = 200, headers: Record<string, string> = {}) {
  return Response.json(body, { status, headers: { ...BASE_HEADERS, ...headers } });
}

export const fail = (error: string, status: number, headers?: Record<string, string>) => json({ error }, status, headers);

const SAID: Record<Code, [status: number, error: string]> = {
  "too-late": [401, "That took too long. Try again."],
  unknown: [401, "That passkey isn't in use."],
  made: [409, "Your passkey is ready. Sign in with it."],
  refused: [401, "That passkey doesn't check out here."],
  copied: [401, "That passkey was copied. Remove it and make a new one."],
  "no-network": [403, "You're not in that network."],
  "signed-out": [401, "Use your passkey again."],
};

export function refusal(code: Code) {
  const [status, error] = SAID[code];
  return json({ error, code }, status);
}

/** The request's body, or null past `limit` bytes, whatever its Content-Length says. */
async function readLimited(request: Request, limit: number) {
  if (Number(request.headers.get("content-length") ?? 0) > limit) return null;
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

/** Requiring the type means a web page can't post here without a preflight, which this Worker never answers. */
export const isJSON = (request: Request) => /^application\/json(\s*;|$)/i.test(request.headers.get("content-type") ?? "");

/** The JSON body, or the answer to give instead. */
export async function readJSON(request: Request, limit: number): Promise<Record<string, unknown> | Response> {
  const bytes = await readLimited(request, limit);
  if (!bytes) return fail("Too large.", 413);
  try {
    const body: unknown = JSON.parse(new TextDecoder().decode(bytes));
    if (typeof body === "object" && body !== null && !Array.isArray(body)) return body as Record<string, unknown>;
  } catch {
    // Said below.
  }
  return fail("Invalid request.", 400);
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

/** HTTPS only, except `wrangler dev` on this computer. */
export function insecure(request: Request) {
  const url = new URL(request.url);
  if (url.protocol !== "http:" || /^(localhost|127\.0\.0\.1|\[::1\])$/.test(url.hostname)) return null;
  return fail("This server only answers over HTTPS.", 403);
}

export function secured(request: Request, response: Response) {
  if (new URL(request.url).protocol !== "https:") return response;
  const answer = new Response(response.body, response);
  answer.headers.set("Strict-Transport-Security", "max-age=31536000");
  return answer;
}
