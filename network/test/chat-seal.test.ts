import assert from "node:assert/strict";
import { readFileSync, writeFileSync } from "node:fs";
import { describe, test } from "node:test";
import { Ed25519Key } from "../client/keys.ts";
import type { ChatDevice, ChatMessage } from "../src/protocol/api.ts";
import { base64url, fromBase64url } from "../src/protocol/base64url.ts";
import { base64, deviceIsGenuine, isSound, newChatKey, openFile, openMessage, padded, rotated, safetyCode, sealFile, sealMessage, unbase64, unpadded } from "../src/protocol/chat-seal.ts";
import type { ChatWords } from "../src/protocol/chat-seal.ts";
import { fromHex } from "../src/protocol/protobuf.ts";

/** The web app's sealing against what the iPhone app's own ChatCrypto.swift made with CryptoKit (chat-seal-vectors.json). */
const made = JSON.parse(readFileSync(new URL("chat-seal-vectors.json", import.meta.url), "utf8")) as {
  host: string; seed: string; publicKey: string; signer: string; device: ChatDevice; sender: { key: string; deviceKey: string; approval: string };
  message: ChatMessage; file: { key: string; hash: string; sealed: string }; code: string;
};
const sana = { host: made.host, fid: 7, key: made.device.key, keys: [{ seed: fromHex(made.seed)!, publicKey: fromBase64url(made.publicKey)!, made: 1 }] };
const mika = Ed25519Key.fromHex(made.signer);

const sealed = async (words: ChatWords) => {
  const body = await sealMessage(words, { id: `0x${"02".repeat(16)}`, host: made.host, members: [7, 3], fid: 3, key: made.sender.key, now: 9, devices: [made.device], sign: async (text) => mika.signText(text) });
  const { wraps, ...rest } = body;
  return { ...rest, seq: 2, chat: made.message.chat, fid: 3, key: made.sender.key, sender: { deviceKey: made.sender.deviceKey, approved: 1, approval: made.sender.approval }, wrap: wraps[made.device.key]! } as ChatMessage;
};

describe("sealing chats in a browser", () => {
  test("opens what an iPhone sealed, and its file", async () => {
    assert.deepEqual(await openMessage(made.message, sana), { v: 1, kind: "poll", text: "Coffee ☕️ or tea?", options: ["Coffee", "Té"], many: true });
    const file = { id: "", key: made.file.key, hash: made.file.hash, type: "image/png" };
    assert.equal(new TextDecoder().decode((await openFile(unbase64(made.file.sealed)!, file))!), "a picture");
    assert.ok(deviceIsGenuine(made.device, made.host, 7));
    assert.equal(deviceIsGenuine(made.device, made.host, 3), false);
  });

  test("seals what opens again, which an iPhone opens too", async () => {
    const words: ChatWords = { v: 1, kind: "text", text: "from the web ✈️" };
    const message = await sealed(words);
    assert.deepEqual(await openMessage(message, sana), words);
    const file = await sealFile(new TextEncoder().encode("web picture"));
    // For checking by hand against ChatCrypto.swift: CHAT_SEAL_OUT=file npm test.
    if (process.env.CHAT_SEAL_OUT) writeFileSync(process.env.CHAT_SEAL_OUT, JSON.stringify({ message, file: { key: file.key, hash: file.hash, sealed: base64(file.sealed) } }));
  });

  test("shows nothing of a message that was changed or moved", async () => {
    const message = await sealed({ v: 1, kind: "text", text: "real" });
    const body = fromBase64url(message.body)!;
    body[20]! ^= 1;
    const changes: Partial<ChatMessage>[] = [{ fid: 7 }, { time: 10 }, { members: [3, 7, 9] }, { body: base64url(body) }, { chat: made.device.key }, { id: made.message.id }, { wrap: made.message.wrap },
      { sender: { ...message.sender, deviceKey: made.device.deviceKey } }, { secret: made.message.secret }];
    for (const change of changes) assert.equal(await openMessage({ ...message, ...change }, sana), null, JSON.stringify(Object.keys(change)));
    assert.equal(await openMessage(message, { ...sana, host: "oak.example" }), null);
    assert.equal(await openMessage(message, { ...sana, key: made.sender.key }), null);
    assert.equal(await openMessage(message, { ...sana, keys: [newChatKey(1)] }), null);
  });

  test("pads, turns keys over weekly, and makes the code an iPhone shows", () => {
    for (const length of [0, 1, 255, 256, 257]) {
      assert.equal(padded(new Uint8Array(length)).length % 256, 0);
      assert.equal(unpadded(padded(new Uint8Array(length)))!.length, length);
    }
    assert.equal(unpadded(new Uint8Array(256)), null);
    const first = rotated([], 1000);
    assert.equal(rotated(first.keys, 1000 + 7 * 86400 - 1).isNew, false);
    const second = rotated(first.keys, 1000 + 7 * 86400);
    assert.equal(second.keys.length, 2);
    assert.equal(rotated(second.keys, 1000 + 38 * 86400).keys.includes(first.keys[0]!), false);
    assert.equal(safetyCode(made.host, { fid: 7, devices: [made.device.deviceKey, made.sender.key] }, { fid: 3, devices: [made.sender.deviceKey] }), made.code);
  });

  test("holds words to what an honest app would say", () => {
    const words = (rest: Partial<ChatWords>) => isSound({ v: 1, kind: "text", text: "x", ...rest });
    assert.ok(words({}));
    assert.ok(!words({ text: "" }) && !words({ kind: "nope" as never }) && !words({ ttl: 5 }));
    assert.ok(!words({ kind: "poll", options: ["a", "a"] }) && !words({ kind: "vote", target: "0x", picks: [1, 1] }) && !words({ kind: "reaction", target: "0x", text: "👍👍" }));
  });
});
