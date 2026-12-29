/**
 * Apple's push service. HTTP/2 only, which a deployed Worker's plain `fetch` speaks. A Worker under `wrangler
 * dev` can't reach Apple, so tests use a fake.
 */

export type Fetcher = (input: Request | string | URL, init?: RequestInit) => Promise<Response>;
export type Environment = "sandbox" | "production";

const APPLE_HOSTS: Record<Environment, string> = {
  sandbox: "https://api.sandbox.push.apple.com",
  production: "https://api.push.apple.com",
};

/** What iOS shows if the notification extension can't open the note. */
const FALLBACK = { title: "Fatline", body: "Something new in a network." };

/** Apple turns down a token refreshed more often than every 20 minutes, and one older than an hour. */
const TOKEN_LIFETIME_S = 40 * 60;
const APPLE_TIMEOUT_MS = 10_000;

export interface Keys {
  /** The `.p8` file's contents, or just the base64 between its BEGIN and END lines. */
  APNS_KEY: string;
  APNS_KEY_ID: string;
  APNS_TEAM_ID: string;
}

export interface Push {
  token: string;
  env: Environment;
  app: string;
  handle: string;
  sealed: string;
  collapse?: string;
  /**
   * A note iOS hands to the app without showing anything (`POST /quiet`): Apple's background push, at
   * low priority, with no alert and no notification extension. Apple may hold or drop these.
   */
  quiet?: boolean;
}

/** `sent`, `gone` (Apple no longer knows the device token), or `failed` (anything else, not the handle's fault). */
export type Outcome = "sent" | "gone" | "failed";

/**
 * What happened to one note, with why for anything but `sent`: Apple's reason, such as `BadDeviceToken`,
 * `status-<code>` when Apple gave none, `unreachable` when Apple didn't answer, or `key` when the relay's
 * own key couldn't sign.
 */
export interface Result {
  outcome: Outcome;
  reason?: string;
}

/** Apple's reasons are short CamelCase words. Anything else is told by its status. */
const appleReason = (status: number, reason: string) => (/^[A-Za-z]{1,64}$/.test(reason) ? reason : `status-${status}`);

const b64url = (bytes: Uint8Array) =>
  btoa(String.fromCharCode(...bytes)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");

function pkcs8(key: string) {
  const body = key.replace(/\\n/g, "\n").replace(/-----[A-Z ]+-----/g, "").replace(/\s+/g, "");
  return Uint8Array.from(atob(body), (character) => character.charCodeAt(0));
}

/** The ES256 provider token, signed with WebCrypto. */
async function signProviderToken(keys: Keys, nowS: number) {
  const key = await crypto.subtle.importKey("pkcs8", pkcs8(keys.APNS_KEY), { name: "ECDSA", namedCurve: "P-256" }, false, ["sign"]);
  const part = (value: unknown) => b64url(new TextEncoder().encode(JSON.stringify(value)));
  const input = `${part({ alg: "ES256", kid: keys.APNS_KEY_ID })}.${part({ iss: keys.APNS_TEAM_ID, iat: nowS })}`;
  const signature = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, new TextEncoder().encode(input));
  return `${input}.${b64url(new Uint8Array(signature))}`;
}

let cached: { id: string; madeS: number; token: Promise<string> } | undefined;

/** One token per isolate, reused for 40 minutes. Concurrent sends share the one being signed. */
function providerToken(keys: Keys, nowS: number) {
  const id = `${keys.APNS_TEAM_ID}.${keys.APNS_KEY_ID}`;
  if (!cached || cached.id !== id || nowS - cached.madeS >= TOKEN_LIFETIME_S) {
    const token = signProviderToken(keys, nowS);
    cached = { id, madeS: nowS, token };
    token.catch(() => { if (cached?.token === token) cached = undefined; });
  }
  return cached.token;
}

/** Makes the next send sign a fresh token. */
export function forgetProviderToken() {
  cached = undefined;
}

/** Apple's answer when the device token will never work again for this app and environment. */
function isGone(status: number, reason: string) {
  return status === 410 || reason === "BadDeviceToken" || reason === "DeviceTokenNotForTopic";
}

/** One note to one device. Logs Apple's reason on failure, never the handle, token, or note. */
export async function send(push: Push, keys: Keys, nowS: number, apple: Fetcher): Promise<Result> {
  let token: string;
  try {
    token = await providerToken(keys, nowS);
  } catch (error) {
    console.error("apns_key_unusable", error instanceof Error ? error.name : "unknown");
    return { outcome: "failed", reason: "key" };
  }
  const headers: Record<string, string> = {
    authorization: `bearer ${token}`,
    "apns-topic": push.app,
    // Apple requires priority 5 for a background push, and refuses 10.
    "apns-push-type": push.quiet ? "background" : "alert",
    "apns-priority": push.quiet ? "5" : "10",
    "content-type": "application/json",
  };
  if (push.collapse) headers["apns-collapse-id"] = push.collapse;
  const aps = push.quiet ? { "content-available": 1 } : { alert: FALLBACK, "mutable-content": 1 };
  const body = JSON.stringify({ aps, h: push.handle, s: push.sealed });
  let response: Response;
  try {
    response = await apple(`${APPLE_HOSTS[push.env]}/3/device/${push.token}`, {
      method: "POST",
      headers,
      body,
      redirect: "manual",
      signal: AbortSignal.timeout(APPLE_TIMEOUT_MS),
    });
  } catch (error) {
    console.warn("apns_unreachable", error instanceof Error ? error.name : "unknown");
    return { outcome: "failed", reason: "unreachable" };
  }
  if (response.status === 200) return { outcome: "sent" };
  let reason = "";
  try {
    const answer = await response.json() as { reason?: unknown };
    if (typeof answer?.reason === "string") reason = answer.reason;
  } catch {
    // No JSON body, so the status alone decides.
  }
  if (isGone(response.status, reason)) return { outcome: "gone", reason: appleReason(response.status, reason) };
  if (reason === "ExpiredProviderToken" || reason === "InvalidProviderToken") forgetProviderToken();
  console.warn("apns_failed", response.status, reason.slice(0, 64));
  return { outcome: "failed", reason: appleReason(response.status, reason) };
}
