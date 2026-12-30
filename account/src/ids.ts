import { base64url, fromBase64url } from "../../network/src/protocol/base64url.ts";

const encoder = new TextEncoder();

export const randomId = (bytes: number) => base64url(crypto.getRandomValues(new Uint8Array(bytes)));

/** HMAC-SHA256 of `text`, cut to 16 bytes. */
export async function mac16(key: Uint8Array, ...text: Uint8Array[]): Promise<Uint8Array> {
  const imported = await crypto.subtle.importKey("raw", key, { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const body = new Uint8Array(text.reduce((sum, part) => sum + part.length, 0));
  let at = 0;
  for (const part of text) {
    body.set(part, at);
    at += part.length;
  }
  return new Uint8Array(await crypto.subtle.sign("HMAC", imported, body)).subarray(0, 16);
}

/**
 * What one network knows an account by. It's the same there every time and different on every other
 * network, so two networks' databases can't be matched.
 */
export async function networkId(seed: string, host: string): Promise<string> {
  const key = fromBase64url(seed);
  if (key?.length !== 32) throw new Error("An account's seed is damaged.");
  return base64url(await mac16(key, encoder.encode(host)));
}

export async function sha256Hex(text: string): Promise<string> {
  const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", encoder.encode(text)));
  return Array.from(digest, (byte) => byte.toString(16).padStart(2, "0")).join("");
}

export const hex = (bytes: Uint8Array) => Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
export const unhex = (text: string) => Uint8Array.from(text.match(/../g) ?? [], (pair) => parseInt(pair, 16));

/** Whether two byte strings are the same, in time that doesn't depend on where they differ. */
export function sameBytes(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) return false;
  let difference = 0;
  for (let index = 0; index < a.length; index++) difference |= a[index]! ^ b[index]!;
  return difference === 0;
}
