import { ed25519 } from "@noble/curves/ed25519.js";
import { accountText, deviceText, linkText, networkKeyText, pqKeyText, sessionText } from "./approvals.ts";
import { chatKeyText, chatMessageText } from "./chats.ts";
import type { ChatMessageHeader } from "./chats.ts";
import { pqVerify } from "./pq.ts";
import { fromHex, toHex } from "./protobuf.ts";

/** Checks for the signatures in docs/NETWORK.md. */

const encoder = new TextEncoder();

function verifyText(signature: string, text: string, publicKey: Uint8Array) {
  const bytes = fromHex(signature);
  if (bytes?.length !== 64 || publicKey.length !== 32) return false;
  try {
    return ed25519.verify(bytes, encoder.encode(text), publicKey);
  } catch {
    return false;
  }
}

export function networkApprovalIsValid(host: string, fid: number, deviceKey: Uint8Array, networkKey: Uint8Array, approval: { issued: number; signature: string }) {
  return verifyText(approval.signature, networkKeyText(host, fid, networkKey, approval.issued), deviceKey);
}

export function accountSignatureIsValid(host: string, username: string, deviceKey: Uint8Array, issued: number, signature: string) {
  return verifyText(signature, accountText(host, username, deviceKey, issued), deviceKey);
}

export function deviceSignatureIsValid(host: string, deviceKey: Uint8Array, request: string, signature: string) {
  return verifyText(signature, deviceText(host, deviceKey, request), deviceKey);
}

export function sessionSignatureIsValid(host: string, fid: number, networkKey: Uint8Array, issued: number, nonce: string, signature: string) {
  return verifyText(signature, sessionText(host, fid, issued, nonce), networkKey);
}

export function linkSignatureIsValid(host: string, networkKey: Uint8Array, issued: number, nonce: string, signature: string) {
  return verifyText(signature, linkText(host, networkKey, issued, nonce), networkKey);
}

export function pqSignatureIsValid(signature: string, text: string, publicKey: Uint8Array) {
  const bytes = fromHex(signature);
  return bytes !== null && pqVerify(bytes, text, publicKey);
}

export function pqKeySignatureIsValid(host: string, key: Uint8Array, pq: Uint8Array, issued: number, signature: string) {
  return verifyText(signature, pqKeyText(host, key, pq, issued), key);
}

/** Whether the network key signed the key its device's chats are sealed for. */
export function chatKeyIsValid(signature: string, host: string, fid: number, networkKey: Uint8Array, publicKey: Uint8Array, issued: number) {
  return verifyText(signature, chatKeyText(host, fid, toHex(networkKey), publicKey, issued), networkKey);
}

/** Whether the network key in `header` signed this message. */
export function chatMessageIsValid(signature: string, host: string, header: ChatMessageHeader, body: Uint8Array) {
  const key = fromHex(header.key);
  return key !== null && verifyText(signature, chatMessageText(host, header, body), key);
}
