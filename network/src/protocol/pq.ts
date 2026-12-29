import { sha256 } from "@noble/hashes/sha2.js";
import { ml_dsa65 } from "@noble/post-quantum/ml-dsa.js";

/** ML-DSA-65 (FIPS 204) helpers for post-quantum sign-in. */

export const PQ_SEED_BYTES = 32;
export const PQ_PUBLIC_KEY_BYTES = 1952;
export const PQ_SIGNATURE_BYTES = 3309;

const encoder = new TextEncoder();

export function pqHash(publicKey: Uint8Array): Uint8Array {
  return sha256(publicKey);
}

export function pqPublicKey(seed: Uint8Array): Uint8Array {
  return ml_dsa65.keygen(seed).publicKey;
}

export function pqSign(seed: Uint8Array, text: string): Uint8Array {
  const { secretKey } = ml_dsa65.keygen(seed);
  return ml_dsa65.sign(encoder.encode(text), secretKey);
}

export function pqVerify(signature: Uint8Array, text: string, publicKey: Uint8Array): boolean {
  if (signature.length !== PQ_SIGNATURE_BYTES || publicKey.length !== PQ_PUBLIC_KEY_BYTES) return false;
  try {
    return ml_dsa65.verify(signature, encoder.encode(text), publicKey);
  } catch {
    return false;
  }
}
