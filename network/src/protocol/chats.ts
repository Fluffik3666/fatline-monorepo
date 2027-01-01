import { sha256 } from "@noble/hashes/sha2.js";
import { toHex } from "./protobuf.ts";

/**
 * Chats (docs/NETWORK.md, Chats): end-to-end encrypted conversations between 2 to MAX_CHAT_MEMBERS members.
 * The network keeps sealed messages and public keys, and can open none of them. This file is what the
 * server and the apps must agree on: a chat's ID, and the texts a network key signs.
 */

export const MAX_CHAT_MEMBERS = 16;
/** An X-Wing public key (ML-KEM-768 with X25519), as HPKE takes it. */
export const CHAT_PUBLIC_KEY_BYTES = 1216;
/** A message's secret sealed for one device: HPKE's 1,120-byte encapsulation, then 32 bytes and a 16-byte tag. */
export const CHAT_WRAP_BYTES = 1168;
/** A message's sealed body, at most: its padded words, a 12-byte nonce and a 16-byte tag. */
export const MAX_CHAT_BODY_BYTES = 16 * 1024 + 28;
/** Devices one message is sealed for, at most: 16 members with 10 each. */
export const MAX_CHAT_WRAPS = 160;
/** How long the network keeps a sealed message for devices that haven't read it. */
export const CHAT_SECONDS = 30 * 24 * 60 * 60;

const encoder = new TextEncoder();

/** Sorted by number, each once. */
export const chatMembers = (fids: readonly number[]) => [...new Set(fids)].sort((a, b) => a - b);

/**
 * A chat's ID is the SHA-256 of who's in it, so the network can't add anyone to one: another member
 * makes another chat. Every device works it out again from the members the network names.
 */
export function chatID(host: string, fids: readonly number[]): string {
  return toHex(sha256(encoder.encode(["Fatline chat", `network: ${host}`, `members: ${chatMembers(fids).join(",")}`].join("\n"))));
}

/** What a network key signs to publish the key its device's messages are sealed for. */
export function chatKeyText(host: string, fid: number, networkKey: string, publicKey: Uint8Array, issued: number): string {
  return ["Fatline chat key", `network: ${host}`, `fid: ${fid}`, `key: ${networkKey}`, `chat: ${toHex(sha256(publicKey))}`, `issued: ${issued}`].join("\n");
}

export interface ChatMessageHeader {
  chat: string;
  /** 16 random bytes the sender made, so a message sent twice is kept once. */
  id: string;
  fid: number;
  /** The network key that signs it. */
  key: string;
  time: number;
  /**
   * The SHA-256 of the 32-byte secret the body is sealed with. AES-GCM alone lets a sender make one body
   * that opens as different words under different secrets; this holds every device to one secret.
   */
  secret: string;
}

/** What a network key signs to send a message: who, where, when, and the sealed body itself. */
export function chatMessageText(host: string, header: ChatMessageHeader, body: Uint8Array): string {
  return ["Fatline chat message", `network: ${host}`, `chat: ${header.chat}`, `message: ${header.id}`, `fid: ${header.fid}`,
    `key: ${header.key}`, `time: ${header.time}`, `secret: ${header.secret}`, `body: ${toHex(sha256(body))}`].join("\n");
}
