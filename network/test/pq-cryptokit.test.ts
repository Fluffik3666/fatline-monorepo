import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { describe, test } from "node:test";
import { PQ_PUBLIC_KEY_BYTES, PQ_SEED_BYTES, PQ_SIGNATURE_BYTES, pqHash, pqPublicKey, pqVerify } from "../src/protocol/pq.ts";
import { fromHex, toHex } from "../src/protocol/protobuf.ts";
import { pqSignatureIsValid } from "../src/protocol/verify.ts";

interface VectorCase {
  seed: string;
  publicKey: string;
  hash: string;
  text: string;
  signature: string;
}

const vectors = JSON.parse(readFileSync(new URL("./pq-cryptokit-vectors.json", import.meta.url), "utf8")) as { cases: VectorCase[] };

describe("CryptoKit ML-DSA-65 vectors verified by @noble/post-quantum", () => {
  test("every CryptoKit vector's public key, hash, and signature check out in noble", () => {
    assert.equal(vectors.cases.length, 3);
    for (const entry of vectors.cases) {
      const seed = fromHex(entry.seed)!;
      const publicKey = fromHex(entry.publicKey)!;
      const signature = fromHex(entry.signature)!;

      assert.equal(seed.length, PQ_SEED_BYTES);
      assert.equal(publicKey.length, PQ_PUBLIC_KEY_BYTES);
      assert.equal(signature.length, PQ_SIGNATURE_BYTES);

      assert.equal(toHex(pqPublicKey(seed)), entry.publicKey);
      assert.equal(toHex(pqHash(publicKey)), entry.hash);
      assert.ok(pqVerify(signature, entry.text, publicKey));
      assert.ok(pqSignatureIsValid(entry.signature, entry.text, publicKey));

      const badSig = Uint8Array.from(signature);
      badSig[0] ^= 0x01;
      assert.ok(!pqVerify(badSig, entry.text, publicKey));
      assert.ok(!pqVerify(signature, entry.text + " ", publicKey));
    }
  });
});
