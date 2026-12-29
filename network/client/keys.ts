import { ed25519 } from "@noble/curves/ed25519.js";
import { accountText, linkText, networkKeyText, sessionText, unixTime } from "../src/protocol/approvals.ts";
import type { Signer } from "../src/protocol/messages.ts";
import { PQ_SEED_BYTES, pqHash, pqPublicKey, pqSign } from "../src/protocol/pq.ts";
import { fromHex, toHex } from "../src/protocol/protobuf.ts";

const encoder = new TextEncoder();

/**
 * An Ed25519 key held in memory. The apps keep theirs in the Keychain or as a key JavaScript can't
 * export. This scripted client keeps them in a file, so it's for testing only.
 */
export class Ed25519Key implements Signer {
  readonly secret: Uint8Array;
  readonly publicKey: Uint8Array;

  constructor(secret: Uint8Array) {
    this.secret = secret;
    this.publicKey = ed25519.getPublicKey(secret);
  }

  static random() {
    return new Ed25519Key(ed25519.utils.randomSecretKey());
  }

  static fromHex(hex: string) {
    const secret = fromHex(hex);
    if (secret?.length !== 32) throw new Error("An Ed25519 secret is 32 bytes");
    return new Ed25519Key(secret);
  }

  async sign(bytes: Uint8Array) {
    return ed25519.sign(bytes, this.secret);
  }

  signText(text: string) {
    return toHex(ed25519.sign(encoder.encode(text), this.secret));
  }
}

/** An ML-DSA-65 key held in memory from its 32-byte seed, for testing and the scripted client. */
export class PQKey {
  readonly seed: Uint8Array;
  readonly publicKey: Uint8Array;
  readonly hash: Uint8Array;

  constructor(seed: Uint8Array) {
    if (seed.length !== PQ_SEED_BYTES) throw new Error(`An ML-DSA seed is ${PQ_SEED_BYTES} bytes`);
    this.seed = seed;
    this.publicKey = pqPublicKey(seed);
    this.hash = pqHash(this.publicKey);
  }

  static random() {
    return new PQKey(crypto.getRandomValues(new Uint8Array(PQ_SEED_BYTES)));
  }

  static fromHex(hex: string) {
    const seed = fromHex(hex);
    if (seed?.length !== PQ_SEED_BYTES) throw new Error(`An ML-DSA seed is ${PQ_SEED_BYTES} bytes`);
    return new PQKey(seed);
  }

  signText(text: string): string {
    return toHex(pqSign(this.seed, text));
  }
}

/** A custody address's approval of an older member's device key. */
export interface DeviceApproval {
  issuedAt: number;
  /** 65 bytes from the custody address, as hex. */
  signature: string;
}

/**
 * A member's device key on a network, which the network took itself: an invite, a passkey or a
 * welcome-back link let it in. `custody` and `approval` are empty, but for an older member's device a
 * custody address approved. Key files keep them; joins send neither.
 */
export interface Identity {
  fid: number;
  custody: string;
  device: Ed25519Key;
  devicePq?: PQKey;
  approval: DeviceApproval;
}

export interface NetworkApproval {
  issued: number;
  signature: string;
  pq?: string;
  pqSignature?: string;
}

/**
 * A device for a new account: its key, new unless given, and what it sends to open the account, signed
 * with that key (`accountText`). With `devicePq`, also signs the account PQ text.
 */
export function accountRequest(host: string, username: string, invite: string, now = new Date(), device = Ed25519Key.random(), devicePq?: PQKey) {
  const issued = unixTime(now);
  const signature = device.signText(accountText(host, username, device.publicKey, issued));
  const pqFields = devicePq
    ? {
        devicePqKey: toHex(devicePq.publicKey),
        devicePqSignature: devicePq.signText(accountText(host, username, device.publicKey, issued, devicePq.hash)),
      }
    : {};
  return { device, devicePq, request: { invite, username, deviceKey: toHex(device.publicKey), issued, signature, ...pqFields } };
}

/** `networkKey` needs only its public half, so a device can approve a key a browser holds. */
export function approveNetworkKey(
  identity: Identity,
  host: string,
  networkKey: { publicKey: Uint8Array },
  now = new Date(),
  networkPqHash?: Uint8Array,
): NetworkApproval {
  const issued = unixTime(now);
  const signature = identity.device.signText(networkKeyText(host, identity.fid, networkKey.publicKey, issued));
  if (!identity.devicePq) return { issued, signature };
  const pqSignature = identity.devicePq.signText(networkKeyText(host, identity.fid, networkKey.publicKey, issued, networkPqHash));
  return { issued, signature, ...(networkPqHash ? { pq: toHex(networkPqHash) } : {}), pqSignature };
}

export function signSession(fid: number, host: string, networkKey: Ed25519Key, now = new Date(), networkPq?: PQKey) {
  const issued = unixTime(now);
  const nonce = toHex(crypto.getRandomValues(new Uint8Array(16)));
  const text = sessionText(host, fid, issued, nonce);
  const signature = networkKey.signText(text);
  if (!networkPq) return { issued, nonce, signature };
  return { issued, nonce, signature, pqKey: toHex(networkPq.publicKey), pqSignature: networkPq.signText(text) };
}

/** What a browser sends to POST /link to ask whether a device has approved its key. */
export function signLink(host: string, networkKey: Ed25519Key, now = new Date()) {
  const issued = unixTime(now);
  const nonce = toHex(crypto.getRandomValues(new Uint8Array(16)));
  return { networkKey: toHex(networkKey.publicKey), issued, nonce, signature: networkKey.signText(linkText(host, networkKey.publicKey, issued, nonce)) };
}
