import { base64url } from "../../network/src/protocol/base64url.ts";
import type { Env } from "./env.ts";
import { mac16, sameBytes } from "./ids.ts";

/**
 * A challenge is the service's own, as a network's is (network/src/server/passkeys.ts): 16 random bytes,
 * when it ends, and a MAC over both with what it's for, so nothing is kept until it's answered. It's good
 * once: an answer that checks out goes in `used`.
 */

export const CHALLENGE_LIFE = 5 * 60;

export type Purpose = "signin" | "join" | "link";

/** What a challenge can be for. None of the fields can hold a space, so no two of these read the same. */
export const words = {
  /** A new passkey, made on a network's page. */
  create: (host: string, deviceKey: string, account: string, username: string) => `create ${host} ${deviceKey} ${account} ${username}`,
  /** A passkey used on a network's page. */
  get: (host: string, deviceKey: string, purpose: Purpose) => `get ${host} ${deviceKey} ${purpose}`,
  /** The app making a passkey for an existing member. */
  appCreate: (account: string, name: string) => `app-create ${account} ${name}`,
  /** The app using the passkey. */
  appGet: () => "app-get",
};

const encoder = new TextEncoder();

function seal(env: Env, what: string, body: Uint8Array): Promise<Uint8Array> {
  // Without this, a missing secret would seal with a key anyone could guess.
  if (typeof env.CHALLENGE_SECRET !== "string" || env.CHALLENGE_SECRET.length < 32) throw new Error("CHALLENGE_SECRET isn't set.");
  return mac16(encoder.encode(env.CHALLENGE_SECRET), encoder.encode(`Fatline account ${what}\n`), body);
}

/** A challenge for `what`: 36 bytes. */
export async function mint(env: Env, what: string, now: number): Promise<Uint8Array> {
  const challenge = new Uint8Array(36);
  crypto.getRandomValues(challenge.subarray(0, 16));
  new DataView(challenge.buffer).setUint32(16, now + CHALLENGE_LIFE);
  challenge.set(await seal(env, what, challenge.subarray(0, 20)), 20);
  return challenge;
}

const ends = (challenge: Uint8Array) => new DataView(challenge.buffer, challenge.byteOffset, 20).getUint32(16);

/** Whether `challenge` is one given out here for `what`, however long ago. Reads no database. */
export async function isOurs(env: Env, challenge: Uint8Array | null, what: string): Promise<boolean> {
  return challenge?.length === 36 && sameBytes(challenge.subarray(20), await seal(env, what, challenge.subarray(0, 20)));
}

/** Whether a challenge that is ours can still be answered. */
export const isLive = (challenge: Uint8Array, now: number) => ends(challenge) >= now;

/** Takes the challenge out of use, as the statement that does it: it changes a row only the first time. */
export function spending(env: Env, challenge: Uint8Array) {
  return env.DB.prepare("INSERT INTO used (key, expires) VALUES (?, ?) ON CONFLICT (key) DO NOTHING")
    .bind(`challenge ${base64url(challenge)}`, ends(challenge));
}
