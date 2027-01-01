import { expand, extract } from "@noble/hashes/hkdf.js";
import { sha256, sha512 } from "@noble/hashes/sha2.js";
import { ml_kem768_x25519 as xwing } from "@noble/post-quantum/hybrid.js";
import { base64url, fromBase64url } from "./base64url.ts";
import { CHAT_PUBLIC_KEY_BYTES, CHAT_WRAP_BYTES, chatID, chatKeyText, chatMembers, chatMessageText, MAX_CHAT_BODY_BYTES } from "./chats.ts";
import type { ChatDevice, ChatMessage } from "./api.ts";
import { fromHex, toHex } from "./protobuf.ts";
import { chatKeyIsValid, chatMessageIsValid, networkApprovalIsValid } from "./verify.ts";

/**
 * Sealing and opening chats in the web app, byte for byte as the iPhone app's ChatCrypto.swift does with
 * CryptoKit (docs/NETWORK.md, Chats). HPKE here is RFC 9180's base mode, one message a context, over X-Wing,
 * HKDF-SHA256 and AES-256-GCM; test/chat-seal.test.ts checks it both ways against what CryptoKit made. The
 * server never imports this.
 */

const encoder = new TextEncoder();
const utf8 = (text: string) => encoder.encode(text);
const EMPTY = new Uint8Array();
const join = (...parts: Uint8Array[]) => {
  const out = new Uint8Array(parts.reduce((total, part) => total + part.length, 0));
  let at = 0;
  for (const part of parts) { out.set(part, at); at += part.length; }
  return out;
};
const own = (bytes: Uint8Array) => new Uint8Array(bytes) as Uint8Array<ArrayBuffer>;

// MARK: HPKE

/** "HPKE", then X-Wing (0x647a), HKDF-SHA256 (1) and AES-256-GCM (2). */
const SUITE = join(utf8("HPKE"), new Uint8Array([0x64, 0x7a, 0, 1, 0, 2]));
const VERSION = utf8("HPKE-v1");
const ENCAPSULATION = 1120;
const labeledExtract = (salt: Uint8Array, label: string, ikm: Uint8Array) => extract(sha256, join(VERSION, SUITE, utf8(label), ikm), salt);
const labeledExpand = (key: Uint8Array, label: string, info: Uint8Array, length: number) =>
  expand(sha256, key, join(new Uint8Array([length >> 8, length & 255]), VERSION, SUITE, utf8(label), info), length);

function schedule(shared: Uint8Array, info: Uint8Array) {
  const context = join(new Uint8Array([0]), labeledExtract(EMPTY, "psk_id_hash", EMPTY), labeledExtract(EMPTY, "info_hash", info));
  const secret = labeledExtract(shared, "secret", EMPTY);
  return { key: labeledExpand(secret, "key", context, 32), nonce: labeledExpand(secret, "base_nonce", context, 12) };
}

async function gcm(way: "encrypt" | "decrypt", key: Uint8Array, nonce: Uint8Array, data: Uint8Array, additionalData: Uint8Array = EMPTY) {
  const aes = await crypto.subtle.importKey("raw", own(key), "AES-GCM", false, [way]);
  return new Uint8Array(await crypto.subtle[way]({ name: "AES-GCM", iv: own(nonce), additionalData: own(additionalData) }, aes, own(data)));
}

async function wrapFor(publicKey: Uint8Array, info: Uint8Array, secret: Uint8Array) {
  const { cipherText, sharedSecret } = xwing.encapsulate(publicKey);
  const { key, nonce } = schedule(sharedSecret, info);
  return join(cipherText, await gcm("encrypt", key, nonce, secret));
}

async function unwrap(seed: Uint8Array, info: Uint8Array, wrap: Uint8Array): Promise<Uint8Array | null> {
  try {
    const { key, nonce } = schedule(xwing.decapsulate(wrap.subarray(0, ENCAPSULATION), xwing.keygen(seed).secretKey), info);
    return await gcm("decrypt", key, nonce, wrap.subarray(ENCAPSULATION));
  } catch {
    return null;
  }
}

// MARK: Keys

/** The key this browser's messages are sealed for, as the iPhone keeps one: a 32-byte seed, new each week. */
export interface ChatKey { seed: Uint8Array; publicKey: Uint8Array; made: number }
const ROTATION = 7 * 86400;
const KEPT = ROTATION + 31 * 86400;

export function newChatKey(now: number): ChatKey {
  const seed = crypto.getRandomValues(new Uint8Array(32));
  return { seed, publicKey: xwing.keygen(seed).publicKey, made: now };
}

/** The keys to hold now, newest first, and whether the first is new. */
export function rotated(keys: ChatKey[], now: number): { keys: ChatKey[]; isNew: boolean } {
  const live = keys.filter((key) => now - key.made < KEPT);
  return live[0] && now - live[0].made < ROTATION ? { keys: live, isNew: false } : { keys: [newChatKey(now), ...live], isNew: true };
}

// MARK: Words

export type ChatKind = "text" | "photo" | "voice" | "event" | "poll" | "reaction" | "rsvp" | "vote" | "edit" | "read" | "unsend" | "group" | "timer" | "pin";
export interface ChatFile { id: string; key: string; hash: string; type: string; width?: number; height?: number; seconds?: number }
/** What a message says. `key` in a file and `picture` are standard base64, as Swift's JSON writes bytes. */
export interface ChatWords {
  v: 1; kind: ChatKind; text: string; target?: string; file?: ChatFile; at?: number; place?: string; ttl?: number; picture?: string;
  options?: string[]; many?: boolean; picks?: number[];
}
const LINES: ChatKind[] = ["text", "photo", "voice", "event", "poll"];
export const isLine = (kind: ChatKind) => LINES.includes(kind);
export const TIMERS = [0, 3600, 86400, 604800, 2419200];
export const PICTURES = ["image/jpeg", "image/png", "image/gif"];
const graphemes = new Intl.Segmenter(undefined, { granularity: "grapheme" });
export const count = (text: string) => [...graphemes.segment(text)].length;
const KINDS: ChatKind[] = [...LINES, "reaction", "rsvp", "vote", "edit", "read", "unsend", "group", "timer", "pin"];
const text = (value: unknown): value is string => typeof value === "string";

function fileIsSound(file: unknown): file is ChatFile {
  const it = file as ChatFile | undefined;
  return typeof it === "object" && it !== null && /^[A-Za-z0-9_-]{22}$/.test(it.id) && text(it.key) && unbase64(it.key)?.length === 32 && /^0x[0-9a-f]{64}$/.test(it.hash)
    && (PICTURES.includes(it.type) || it.type === "audio/mp4") && [it.width, it.height].every((side) => side === undefined || (side >= 1 && side <= 20000))
    && (it.seconds === undefined || (it.seconds >= 0 && it.seconds <= 305));
}

/** Whether an honest app could have said this, as ChatWords.isSound has it. */
export function isSound(words: ChatWords): boolean {
  if (words?.v !== 1 || !KINDS.includes(words.kind) || !text(words.text) || words.text.length > 40_000 || count(words.text) > 4000) return false;
  if (words.ttl !== undefined && !TIMERS.includes(words.ttl)) return false;
  if (words.target !== undefined && !text(words.target)) return false;
  const { kind, target, text: said } = words;
  switch (kind) {
    case "text": return said !== "";
    case "photo": return fileIsSound(words.file) && PICTURES.includes(words.file.type);
    case "voice": return fileIsSound(words.file) && words.file.type === "audio/mp4" && (words.file.seconds ?? 0) > 0;
    case "event": return said !== "" && count(said) <= 120 && count(words.place ?? "") <= 120 && Number.isSafeInteger(words.at) && words.at! > 0 && words.at! < 32_503_680_000;
    case "poll": {
      const options = Array.isArray(words.options) ? words.options : [];
      return said !== "" && count(said) <= 300 && options.length >= 2 && options.length <= 10 && new Set(options).size === options.length
        && options.every((option) => text(option) && option !== "" && count(option) <= 80);
    }
    case "vote": return target !== undefined && Array.isArray(words.picks) && words.picks.every((pick, at, all) => Number.isInteger(pick) && pick >= 0 && pick < 10 && (at === 0 || pick > all[at - 1]!));
    case "edit": return target !== undefined && said !== "";
    case "pin": return target !== undefined && ["on", "off"].includes(said);
    case "reaction": return target !== undefined && count(said) <= 1 && utf8(said).length <= 64;
    case "rsvp": return target !== undefined && ["yes", "maybe", "no"].includes(said);
    case "read": case "unsend": return target !== undefined;
    case "group": return count(said) <= 40 && (words.picture === undefined || (unbase64(words.picture)?.length ?? Infinity) <= 8192);
    case "timer": return words.ttl !== undefined;
  }
}

export const base64 = (bytes: Uint8Array) => { let out = ""; for (const byte of bytes) out += String.fromCharCode(byte); return btoa(out); };
export function unbase64(given: string): Uint8Array | null {
  try { return Uint8Array.from(atob(given), (character) => character.charCodeAt(0)); } catch { return null; }
}

/** One 0x80, then zeros up to a multiple of `size`. */
export function padded(data: Uint8Array, size = 256): Uint8Array {
  const out = new Uint8Array((Math.floor(data.length / size) + 1) * size);
  out.set(data);
  out[data.length] = 0x80;
  return out;
}
export function unpadded(data: Uint8Array): Uint8Array | null {
  let end = data.length - 1;
  while (end >= 0 && data[end] === 0) end--;
  return end >= 0 && data[end] === 0x80 ? data.subarray(0, end) : null;
}

// MARK: Messages

const wrapInfo = (key: string, signed: string) => utf8(`Fatline chat secret\nfor: ${key}\n${signed}`);
const context = (chat: string, id: string) => utf8(`Fatline chat body\nchat: ${chat}\nmessage: ${id}`);

/** Whether a listed device's signatures check out. Whose the device key is stays the network's word. */
export function deviceIsGenuine(device: ChatDevice, host: string, fid: number): boolean {
  const [deviceKey, key, chat] = [fromHex(device.deviceKey), fromHex(device.key), fromBase64url(device.chat)];
  return deviceKey?.length === 32 && key?.length === 32 && chat?.length === CHAT_PUBLIC_KEY_BYTES
    && networkApprovalIsValid(host, fid, deviceKey, key, { issued: device.approved, signature: device.approval })
    && chatKeyIsValid(device.signature, host, fid, key, chat, device.issued);
}

/** The body of `POST /chats/messages`: `words` sealed for `devices`, and signed by `sign`. */
export async function sealMessage(words: ChatWords, given: { id: string; host: string; members: number[]; fid: number; key: string; now: number; devices: ChatDevice[]; sign: (text: string) => Promise<string> }) {
  const members = chatMembers(given.members), chat = chatID(given.host, members);
  const secret = crypto.getRandomValues(new Uint8Array(32)), nonce = crypto.getRandomValues(new Uint8Array(12));
  const body = join(nonce, await gcm("encrypt", secret, nonce, padded(utf8(JSON.stringify(words))), context(chat, given.id)));
  if (body.length > MAX_CHAT_BODY_BYTES) throw new Error("That message is too long.");
  const header = { chat, id: given.id, fid: given.fid, key: given.key, time: given.now, secret: toHex(sha256(secret)) };
  const signed = chatMessageText(given.host, header, body);
  const wraps: Record<string, string> = {};
  for (const device of given.devices) wraps[device.key] = base64url(await wrapFor(fromBase64url(device.chat)!, wrapInfo(device.key, signed), secret));
  return { members, id: given.id, time: given.now, secret: header.secret, body: base64url(body), signature: await given.sign(signed), wraps };
}

/** What a message says, or null unless everything about it checks out. */
export async function openMessage(message: ChatMessage, mine: { host: string; fid: number; key: string; keys: ChatKey[] }): Promise<ChatWords | null> {
  const body = fromBase64url(message.body), wrap = fromBase64url(message.wrap);
  const [deviceKey, key] = [fromHex(message.sender.deviceKey), fromHex(message.key)];
  if (!body || body.length > MAX_CHAT_BODY_BYTES || body.length < 29 || wrap?.length !== CHAT_WRAP_BYTES || deviceKey?.length !== 32 || key?.length !== 32) return null;
  const members = chatMembers(message.members);
  if (members.length !== message.members.length || members.some((fid, at) => fid !== message.members[at]) || !members.includes(mine.fid) || !members.includes(message.fid)
    || chatID(mine.host, members) !== message.chat) return null;
  if (!networkApprovalIsValid(mine.host, message.fid, deviceKey, key, { issued: message.sender.approved, signature: message.sender.approval })
    || !chatMessageIsValid(message.signature, mine.host, message, body)) return null;
  const info = wrapInfo(mine.key, chatMessageText(mine.host, message, body));
  let secret: Uint8Array | null = null;
  for (const each of mine.keys) if ((secret = await unwrap(each.seed, info, wrap))) break;
  if (!secret || toHex(sha256(secret)) !== message.secret) return null;
  try {
    const plain = unpadded(await gcm("decrypt", secret, body.subarray(0, 12), body.subarray(12), context(message.chat, message.id)));
    const words = plain && (JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(plain)) as ChatWords);
    return words && isSound(words) ? words : null;
  } catch {
    return null;
  }
}

// MARK: Files and codes

const FILE = utf8("Fatline chat file");
export async function sealFile(data: Uint8Array): Promise<{ key: string; hash: string; sealed: Uint8Array }> {
  const key = crypto.getRandomValues(new Uint8Array(32)), nonce = crypto.getRandomValues(new Uint8Array(12));
  const sealed = join(nonce, await gcm("encrypt", key, nonce, padded(data, 32 * 1024), FILE));
  return { key: base64(key), hash: toHex(sha256(sealed)), sealed };
}
export async function openFile(sealed: Uint8Array, file: ChatFile): Promise<Uint8Array | null> {
  const key = unbase64(file.key);
  if (!key || sealed.length < 29 || toHex(sha256(sealed)) !== file.hash) return null;
  return unpadded(await gcm("decrypt", key, sealed.subarray(0, 12), sealed.subarray(12), FILE).catch(() => EMPTY));
}

/** Sixty digits two people compare, from both their device keys, as the iPhone shows them. */
export function safetyCode(host: string, one: { fid: number; devices: string[] }, two: { fid: number; devices: string[] }): string {
  const people = [one, two].sort((a, b) => a.fid - b.fid).map((person) => `${person.fid}: ${[...new Set(person.devices)].sort().join(",")}`);
  const digest = sha512(utf8(["Fatline safety code", `network: ${host}`, ...people].join("\n")));
  return Array.from({ length: 12 }, (_, group) => {
    let value = 0n;
    for (const byte of digest.subarray(group * 5, group * 5 + 5)) value = (value << 8n) | BigInt(byte);
    return String(value % 100_000n).padStart(5, "0");
  }).join(" ");
}

export const keyText = chatKeyText;
