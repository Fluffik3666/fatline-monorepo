import assert from "node:assert/strict";
import { describe, test } from "node:test";
import { bytesOf, integerOf, readFields } from "../src/server/wire.ts";
import { ed25519 } from "@noble/curves/ed25519.js";
import { blake3 } from "@noble/hashes/blake3.js";
import { Ed25519Key } from "../client/keys.ts";
import { DraftError, imageURL, makeLike, makePost, makeRemoval, makeUnlike } from "../src/protocol/messages.ts";
import type { SignedMessage } from "../src/protocol/messages.ts";
import { toHex } from "../src/protocol/protobuf.ts";

const key = Ed25519Key.random();
const date = new Date("2026-11-11T12:00:00Z");
const target = { fid: 12, hash: "0x" + "ab".repeat(20) };
// MessageData.encode(MessageData.fromPartial(...)) from @farcaster/core 0.21.0,
// for the cases below, FID 1, the fixed date above and network NONE. Keep these
// independent of Fatline's encoder without installing the SDK and its data generators.
const sdk = {
  post: "0x0801100118c0e597582a121200220c44696e6e657220617420373f2a00",
  mentions: "0x0801100118c0e597582a2512020203221b5468616e6b732020616e64202e20436166c3a920406e6f626f64792a02070c",
  images: "0x0801100118c0e597582a4c12002a0032220a2068747470733a2f2f667269656e64732e6578616d706c652e636f6d2f6d2f613132220a2068747470733a2f2f667269656e64732e6578616d706c652e636f6d2f6d2f6232",
  link: "0x0801100118c0e597582a4a120022044d656e752a0032220a2068747470733a2f2f667269656e64732e6578616d706c652e636f6d2f6d2f6131321a0a1868747470733a2f2f6578616d706c652e636f6d2f6d656e75",
  quote: "0x0801100118c0e597582a2a1200220854686973206f6e652a00321a1218080c1214abababababababababababababababababababab",
  reply: "0x0801100118c0e597582a2212001a18080c1214abababababababababababababababababababab2202496e2a00",
  removal: "0x0802100118c0e5975832160a14abababababababababababababababababababab",
  like: "0x0803100118c0e597583a1c08011218080c1214abababababababababababababababababababab",
  unlike: "0x0804100118c0e597583a1c08011218080c1214abababababababababababababababababababab",
};

function assertSameBytes(signed: SignedMessage, expected: string) {
  const fields = readFields(signed.bytes);
  const data = bytesOf(fields, 7)!;
  assert.equal(toHex(data), expected);
  assert.deepEqual(bytesOf(fields, 1), data);
  const hash = blake3(data, { dkLen: 20 });
  assert.deepEqual(bytesOf(fields, 2), hash);
  assert.equal(signed.hash, toHex(hash));
  assert.equal(integerOf(fields, 3), 1n); // BLAKE3
  assert.equal(integerOf(fields, 5), 1n); // Ed25519
  assert.deepEqual(bytesOf(fields, 6), key.publicKey);
  assert.ok(ed25519.verify(bytesOf(fields, 4)!, hash, key.publicKey));
}

describe("messages", () => {
  test("a post", async () => {
    const post = await makePost(1, { text: "Dinner at 7?" }, key, date);
    assertSameBytes(post, sdk.post);
  });

  test("a post with mentions takes the names out and keeps byte offsets", async () => {
    const handles = new Map([["alice", 2], ["bob.eth", 3]]);
    const post = await makePost(1, { text: "Thanks @Alice and @bob.eth. Café @nobody", handles }, key, date);
    assertSameBytes(post, sdk.mentions);
  });

  test("a post with two images", async () => {
    const embeds = [{ url: imageURL("friends.example.com", "a1") }, { url: imageURL("friends.example.com", "b2") }];
    const post = await makePost(1, { text: "", embeds }, key, date);
    assertSameBytes(post, sdk.images);
  });

  test("a post with an image and a link", async () => {
    const embeds = [{ url: imageURL("friends.example.com", "a1") }, { url: "https://example.com/menu" }];
    const post = await makePost(1, { text: "Menu", embeds }, key, date);
    assertSameBytes(post, sdk.link);
  });

  test("a quote", async () => {
    const post = await makePost(1, { text: "This one", embeds: [{ post: target }] }, key, date);
    assertSameBytes(post, sdk.quote);
  });

  test("a reply", async () => {
    const reply = await makePost(1, { text: "In", parent: target }, key, date);
    assertSameBytes(reply, sdk.reply);
  });

  test("a deletion", async () => {
    const removal = await makeRemoval(1, target.hash.toUpperCase().replace("0X", "0x"), key, date);
    assertSameBytes(removal, sdk.removal);
  });

  test("a like and an unlike", async () => {
    const like = await makeLike(1, target, key, date);
    assertSameBytes(like, sdk.like);
    const unlike = await makeUnlike(1, target, key, date);
    assertSameBytes(unlike, sdk.unlike);
  });

  test("no message carries a network, so Farcaster refuses them", async () => {
    // Snapchain's validate_message (src/core/validations/message.rs) refuses network None on every
    // network. Here, the network field (4, tag 0x20) is simply absent from MessageData.
    const messages = [
      await makePost(1, { text: "Dinner at 7?" }, key, date),
      await makePost(1, { text: "In", parent: target }, key, date),
      await makeRemoval(1, target.hash, key, date),
      await makeLike(1, target, key, date),
    ];
    for (const signed of messages) {
      const numbers = readFields(bytesOf(readFields(signed.bytes), 7)!).map((field) => field.number);
      assert.deepEqual(numbers.slice(0, 3), [1, 2, 3]);
      assert.ok(!numbers.includes(4));
    }
  });

  test("the same text signed twice at the same second gives the same bytes", async () => {
    const first = await makePost(1, { text: "Same" }, key, date);
    const second = await makePost(1, { text: "Same" }, key, date);
    assert.equal(first.hash, second.hash);
  });
});

describe("drafts a client refuses", () => {
  const refuse = (draft: Parameters<typeof makePost>[1], message: RegExp) =>
    assert.rejects(makePost(1, draft, key, date), (error: Error) => error instanceof DraftError && message.test(error.message));

  test("over 1,024 characters, counted as a person sees them", async () => {
    // 👍🏽 is 8 bytes and one character.
    await makePost(1, { text: "👍🏽".repeat(100) + "a".repeat(924) }, key, date);
    await refuse({ text: "👍🏽".repeat(100) + "a".repeat(925) }, /1,024/);
    await refuse({ text: "a".repeat(1025) }, /1,024/);
    // Mentions count as @username even though the name leaves the signed text.
    const handles = new Map([["alice", 2]]);
    await makePost(1, { text: "a".repeat(1018) + "@alice", handles }, key, date);
    await refuse({ text: "a".repeat(1019) + "@alice", handles }, /1,024/);
  });

  test("over 4,096 bytes", async () => {
    await makePost(1, { text: "👍🏽".repeat(512) }, key, date);
    await refuse({ text: "👍🏽".repeat(513) }, /too long/i);
  });

  test("more than 10 pictures, or more than 2 links or quoted posts", async () => {
    const url = "https://example.com/";
    const pictures = (count: number) => Array.from({ length: count }, (_, index) => ({ url: `https://net.example/m/picture${index}` }));
    await makePost(1, { text: "x", embeds: [...pictures(10), { url }, { url }] }, key, date);
    await refuse({ text: "x", embeds: pictures(11) }, /10 pictures/);
    await refuse({ text: "x", embeds: [{ url }, { url }, { url }] }, /2 links/);
    await refuse({ text: "x", embeds: [{ url }, { url }, { post: { fid: 1, hash: "0x" + "ab".repeat(20) } }] }, /2 links or quoted posts/);
  });

  test("nothing at all", async () => {
    await refuse({ text: "  " }, /nothing/i);
  });

  test("links that aren't https, or are too long", async () => {
    await refuse({ text: "x", embeds: [{ url: "http://example.com" }] }, /https/);
    await refuse({ text: "x", embeds: [{ url: "https://example.com/" + "a".repeat(240) }] }, /too long/i);
  });

  test("a hash that isn't 20 bytes", async () => {
    await assert.rejects(makeRemoval(1, "0x1234", key, date), DraftError);
    await refuse({ text: "x", parent: { fid: 1, hash: "0x12" } }, /20 bytes/);
  });
});
