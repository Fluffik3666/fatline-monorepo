import { toHex } from "../../../src/protocol/protobuf.ts";

/**
 * An Ed25519 key the browser holds. The private half can sign but can't be read out by any script,
 * this app's included, and IndexedDB keeps it that way across visits. Its 32-byte ML-DSA-65 seed
 * sits beside it in the same IndexedDB store.
 */
export interface Key {
  pair: CryptoKeyPair;
  publicKey: Uint8Array;
  /** 32-byte ML-DSA-65 seed kept beside the Ed25519 key pair. Absent on keys made before PQ. */
  pqSeed?: Uint8Array;
  /** Whether the network has recorded this key's ML-DSA-65 public key hash. */
  pqOn?: boolean;
}

/** 32 random bytes: a new ML-DSA-65 seed. */
export const newPqSeed = () => crypto.getRandomValues(new Uint8Array(32));

export async function newKey(): Promise<Key> {
  const pair = (await crypto.subtle.generateKey("Ed25519", false, ["sign", "verify"])) as CryptoKeyPair;
  return { pair, publicKey: new Uint8Array(await crypto.subtle.exportKey("raw", pair.publicKey)), pqSeed: newPqSeed() };
}

const encoder = new TextEncoder();

/** The key's signature of `text`'s UTF-8 bytes, as hex, the way docs/NETWORK.md's approvals are signed. */
export async function signText(key: Key, text: string): Promise<string> {
  return toHex(new Uint8Array(await crypto.subtle.sign("Ed25519", key.pair.privateKey, encoder.encode(text))));
}

/** ML-DSA-65 code loaded on demand, so it stays out of the first view. */
const loadPq = () => import("../../../src/protocol/pq.ts");

/** The ML-DSA-65 public key and its SHA-256 hash, derived from `seed`. */
export async function pqIdentity(seed: Uint8Array): Promise<{ publicKey: Uint8Array; hash: Uint8Array }> {
  const { pqPublicKey, pqHash } = await loadPq();
  const publicKey = pqPublicKey(seed);
  return { publicKey, hash: pqHash(publicKey) };
}

/** Signs `text`'s UTF-8 bytes with `seed`'s ML-DSA-65 key, returning `0x` hex. */
export async function signPqText(seed: Uint8Array, text: string): Promise<string> {
  const { pqSign } = await loadPq();
  return toHex(pqSign(seed, text));
}

/** 16 random bytes, as hex: a sign-in's nonce. */
export const nonce = () => toHex(crypto.getRandomValues(new Uint8Array(16)));
