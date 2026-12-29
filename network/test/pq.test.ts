import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { describe, test } from "node:test";
import { Ed25519Key, PQKey } from "../client/keys.ts";
import { accountText, deviceText, networkKeyText, pqKeyText } from "../src/protocol/approvals.ts";
import { PQ_PUBLIC_KEY_BYTES, PQ_SEED_BYTES, PQ_SIGNATURE_BYTES, pqHash, pqPublicKey, pqSign, pqVerify } from "../src/protocol/pq.ts";
import { fromHex, toHex } from "../src/protocol/protobuf.ts";
import { pqKeySignatureIsValid, pqSignatureIsValid } from "../src/protocol/verify.ts";

interface VectorCase {
  seed: string;
  publicKey: string;
  hash: string;
  text: string;
  signature: string;
}

const vectors = JSON.parse(readFileSync(new URL("./pq-vectors.json", import.meta.url), "utf8")) as { cases: VectorCase[] };

describe("ML-DSA-65 vectors and protocol helpers", () => {
  test("every vector's public key, hash, and signature check out, and a changed byte fails", () => {
    assert.equal(vectors.cases.length, 3);
    for (const entry of vectors.cases) {
      const seed = fromHex(entry.seed)!;
      const publicKey = fromHex(entry.publicKey)!;
      const signature = fromHex(entry.signature)!;

      assert.equal(seed.length, PQ_SEED_BYTES);
      assert.equal(publicKey.length, PQ_PUBLIC_KEY_BYTES);
      assert.equal(signature.length, PQ_SIGNATURE_BYTES);

      const derivedPublicKey = pqPublicKey(seed);
      assert.equal(toHex(derivedPublicKey), entry.publicKey);
      assert.equal(toHex(pqHash(derivedPublicKey)), entry.hash);

      const key = PQKey.fromHex(entry.seed);
      assert.equal(toHex(key.publicKey), entry.publicKey);
      assert.equal(toHex(key.hash), entry.hash);

      assert.ok(pqVerify(signature, entry.text, publicKey));
      assert.ok(pqSignatureIsValid(entry.signature, entry.text, publicKey));

      // Changed byte in signature fails
      const badSig = Uint8Array.from(signature);
      badSig[0] ^= 0x01;
      assert.ok(!pqVerify(badSig, entry.text, publicKey));
      assert.ok(!pqSignatureIsValid(toHex(badSig), entry.text, publicKey));

      // Changed text fails
      assert.ok(!pqVerify(signature, entry.text + " ", publicKey));

      // Changed byte in public key fails
      const badPub = Uint8Array.from(publicKey);
      badPub[0] ^= 0x01;
      assert.ok(!pqVerify(signature, entry.text, badPub));
    }
  });

  test("wrong lengths and bad hex return false rather than throwing", () => {
    const first = vectors.cases[0]!;
    const publicKey = fromHex(first.publicKey)!;
    const signature = fromHex(first.signature)!;

    assert.ok(!pqVerify(signature.slice(0, -1), first.text, publicKey));
    assert.ok(!pqVerify(signature, first.text, publicKey.slice(0, -1)));
    assert.ok(!pqVerify(new Uint8Array(0), first.text, publicKey));
    assert.ok(!pqSignatureIsValid("not-hex", first.text, publicKey));
    assert.ok(!pqSignatureIsValid("0x1234", first.text, publicKey));
  });

  test("PQKey generates, signs, and validates hex seeds", () => {
    const key = PQKey.random();
    assert.equal(key.seed.length, PQ_SEED_BYTES);
    assert.equal(key.publicKey.length, PQ_PUBLIC_KEY_BYTES);
    assert.equal(key.hash.length, 32);

    const text = "Fatline session\nnetwork: friends.example.com\nfid: 3\nissued: 1762876800\nnonce: 0x" + "ab".repeat(16);
    const sig = key.signText(text);
    assert.ok(pqSignatureIsValid(sig, text, key.publicKey));
    assert.ok(pqVerify(pqSign(key.seed, text), text, key.publicKey));

    assert.throws(() => PQKey.fromHex("0x1234"));
    assert.throws(() => PQKey.fromHex("not-hex"));
    assert.throws(() => new PQKey(new Uint8Array(31)));
  });

  test("text builders match today's exact bytes without pq and place pq right after key", () => {
    const key = fromHex("0x" + "1f".repeat(32))!;
    const pq = fromHex("0x" + "2e".repeat(32))!;

    assert.equal(
      accountText("friends.example.com", "alice", key, 1762876800),
      `Fatline account\nnetwork: friends.example.com\nusername: alice\nkey: 0x${"1f".repeat(32)}\nissued: 1762876800`,
    );
    assert.equal(
      accountText("friends.example.com", "alice", key, 1762876800, pq),
      `Fatline account\nnetwork: friends.example.com\nusername: alice\nkey: 0x${"1f".repeat(32)}\npq: 0x${"2e".repeat(32)}\nissued: 1762876800`,
    );

    assert.equal(
      deviceText("friends.example.com", key, "req-123"),
      `Fatline device\nnetwork: friends.example.com\nkey: 0x${"1f".repeat(32)}\nrequest: req-123`,
    );
    assert.equal(
      deviceText("friends.example.com", key, "req-123", pq),
      `Fatline device\nnetwork: friends.example.com\nkey: 0x${"1f".repeat(32)}\npq: 0x${"2e".repeat(32)}\nrequest: req-123`,
    );

    assert.equal(
      networkKeyText("friends.example.com", 3, key, 1762876800),
      `Fatline network key\nnetwork: friends.example.com\nfid: 3\nkey: 0x${"1f".repeat(32)}\nissued: 1762876800`,
    );
    assert.equal(
      networkKeyText("friends.example.com", 3, key, 1762876800, pq),
      `Fatline network key\nnetwork: friends.example.com\nfid: 3\nkey: 0x${"1f".repeat(32)}\npq: 0x${"2e".repeat(32)}\nissued: 1762876800`,
    );

    assert.equal(
      pqKeyText("friends.example.com", key, pq, 1762876800),
      `Fatline pq\nnetwork: friends.example.com\nkey: 0x${"1f".repeat(32)}\npq: 0x${"2e".repeat(32)}\nissued: 1762876800`,
    );
  });

  test("pqKeySignatureIsValid checks the Ed25519 signature over Fatline pq", () => {
    const ed = Ed25519Key.random();
    const pq = PQKey.random();
    const issued = 1762876800;
    const text = pqKeyText("friends.example.com", ed.publicKey, pq.hash, issued);
    const edSig = ed.signText(text);
    const pqSig = pq.signText(text);

    assert.ok(pqKeySignatureIsValid("friends.example.com", ed.publicKey, pq.hash, issued, edSig));
    assert.ok(!pqKeySignatureIsValid("other.example.com", ed.publicKey, pq.hash, issued, edSig));
    assert.ok(!pqKeySignatureIsValid("friends.example.com", ed.publicKey, pq.hash, issued + 1, edSig));
    assert.ok(!pqKeySignatureIsValid("friends.example.com", ed.publicKey, PQKey.random().hash, issued, edSig));
    assert.ok(pqSignatureIsValid(pqSig, text, pq.publicKey));
  });
});
