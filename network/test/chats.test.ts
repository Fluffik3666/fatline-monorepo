import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { after, before, describe, test } from "node:test";
import type { NetworkClient } from "../client/client.ts";
import { base64url } from "../src/protocol/base64url.ts";
import { CHAT_PUBLIC_KEY_BYTES, CHAT_WRAP_BYTES, chatID, chatKeyText, chatMessageText } from "../src/protocol/chats.ts";
import { toHex } from "../src/protocol/protobuf.ts";
import { chatKeyIsValid, chatMessageIsValid, networkApprovalIsValid } from "../src/protocol/verify.ts";
import { fromHex } from "../src/protocol/protobuf.ts";
import { fromBase64url } from "../src/protocol/base64url.ts";
import { open } from "../src/protocol/push.ts";
import type { Note } from "../src/protocol/push.ts";
import { alice, bob, carol, dave, erin, now, rejects, useCabin } from "./fixtures.ts";
import { FakeRelay } from "./relay.ts";

/** Chats (docs/NETWORK.md, Chats). The network can't open a message, so random bytes stand in for sealed ones. */

const relay = new FakeRelay();
await relay.start();
after(() => relay.stop());
const fixture = useCabin({ PUSH_RELAYS: relay.url });
const { as } = fixture;

const random = (bytes: number) => crypto.getRandomValues(new Uint8Array(bytes));
const keyOf = (client: NetworkClient) => toHex(client.membership.networkKey.publicKey);
const wrap = () => base64url(random(CHAT_WRAP_BYTES));
/** A message sealed for these devices. */
const sealedFor = (...clients: NetworkClient[]) => ({
  id: toHex(random(16)), secret: toHex(random(32)), body: random(284), wraps: Object.fromEntries(clients.map((client) => [keyOf(client), wrap()])),
});

describe("chats", () => {
  before(async () => {
    for (const person of [alice, bob, carol]) await as(person).setChatKey(random(CHAT_PUBLIC_KEY_BYTES));
  });

  test("the network says it takes them", async () => {
    assert.equal((await as(bob).network()).chats, true);
  });

  test("a member's devices come with both signatures an app checks, and one without a key isn't listed", async () => {
    const { members } = await as(alice).chatKeys([bob.fid, erin.fid]);
    const [bobs, erins] = [bob, erin].map((person) => members.find((member) => member.fid === person.fid)!);
    assert.deepEqual(erins!.devices, []);
    const [device] = bobs!.devices;
    assert.equal(device!.key, keyOf(as(bob)));
    const host = fixture.network.host;
    assert.ok(networkApprovalIsValid(host, bob.fid, fromHex(device!.deviceKey)!, fromHex(device!.key)!, { issued: device!.approved, signature: device!.approval }));
    assert.ok(chatKeyIsValid(device!.signature, host, bob.fid, fromHex(device!.key)!, fromBase64url(device!.chat)!, device!.issued));
  });

  test("a key signed by someone else, or long ago, is refused", async () => {
    await rejects(as(bob).setChatKey(random(CHAT_PUBLIC_KEY_BYTES), now() - 3600), 401);
    await rejects(as(bob).setChatKey(random(10)), 400);
  });

  test("a message reaches the devices it was sealed for, each with its own secret alone", async () => {
    const sealed = sealedFor(as(alice), as(bob));
    const { seq } = await as(alice).sendChat([alice.fid, bob.fid], sealed);
    const got = (await as(bob).chatMessages()).messages.find((message) => message.seq === seq)!;
    assert.equal(got.wrap, sealed.wraps[keyOf(as(bob))]);
    assert.equal("wraps" in got, false);
    assert.equal(got.chat, chatID(fixture.network.host, got.members));
    assert.ok(chatMessageIsValid(got.signature, fixture.network.host, got, fromBase64url(got.body)!));
    assert.ok(networkApprovalIsValid(fixture.network.host, alice.fid, fromHex(got.sender.deviceKey)!, fromHex(got.key)!, { issued: got.sender.approved, signature: got.sender.approval }));
    assert.ok((await as(alice).chatMessages()).messages.some((message) => message.seq === seq), "the sender's own devices too");
    assert.deepEqual((await as(bob).chatMessages(seq)).messages, []);
  });

  test("nobody outside a chat gets it, the admin included, even sealed for them by mistake", async () => {
    const { seq } = await as(bob).sendChat([bob.fid, carol.fid], sealedFor(as(bob), as(carol), as(alice)));
    assert.ok(!(await as(alice).chatMessages()).messages.some((message) => message.seq === seq));
    assert.ok((await as(carol).chatMessages()).messages.some((message) => message.seq === seq));
  });

  test("sent again, as after a lost answer, it's kept once", async () => {
    const sealed = sealedFor(as(alice), as(bob));
    const first = await as(alice).sendChat([alice.fid, bob.fid], sealed);
    assert.equal((await as(alice).sendChat([alice.fid, bob.fid], sealed)).seq, first.seq);
    assert.equal((await as(bob).chatMessages(first.seq - 1)).messages.length, 1);
  });

  test("what it says is held to its signature, its members and its clock", async () => {
    const pair = [alice.fid, bob.fid];
    const send = (members: number[], change = {}, sealed = sealedFor(as(alice), as(bob))) => as(alice).sendChat(members, sealed, change);
    await rejects(send(pair, { signature: toHex(random(64)) }), 401);
    await rejects(send(pair, { time: now() - 3600 }), 401);
    await rejects(send([bob.fid, carol.fid]), 400, /and you/);
    await rejects(send([alice.fid]), 400);
    await rejects(send([alice.fid, alice.fid]), 400, /once/);
    await rejects(send([alice.fid, dave.fid || 999]), 404);
    await rejects(send(pair, {}, { ...sealedFor(as(alice)), wraps: { [toHex(random(32))]: wrap() } }), 400, /can read/);
    await rejects(send(pair, {}, { ...sealedFor(as(alice)), wraps: { "0x\"": wrap() } }), 400);
    await rejects(send(pair, {}, { ...sealedFor(as(alice)), wraps: { [keyOf(as(alice))]: "abc" } }), 400);
  });

  test("someone you muted doesn't reach you", async () => {
    await as(alice).mute(bob.fid);
    const { seq } = await as(bob).sendChat([alice.fid, bob.fid], sealedFor(as(alice), as(bob)));
    assert.ok(!(await as(alice).chatMessages()).messages.some((message) => message.seq === seq));
    await as(alice).unmute(bob.fid);
  });

  test("its other members hear who wrote, never what, and not again at once or for a quiet one", async () => {
    const key = random(32);
    const listen = (client: NetworkClient, name: string, chats?: boolean) =>
      client.setPush({ relay: relay.url, handle: name.padEnd(22, "0"), key: toHex(key), level: "replies", ...(chats ? { chats } : {}) });
    await listen(as(alice), "alice", true);
    await listen(as(bob), "bob", true);
    await listen(as(carol), "carol");
    const group = [alice.fid, bob.fid, carol.fid];
    const say = (change = {}) => as(alice).sendChat(group, sealedFor(as(alice), as(bob), as(carol)), change);
    await say({ quiet: true });
    await relay.quiet();
    await as(bob).sendChat(group, sealedFor(as(alice), as(bob), as(carol)));
    const [sent, ...more] = await relay.next();
    assert.deepEqual(more, [], "not the sender, nor an app that can't show one");
    assert.equal(sent!.handle, "alice".padEnd(22, "0"));
    const note = JSON.parse(new TextDecoder().decode((await open(key, sent!.sealed))!)) as Note;
    assert.deepEqual([note.kind, note.username, note.text, note.group, note.post], ["chat", "bob", "", true, null]);
    await as(bob).sendChat(group, sealedFor(as(alice), as(bob), as(carol)));
    await relay.quiet();
  });

  test("a sealed file is any member's with its ID, and goes when its time is up", async () => {
    const bytes = random(5000);
    const { id } = await as(alice).putChatFile(bytes);
    assert.deepEqual(await as(bob).chatBytes(id), bytes);
    await rejects(as(bob).chatBytes(base64url(random(16))), 404);
    await rejects(as(alice).putChatFile(random(5)), 400);
    await rejects(as(alice).putChatFile(bytes, 5), 400);
    const answer = await fixture.network.fetch(`/api/v1/chats/files/${id}`);
    assert.equal(answer.status, 401, "nobody from outside");
  });

  test("a backup is its member's alone, and a new one takes the last one's place", async () => {
    await rejects(as(alice).chatBytes(), 404);
    const [first, second] = [random(300), random(400)];
    await as(alice).putChatBackup(first);
    await as(alice).putChatBackup(second);
    assert.deepEqual(await as(alice).chatBytes(), second);
    await rejects(as(bob).chatBytes(), 404);
    await as(alice).deleteChatBackup();
    await rejects(as(alice).chatBytes(), 404);
  });

  test("typing reaches the chat's other members who are listening, and nobody outside it", async () => {
    const pair = [alice.fid, bob.fid];
    await as(alice).sendChat(pair, sealedFor(as(alice), as(bob)), { quiet: true });
    const heard: [string, string][] = [];
    const sockets = await Promise.all([alice, bob, carol].map(async (person) => {
      const socket = as(person).chatsLive();
      socket.addEventListener("message", (event) => heard.push([person.username, String(event.data)]));
      await new Promise((resolve, reject) => { socket.addEventListener("open", resolve); socket.addEventListener("error", reject); });
      return socket;
    }));
    const chat = chatID(fixture.network.host, pair);
    await as(carol).chatTyping(chat);
    await as(alice).chatTyping(chat);
    for (const deadline = Date.now() + 3000; !heard.length && Date.now() < deadline;) await new Promise((resolve) => setTimeout(resolve, 20));
    await new Promise((resolve) => setTimeout(resolve, 100));
    assert.deepEqual(heard, [["bob", `typing ${chat} ${alice.fid}`]]);
    for (const socket of sockets) socket.close(1000);
  });

  test("the live socket tells a chat's members to read, and nobody else", async () => {
    const heard = new Map<number, string[]>();
    const sockets = await Promise.all([alice, bob, carol].map(async (person) => {
      const socket = as(person).chatsLive();
      heard.set(person.fid, []);
      socket.addEventListener("message", (event) => heard.get(person.fid)!.push(String(event.data)));
      await new Promise((resolve, reject) => { socket.addEventListener("open", resolve); socket.addEventListener("error", reject); });
      return socket;
    }));
    await as(alice).sendChat([alice.fid, bob.fid], sealedFor(as(alice), as(bob)));
    for (const deadline = Date.now() + 3000; !heard.get(bob.fid)!.length && Date.now() < deadline;) await new Promise((resolve) => setTimeout(resolve, 20));
    assert.deepEqual(heard.get(bob.fid), ["new"]);
    assert.deepEqual(heard.get(carol.fid), []);
    for (const socket of sockets) socket.close(1000);
  });

  test("a signed-out device can't be written to, and a member who leaves takes their messages along", async () => {
    const phone = await fixture.device(carol);
    await phone.signIn();
    await phone.setChatKey(random(CHAT_PUBLIC_KEY_BYTES));
    const listed = async () => (await as(alice).chatKeys([carol.fid])).members.flatMap((member) => member.devices.map((device) => device.key));
    assert.ok((await listed()).includes(keyOf(phone)));
    await as(carol).endKey(keyOf(phone));
    assert.ok(!(await listed()).includes(keyOf(phone)));

    const { seq } = await as(carol).sendChat([alice.fid, carol.fid], sealedFor(as(alice), as(carol)));
    assert.ok((await as(alice).chatMessages()).messages.some((message) => message.seq === seq));
    await as(carol).leave();
    assert.ok(!(await as(alice).chatMessages()).messages.some((message) => message.seq === seq));
    assert.deepEqual((await as(alice).chatKeys([carol.fid])).members, []);
  });

  test("a message in a chat that deletes them goes when it says, and its file with it", async () => {
    await rejects(as(alice).sendChat([alice.fid, bob.fid], sealedFor(as(alice), as(bob)), { keep: 5 }), 400);
    const { id } = await as(alice).putChatFile(random(100), 3600);
    const { seq } = await as(alice).sendChat([alice.fid, bob.fid], sealedFor(as(alice), as(bob)), { keep: 3600 });
    await fixture.network.runHourly(now() + 3700);
    assert.ok(!(await as(bob).chatMessages()).messages.some((message) => message.seq === seq));
    await rejects(as(bob).chatBytes(id), 404);
  });

  // Last: it moves the clock.
  test("a message goes from the network after 30 days", async () => {
    await as(alice).sendChat([alice.fid, bob.fid], sealedFor(as(alice), as(bob)));
    await fixture.network.runHourly(now() + 30 * 24 * 60 * 60 + 60);
    await as(bob).signIn();
    assert.deepEqual((await as(bob).chatMessages()).messages, []);
  });
});

test("the texts a key signs are the ones the iPhone app signs", () => {
  // The app's ChatCryptoTests check the same file.
  const vectors = JSON.parse(readFileSync(new URL("chat-vectors.json", import.meta.url), "utf8")) as Record<"chat" | "key" | "message", string>;
  const host = "pine.example", body = new Uint8Array([1, 2, 3]), key = `0x${"ab".repeat(32)}`;
  const chat = chatID(host, [7, 3]);
  assert.equal(chat, vectors.chat);
  assert.equal(chatKeyText(host, 3, key, body, 1762876800), vectors.key);
  assert.equal(chatMessageText(host, { chat, id: `0x${"01".repeat(16)}`, fid: 3, key, time: 1762876800, secret: `0x${"cd".repeat(32)}` }, body), vectors.message);
});
