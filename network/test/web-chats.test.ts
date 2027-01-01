import assert from "node:assert/strict";
import { before, describe, test } from "node:test";
import type { NetworkClient } from "../client/client.ts";
import { base64url } from "../src/protocol/base64url.ts";
import { Api } from "../web/src/lib/api.ts";
import { Chats, newest } from "../web/src/lib/chats.ts";
import type { Kept } from "../web/src/lib/chats.ts";
import type { Identity } from "../web/src/lib/signin.ts";
import { memoryStore } from "../web/src/lib/store.ts";
import type { Store } from "../web/src/lib/store.ts";
import { alice, bob, carol, erin, useCabin } from "./fixtures.ts";

/** Chats in the web app (web/src/lib/chats.ts), each person's own browser, through the real server. */
const fixture = useCabin();
const { as } = fixture;

/** What the server answers, changed on its way, as a dishonest one could. */
type Lie = (path: string, body: unknown) => unknown;
const key = async (secret: Uint8Array, publicKey: Uint8Array) => ({
  pair: { privateKey: await crypto.subtle.importKey("jwk", { kty: "OKP", crv: "Ed25519", d: base64url(secret), x: base64url(publicKey) }, "Ed25519", false, ["sign"]) } as CryptoKeyPair, publicKey,
});
async function browser(client: NetworkClient, options: { store?: Store; lie?: Lie } = {}) {
  const { networkKey, token } = client.membership, { device } = client.identity;
  const store = options.store ?? memoryStore();
  const sent: string[] = [];
  const api = new Api(store, async (path, init) => {
    if (typeof init.body === "string") sent.push(init.body);
    const answer = await fixture.network.fetch(`/api/v1${path}`, init);
    if (!options.lie || answer.status !== 200 || !answer.headers.get("content-type")?.includes("json")) return answer;
    return Response.json(options.lie(path, await answer.json()));
  });
  api.token = token;
  const identity: Identity = { fid: client.fid, host: fixture.network.host, network: await key(networkKey.secret, networkKey.publicKey), device: await key(device.secret, device.publicKey) };
  const chats = new Chats({ api, store, identity });
  await chats.load();
  return { chats, store, sent };
}
const said = (chats: Chats, id: string) => (chats.thread(id)?.lines ?? []).filter((line) => !line.notice).map((line) => line.text);

describe("chats in the web app", () => {
  let a: Awaited<ReturnType<typeof browser>>, b: Awaited<ReturnType<typeof browser>>, c: Awaited<ReturnType<typeof browser>>;
  before(async () => {
    [a, b, c] = await Promise.all([browser(as(alice)), browser(as(bob)), browser(as(carol))]);
    for (const each of [a, b, c]) await each.chats.sync();
  });

  test("two people write, answer, react, edit and take back", async () => {
    const id = await a.chats.open([bob.fid]);
    await a.chats.send(id, { text: "meet at the bridge" });
    assert.equal(a.chats.problem, "");
    assert.ok(!a.sent.some((body) => body.includes("bridge")), "the server was sent none of it");
    await b.chats.sync();
    assert.deepEqual(said(b.chats, id), ["meet at the bridge"]);
    assert.equal(b.chats.unread, 1);
    await b.chats.show(id);
    assert.equal(b.chats.unread, 0);
    const line = newest(b.chats.thread(id)!)!;
    await b.chats.change(id, { v: 1, kind: "reaction", text: "👍", target: line.id });
    await b.chats.change(id, { v: 1, kind: "edit", text: "not hers to change", target: line.id });
    await b.chats.send(id, { text: "ok", reply: line.id });
    await a.chats.sync();
    assert.deepEqual(said(a.chats, id), ["meet at the bridge", "ok"]);
    assert.deepEqual(a.chats.thread(id)!.lines[0]!.reactions, { [bob.fid]: "👍" });
    assert.equal(newest(a.chats.thread(id)!)!.reply, line.id);
    await a.chats.change(id, { v: 1, kind: "edit", text: "meet at nine", target: line.id });
    await b.chats.sync();
    assert.equal(said(b.chats, id)[0], "meet at nine");
    await a.chats.change(id, { v: 1, kind: "unsend", text: "", target: line.id });
    await b.chats.sync();
    assert.equal(b.chats.thread(id)!.lines[0]!.unsent, true);
    assert.equal(c.chats.threads.length, 0, "and it's nobody else's");
  });

  test("a group has a name, polls, events and pictures", async () => {
    const id = await a.chats.open([bob.fid, carol.fid]);
    await a.chats.send(id, { text: "Coffee?", kind: "poll", options: ["Yes", "No"] });
    await a.chats.change(id, { v: 1, kind: "group", text: "Hackers" });
    await a.chats.send(id, { text: "Show", kind: "event", at: 2_000_000_000, place: "Theatre" });
    await a.chats.attach(id, new TextEncoder().encode("picture bytes"), { type: "image/jpeg", width: 4, height: 3 }, "photo", "look");
    assert.equal(a.chats.problem, "");
    await c.chats.sync();
    const thread = c.chats.thread(id)!, poll = thread.lines.find((line) => line.kind === "poll")!;
    assert.equal(thread.name, "Hackers");
    assert.deepEqual(thread.lines.find((line) => line.kind === "event")!.rsvps, { [alice.fid]: "yes" });
    const photo = thread.lines.find((line) => line.kind === "photo")!;
    const url = await c.chats.file(photo.file!);
    assert.equal(await (await fetch(url!)).text(), "picture bytes");
    await c.chats.change(id, { v: 1, kind: "vote", text: "", target: poll.id, picks: [1] });
    await c.chats.change(id, { v: 1, kind: "vote", text: "", target: poll.id, picks: [0, 1] });
    await a.chats.sync();
    assert.deepEqual(a.chats.thread(id)!.lines.find((line) => line.id === poll.id)!.votes, { [carol.fid]: [1] }, "one choice, not two");
  });

  test("a browser a phone signed in, with no device key of its own, isn't news to itself", async () => {
    const { networkKey, token } = as(bob).membership, store = memoryStore();
    const api = new Api(store, (path, init) => fixture.network.fetch(`/api/v1${path}`, init));
    api.token = token;
    await store.set("chatKeys", await b.store.get("chatKeys"));
    const chats = new Chats({ api, store, identity: { fid: bob.fid, host: fixture.network.host, network: await key(networkKey.secret, networkKey.publicKey) } });
    const id = await chats.open([alice.fid]);
    await chats.send(id, { text: "from a scanned browser" });
    await chats.sync();
    assert.equal(chats.problem, "");
    assert.equal(chats.waiting(bob.fid), 0);
    assert.ok(chats.thread(id)!.lines.every((line) => !line.unconfirmed));
  });

  test("messages disappear, and one that couldn't go is sent again once", async () => {
    const id = await a.chats.open([carol.fid]);
    await a.chats.change(id, { v: 1, kind: "timer", text: "", ttl: 3600 });
    await a.chats.send(id, { text: "gone soon" });
    const line = newest(a.chats.thread(id)!)!;
    assert.equal(line.expires, line.time + 3600);
    await a.store.update<Kept>("chats", (kept) => { const next = structuredClone(kept!); next.threads.find((each) => each.id === id)!.lines.at(-1)!.state = "failed"; return next; });
    a.chats.kept = (await a.store.get<Kept>("chats"))!;
    await a.chats.retry(id, line.id);
    await c.chats.sync();
    assert.deepEqual(said(c.chats, id), ["gone soon"]);
    const later = new Chats({ api: new Api(c.store), store: c.store, identity: { fid: carol.fid, host: fixture.network.host, network: await key(as(carol).membership.networkKey.secret, as(carol).membership.networkKey.publicKey) }, now: () => line.time + 3601 });
    await later.load();
    assert.deepEqual(said(later, id), []);
  });

  test("two tabs share what's kept, and neither loses the other's", async () => {
    const other = await browser(as(bob), { store: b.store });
    const id = await b.chats.open([alice.fid]);
    await Promise.all([b.chats.send(id, { text: "from one" }), other.chats.send(id, { text: "from two" })]);
    const kept = (await b.store.get<Kept>("chats"))!.threads.find((thread) => thread.id === id)!;
    for (const text of ["from one", "from two"]) assert.ok(kept.lines.some((line) => line.text === text && line.state === "sent"), text);
  });

  test("codes match when both see the same devices, and a device slipped in after stops what you send", async () => {
    await as(erin).signIn();
    const e = await browser(as(erin));
    await e.chats.sync();
    const id = await a.chats.open([erin.fid]);
    await a.chats.send(id, { text: "hello" });
    const [mine, hers] = [await a.chats.code(erin.fid), await e.chats.code(alice.fid)];
    assert.equal(mine!.digits, hers!.digits);
    await a.chats.verify(erin.fid, mine!.theirs);
    assert.ok(a.chats.verified(erin.fid));

    // Another device the network let in as erin: signed all the way down, as a dishonest one could do.
    const ghost = await fixture.device(erin);
    await ghost.signIn();
    await (await browser(ghost)).chats.sync();
    await a.chats.send(id, { text: "secret" });
    assert.match(a.chats.problem, /new device/);
    assert.equal(a.chats.thread(id)!.lines.find((line) => line.text === "secret")!.state, "failed");
    assert.ok(a.chats.thread(id)!.lines.some((line) => line.notice && line.fid === erin.fid), "and it's said in the chat");
    assert.notEqual((await a.chats.code(erin.fid))!.digits, (await e.chats.code(alice.fid))!.digits, "she hasn't said it's hers");
    assert.equal(e.chats.waiting(erin.fid), 1);
    await e.chats.sync();
    assert.ok(!said(e.chats, id).includes("secret"));
  });

  test("a server that changes what it passes on shows nobody anything", async () => {
    const id = await a.chats.open([bob.fid]);
    await a.chats.send(id, { text: "untouched" });
    const lies: Lie[] = [
      (path, body) => { if (path.startsWith("/chats/messages")) for (const each of (body as { messages: { fid: number }[] }).messages) each.fid = each.fid === bob.fid ? alice.fid : bob.fid; return body; },
      (path, body) => { if (path.startsWith("/chats/messages")) for (const each of (body as { messages: { time: number }[] }).messages) each.time += 1; return body; },
      (path, body) => { if (path.startsWith("/chats/messages")) for (const each of (body as { messages: { members: number[] }[] }).messages) each.members = [...each.members, 9_999_999_999_999]; return body; },
    ];
    for (const lie of lies) {
      const store = memoryStore();
      await store.set("chatKeys", await b.store.get("chatKeys"));
      const fooled = await browser(as(bob), { store, lie });
      await fooled.chats.sync();
      assert.deepEqual(fooled.chats.threads, []);
    }
    const store = memoryStore();
    await store.set("chatKeys", await b.store.get("chatKeys"));
    const honest = await browser(as(bob), { store });
    await honest.chats.sync();
    assert.ok(said(honest.chats, id).includes("untouched"));
  });
});
