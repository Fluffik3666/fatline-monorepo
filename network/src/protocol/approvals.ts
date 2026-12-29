import { toHex } from "./protobuf.ts";

/** What a device key signs to approve a network key for one network. */
export function networkKeyText(host: string, fid: number, networkKey: Uint8Array, issued: number, pq?: Uint8Array): string {
  const lines = ["Fatline network key", `network: ${host}`, `fid: ${fid}`, `key: ${toHex(networkKey)}`];
  if (pq) lines.push(`pq: ${toHex(pq)}`);
  lines.push(`issued: ${issued}`);
  return lines.join("\n");
}

/** What a network key signs to get a session token. The nonce is 16 random bytes, so no two sign-ins sign the same text. */
export function sessionText(host: string, fid: number, issued: number, nonce: string): string {
  return ["Fatline session", `network: ${host}`, `fid: ${fid}`, `issued: ${issued}`, `nonce: ${nonce}`].join("\n");
}

/**
 * What a network key signs to ask whether a device has approved it yet, and for whom. A browser's key
 * is approved by a phone, so the browser has to ask before it can sign in (docs/NETWORK.md, Browsers).
 */
export function linkText(host: string, networkKey: Uint8Array, issued: number, nonce: string): string {
  return ["Fatline link", `network: ${host}`, `key: ${toHex(networkKey)}`, `issued: ${issued}`, `nonce: ${nonce}`].join("\n");
}

export const unixTime = (date: Date = new Date()) => Math.floor(date.getTime() / 1000);

/**
 * A network's host: the lowercase host name and any port, from an address like `friends.example.com`
 * or `https://friends.example.com`. Only HTTPS, except `http://localhost` for local testing.
 */
export function networkHost(address: string): string | null {
  const trimmed = address.trim();
  const withScheme = /^[a-z][a-z0-9+.-]*:\/\//i.test(trimmed) ? trimmed : `https://${trimmed}`;
  let url: URL;
  try {
    url = new URL(withScheme);
  } catch {
    return null;
  }
  const local = url.hostname === "localhost" || url.hostname === "127.0.0.1";
  if (url.protocol !== "https:" && !(url.protocol === "http:" && local)) return null;
  if (url.username || url.password || url.search || url.hash || (url.pathname !== "/" && url.pathname !== "")) return null;
  return url.host.toLowerCase();
}

/** The origin requests go to for a host. */
export function networkOrigin(host: string): string {
  const local = /^(localhost|127\.0\.0\.1)(:\d+)?$/.test(host);
  return `${local ? "http" : "https"}://${host}`;
}

/** What an invite code is made of. */
export const INVITE_CODE = /^[A-Za-z0-9\-._~]{1,128}$/;

/**
 * The first member number a network gives out itself: far past any older member's number, so the two
 * never meet. A member number is all an `fid` is.
 */
export const FIRST_MEMBER_NUMBER = 1_000_000_000_000;

/**
 * What a device signs with its new key to open an account on a network that keeps its own: it holds
 * the key, and asks for this name on this network.
 */
export function accountText(host: string, username: string, deviceKey: Uint8Array, issued: number, pq?: Uint8Array): string {
  const lines = ["Fatline account", `network: ${host}`, `username: ${username}`, `key: ${toHex(deviceKey)}`];
  if (pq) lines.push(`pq: ${toHex(pq)}`);
  lines.push(`issued: ${issued}`);
  return lines.join("\n");
}

/**
 * What a device signs with its key when a passkey or a welcome-back link lets it in: it holds the key,
 * and this is its answer to `request`, the passkey's challenge or the link's code.
 */
export function deviceText(host: string, deviceKey: Uint8Array, request: string, pq?: Uint8Array): string {
  const lines = ["Fatline device", `network: ${host}`, `key: ${toHex(deviceKey)}`];
  if (pq) lines.push(`pq: ${toHex(pq)}`);
  lines.push(`request: ${request}`);
  return lines.join("\n");
}

/** What both halves of a key (device or network) sign to add an ML-DSA key to it. */
export function pqKeyText(host: string, key: Uint8Array, pq: Uint8Array, issued: number): string {
  return ["Fatline pq", `network: ${host}`, `key: ${toHex(key)}`, `pq: ${toHex(pq)}`, `issued: ${issued}`].join("\n");
}

/** `CODE@host`, the way the apps already read codes. */
export function parseInvite(text: string): { code: string; host: string } | null {
  const at = text.trim().lastIndexOf("@");
  if (at <= 0) return null;
  const code = text.trim().slice(0, at);
  const host = networkHost(text.trim().slice(at + 1));
  return INVITE_CODE.test(code) && host ? { code, host } : null;
}
