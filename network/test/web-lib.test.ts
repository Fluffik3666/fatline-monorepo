import assert from "node:assert/strict";
import { describe, test } from "node:test";
import { ed25519 } from "@noble/curves/ed25519.js";
import jsQR from "jsqr";
import { TEST_PNG } from "../client/local.ts";
import type { ActivityPage, FeedJoin, Member, MyKey, NetworkInfo, Post, Thread, ThreadsPage, UploadedImage } from "../src/protocol/api.ts";
import { fromHex } from "../src/protocol/protobuf.ts";
import { Api, ApiError, Offline } from "../web/src/lib/api.ts";
import { aboveReply, activityLines, byActivity, conversationOf, feedRows, firstPicture, IN_PLACE_PAGE, isWide, newestActivity, peopleNames, postLine, replyStacks, seenAfterRead, shownText, xPost } from "../web/src/lib/feed.ts";
import { newKey, signText } from "../web/src/lib/keys.ts";
import { feedWith, Outbox, postReads, reactionReads, threadWith } from "../web/src/lib/outbox.ts";
import type { Pending } from "../web/src/lib/outbox.ts";
import { askLink, linkURL } from "../web/src/lib/link.ts";
import { pictureLook } from "../web/src/lib/picture.ts";
import { cleanOption, pollCountLabel, pollFaces, pollQuestion, pollTotal, votePoll } from "../web/src/lib/poll.ts";
import { qrMatrix, qrPath } from "../web/src/lib/qr.ts";
import { browserName, openSession } from "../web/src/lib/signin.ts";
import type { Identity, Standing } from "../web/src/lib/signin.ts";
import { due, IDLE_AFTER_MS, returns, TICK_MS } from "../web/src/lib/pace.ts";
import { saveBookmark } from "../web/src/lib/saved.ts";
import { memoryStore } from "../web/src/lib/store.ts";
import type { Store } from "../web/src/lib/store.ts";
import { ago } from "../web/src/lib/time.ts";
import { composeLike, composePost, composeRemoval, composeVote, linksIn } from "../web/src/lib/write.ts";
import { APP_WAIT_SECONDS, missingXCards, oembedAddress, previewFromOEmbed, previewText, RETRY_MS, XCards } from "../web/src/lib/xcards.ts";
import type { Get } from "../web/src/lib/xcards.ts";
import { alice, bob, carol, erin, findPost, useCabin } from "./fixtures.ts";

/**
 * The web app's own code, below its screens: its keys, signing in by a phone's approval, and reads
 * kept on the computer. Run here in Node against the real Worker, with a network of this file's own.
 */

test("temporary send failures keep the original bytes and order across reloads", async () => {
  for (const status of [408, 500, 502, 503, 504, "interrupted body"] as const) {
    const store = memoryStore();
    const attempts: number[][] = [];
    const api = new Api(store, async (_, request) => {
      attempts.push(Array.from(request.body as Uint8Array));
      if (attempts.length > 1) return Response.json({});
      if (status === "interrupted body") return new Response(new ReadableStream({ start(c) { c.error(new TypeError()); } }));
      return new Response(null, { status });
    });
    const first = new Outbox(store, api);
    const post: Pending = { id: "a", kind: "post", bytes: new Uint8Array([1, 2]), time: 1 };
    const reply: Pending = { ...post, id: "b", target: "a", bytes: new Uint8Array([3]) };
    await first.add(post);
    await first.add(reply);
    assert.deepEqual(await first.flush(), { changed: false, refused: [], offline: true });
    const reopened = new Outbox(store, api);
    assert.deepEqual(await reopened.list(), [post, reply]);
    assert.deepEqual(await reopened.flush(), { changed: true, refused: [], offline: false });
    assert.deepEqual(attempts, [[1, 2], [1, 2], [3]]);
    assert.deepEqual(await reopened.settle(await reopened.list()), []);
  }
});

test("a permanent refusal is shown once and never retried", async () => {
  const store = memoryStore();
  const api = new Api(store, async () => Response.json({ message: "Invalid post" }, { status: 400 }));
  const box = new Outbox(store, api);
  await box.add({ id: "a", kind: "post", bytes: new Uint8Array([1]), time: 1 });
  assert.deepEqual((await box.flush()).refused, ["Invalid post"]);
  assert.deepEqual(await box.list(), []);
  assert.equal((await box.flush()).changed, false);
});

test("Saved merges tab edits and Undo changes only its own bookmark", async () => {
  const store = memoryStore();
  const save = (hash: string) => saveBookmark(store, "saved", { hash, add: true });
  const [a] = await Promise.all([save("a"), save("b")]);
  assert.deepEqual(await store.get("saved"), ["b", "a"]);
  assert.equal((await save("a")).undo, undefined, "a stale tab cannot undo another tab's save");
  assert.deepEqual((await saveBookmark(store, "saved", a.undo!)).saved, ["b"]);
  await save("c");
  const removed = await saveBookmark(store, "saved", { hash: "c", add: false });
  await save("d");
  assert.deepEqual((await saveBookmark(store, "saved", removed.undo!)).saved, ["d", "c", "b"]);
  const last = await saveBookmark(store, "saved", { hash: "b", add: false });
  await save("e");
  assert.deepEqual((await saveBookmark(store, "saved", last.undo!)).saved, ["e", "d", "c", "b"]);
});

test("a delayed poll cannot undo a newer Home read in the page or the offline copy", async () => {
  for (const status of [200, 304, "offline"] as const) {
    const store = memoryStore();
    const feed = "/feed?threads=2";
    let release!: () => void;
    const delayed = new Promise<void>(resolve => { release = resolve; });
    let reads = 0;
    const api = new Api(store, async (_, request) => {
      if (++reads === 1) return Response.json({ likes: 0 }, { headers: { etag: '"old"' } });
      if (reads === 2) {
        assert.equal(new Headers(request.headers).get("if-none-match"), '"old"');
        await delayed;
        if (status === "offline") throw new TypeError();
        return status === 304 ? new Response(null, { status }) : Response.json({ likes: 0 });
      }
      return Response.json({ likes: 1 }, { headers: { etag: '"new"' } });
    });
    await api.read(feed);
    const poll = api.read(feed);
    assert.deepEqual((await api.read(feed)).data, { likes: 1 });
    release();
    assert.deepEqual(await poll, { data: { likes: 1 }, live: true });
    assert.deepEqual(await store.get(`read:${feed}`), { data: { likes: 1 }, etag: '"new"' });
  }
});

test("two tabs can enqueue, send and settle across a reload without losing a pending post", async () => {
  const store = memoryStore();
  const sent: number[] = [];
  const api = new Api(store, async (_, request) => {
    sent.push((request.body as Uint8Array)[0]);
    return new Response(null, { status: 204 });
  });
  const a = new Outbox(store, api), b = new Outbox(store, api);
  const post = (n: number): Pending => ({ id: String(n), kind: "post", time: n, bytes: new Uint8Array([n]) });
  await Promise.all([a.add(post(1)), b.add(post(2))]);
  assert.deepEqual((await a.list()).map(item => item.id), ["1", "2"]);
  await a.flush();
  const confirmed = await a.list();
  await Promise.all([b.add(post(3)), a.settle(confirmed)]);
  assert.deepEqual(await b.list(), [post(3)]);
  await b.flush();
  // A delayed confirmation of the first two must leave the later send alone.
  await a.settle(confirmed);
  assert.deepEqual(await a.list(), [{ ...post(3), sent: true }]);
  await Promise.all([a.settle(await a.list()), b.add(post(4))]);
  const reopened = new Outbox(store, api);
  assert.deepEqual(await reopened.list(), [post(4)]);
  await reopened.flush();
  assert.deepEqual(sent, [1, 2, 3, 4]);
});

const fixture = useCabin();
const { as } = fixture;
/** The app's requests, sent to the test network instead of the page's own address. A switch cuts the connection. */
let online = true;
const send = (path: string, init: RequestInit) => (online ? fixture.network.fetch(`/api/v1${path}`, init) : Promise.reject(new TypeError("offline")));

/**
 * Signs a browser in as the app does once its code is scanned: it makes a key of its own, `person`'s
 * phone approves it, the browser asks whose key it now is, and signs in with it.
 */
async function scanIn(api: Api, store: Store, person: typeof bob, name = "Chrome on Mac"): Promise<Standing> {
  const key = await newKey();
  await as(person).approveBrowser(key.publicKey, name);
  const answer = await askLink(api, fixture.network.host, key);
  const identity: Identity = { fid: answer.fid, host: fixture.network.host, network: key };
  await store.set("identity", identity);
  return answer.status === "approved" ? openSession(api, store, identity) : "pending";
}

describe("the Members page", () => {
  test("lists the most recently active first, then those who haven't done anything by username", () => {
    const member = (fid: number, username: string, active?: number | null): Member =>
      ({ fid, username, displayName: "", bio: "", avatar: null, ownAvatar: false, role: "member", joined: fid, muted: false, active });
    const ranked = byActivity([member(1, "ada", 100), member(2, "zoe", null), member(3, "bea", 300), member(4, "cy"), member(5, "dev", 300), member(6, "eli", 200)]);
    assert.deepEqual(ranked.map((m) => m.username), ["bea", "dev", "eli", "ada", "cy", "zoe"]);
  });
});

describe("a browser's key", () => {
  test("signs text the way the approvals are signed", async () => {
    const key = await newKey();
    assert.equal(key.publicKey.length, 32);
    const signature = fromHex(await signText(key, "Fatline session\nnetwork: example"))!;
    assert.ok(ed25519.verify(signature, new TextEncoder().encode("Fatline session\nnetwork: example"), key.publicKey));
    await assert.rejects(crypto.subtle.exportKey("pkcs8", key.pair.privateKey), "the private half can't be read out");
  });
});

describe("signing in from a browser", () => {
  const store = memoryStore();
  const api = new Api(store, send);

  test("gets in on a phone's approval, under the name it gave, and reads the network", async () => {
    assert.equal(await scanIn(api, store, bob), "approved");
    const network = (await api.read<NetworkInfo>("/network")).data;
    assert.equal(network.you.fid, bob.fid);
    assert.equal(network.name, "Cabin");
    const mine = (await api.read<{ keys: MyKey[] }>("/me/keys")).data.keys;
    assert.deepEqual(mine.map((key) => [key.label, key.current]), [["Chrome on Mac", true], [null, false]]);
    assert.ok(mine.some((key) => key.current && key.signedIn));
    // What it keeps: its key, and whose it is. No device key, no approval, nothing of a recovery phrase.
    assert.deepEqual(Object.keys((await store.get<Identity>("identity"))!).sort(), ["fid", "host", "network"]);
  });

  test("signs in again with its key alone", async () => {
    const identity = (await store.get<Identity>("identity"))!;
    api.token = "ended-or-made-up-token-000000";
    await assert.rejects(api.read("/network"), (error: unknown) => error instanceof ApiError && error.status === 401);
    assert.equal(await openSession(api, store, identity), "approved");
    assert.equal((await api.read<NetworkInfo>("/network")).data.you.fid, bob.fid);
  });

  test("keeps what it read, asks with its tag, and shows the kept answer offline", async () => {
    await as(alice).post({ text: "Kept on the computer" });
    const first = await api.read<ThreadsPage>("/feed?threads=1");
    assert.ok(first.live);
    assert.equal(first.data.items[0]!.post.text, "Kept on the computer");

    // The second read sends the tag, and the network answers 304 with nothing in it.
    let statuses: number[] = [];
    const counting = new Api(store, async (path, init) => {
      const response = await send(path, init);
      statuses.push(response.status);
      return response;
    });
    counting.token = api.token;
    assert.deepEqual((await counting.read<ThreadsPage>("/feed?threads=1")).data, first.data);
    assert.deepEqual(statuses, [304]);

    online = false;
    const kept = await api.read<ThreadsPage>("/feed?threads=1");
    assert.equal(kept.live, false);
    assert.deepEqual(kept.data, first.data);
    await assert.rejects(api.read("/activity"), Offline, "nothing kept, nothing to show");
    online = true;
  });
});

describe("signing in by scanning", () => {
  test("puts the key, the browser's name, the time, and an invite in the link", () => {
    const key = fromHex(`0x${"c4".repeat(32)}`)!;
    assert.equal(linkURL("https://pine.example", key, "Chrome on Mac", 1795600000), `https://pine.example/w/0x${"c4".repeat(32)}?name=Chrome+on+Mac&t=1795600000`);
    assert.equal(new URL(linkURL("https://pine.example", key, "Chrome on Mac", 1795600000, "abc-123")).searchParams.get("invite"), "abc-123");
  });

  test("draws a code a camera reads back as the link", () => {
    const url = linkURL("https://social.example.com", fromHex(`0x${"c4".repeat(32)}`)!, "Chrome on Mac", 1795600000, "ABCDEFGHJK");
    const matrix = qrMatrix(url);
    // As the screen draws it: four pixels a square, with the quiet border a reader needs.
    const [scale, border] = [4, 4];
    const side = (matrix.length + border * 2) * scale;
    const pixels = new Uint8ClampedArray(side * side * 4).fill(255);
    matrix.forEach((row, y) => row.forEach((dark, x) => {
      if (!dark) return;
      for (let dy = 0; dy < scale; dy++) for (let dx = 0; dx < scale; dx++) pixels.set([10, 47, 29, 255], (((y + border) * scale + dy) * side + (x + border) * scale + dx) * 4);
    }));
    const read = ((jsQR as unknown as { default?: typeof jsQR }).default ?? jsQR)(pixels, side, side);
    assert.equal(read?.data, url);
    assert.equal(qrPath([[true, false], [false, true]]), "M0 0h1v1h-1zM1 1h1v1h-1z");
  });

  test("reads a full sign-in link with the center covered by the network icon", () => {
    const url = linkURL("https://social.example", new Uint8Array(32).fill(196), "Chrome on Mac", 1795600000, undefined, new Uint8Array(32).fill(43));
    const matrix = qrMatrix(url);
    const side = 203, inset = 16, logo = 40 + 2 * 4;
    const pixels = new Uint8ClampedArray(side * side * 4).fill(255);
    for (let y = inset; y < side - inset; y++) for (let x = inset; x < side - inset; x++) {
      if (Math.max(Math.abs(x - side / 2), Math.abs(y - side / 2)) < logo / 2) continue;
      const module = (v: number) => Math.floor((v - inset) * matrix.length / (side - 2 * inset));
      if (matrix[module(y)]![module(x)]) pixels.set([10, 47, 29, 255], (y * side + x) * 4);
    }
    const read = ((jsQR as unknown as { default?: typeof jsQR }).default ?? jsQR)(pixels, side, side);
    assert.equal(read?.data, url);
  });

  test("hears nothing until a phone approves its key, then signs in with that key alone", async () => {
    const store = memoryStore();
    const api = new Api(store, send);
    const key = await newKey();
    await assert.rejects(askLink(api, fixture.network.host, key), (error: unknown) => error instanceof ApiError && error.status === 404 && error.code === "not-linked");
    assert.equal(await as(bob).approveBrowser(key.publicKey, "Chrome on Mac"), "approved");
    assert.deepEqual(await askLink(api, fixture.network.host, key), { fid: bob.fid, status: "approved" });
    // No device key and no approvals of its own: the phone's vouch for it.
    const identity: Identity = { fid: bob.fid, host: fixture.network.host, network: key };
    assert.equal(await openSession(api, store, identity), "approved");
    assert.equal((await api.read<NetworkInfo>("/network")).data.you.fid, bob.fid);
    const mine = (await api.read<{ keys: MyKey[] }>("/me/keys")).data.keys.find((each) => each.current);
    assert.equal(mine?.label, "Chrome on Mac");
  });
});

describe("writing from a browser", () => {
  // Its own sign-in, as carol, so nothing here depends on the tests above.
  const store = memoryStore();
  const api = new Api(store, send);
  const outbox = new Outbox(store, api);
  let me: Identity;
  let members: Member[];
  let first = "";

  test("posts with the browser's key, mentions and all, and the network takes it", async () => {
    assert.equal(await scanIn(api, store, carol), "approved");
    me = (await store.get<Identity>("identity"))!;
    members = (await api.read<{ members: Member[] }>("/members")).data.members;
    const pending = await composePost(me.fid, me.network, { text: "  From the web, @bob. https://example.org/a.  ", pictures: [] }, members);
    assert.equal(pending.post!.text, "From the web, @bob. https://example.org/a.");
    assert.deepEqual(pending.post!.mentions, [{ fid: bob.fid, username: "bob" }]);
    await outbox.add(pending);
    assert.deepEqual(await outbox.flush(), { changed: true, refused: [], offline: false });
    first = pending.id;
    const seen = findPost((await as(alice).feed()).posts, first)!;
    assert.equal(seen.fid, carol.fid);
    assert.equal(seen.text, "From the web, @bob. https://example.org/a.");
    assert.deepEqual(seen.mentions, [{ fid: bob.fid, username: "bob" }]);
    assert.deepEqual(seen.embeds.map((embed) => embed.type === "link" && embed.url), ["https://example.org/a"]);
    assert.equal((await outbox.settle(await outbox.list())).length, 0);
  });

  test("uploads a picture and posts it", async () => {
    const image = (await api.request<UploadedImage>("POST", "/media", TEST_PNG, { "content-type": "image/png" })).data;
    await outbox.add(await composePost(me.fid, me.network, { text: "", pictures: [{ ...image, preview: "blob:local" }] }, members));
    assert.deepEqual((await outbox.flush()).refused, []);
    const embed = (await as(alice).feed()).posts.find((post) => post.fid === carol.fid && post.embeds.some((each) => each.type === "image"))!.embeds[0]!;
    assert.ok(embed.type === "image" && embed.width === image.width && embed.src.includes("/media/"));
    await outbox.settle(await outbox.list());
  });

  test("likes, unlikes, and replies", async () => {
    const target = findPost((await api.read<ThreadsPage>("/feed?threads=1")).data.items.map((item) => item.post), first)!;
    await outbox.add(await composeLike(me.fid, me.network, target, true));
    await outbox.add(await composePost(me.fid, me.network, { text: "And a reply", pictures: [], parent: target }, members));
    assert.deepEqual((await outbox.flush()).refused, []);
    const after = findPost((await as(bob).feed()).posts, first)!;
    assert.deepEqual([after.likes, after.replies], [1, 1]);
    await outbox.settle(await outbox.list());
    await outbox.add(await composeLike(me.fid, me.network, { ...target, liked: true }, false));
    await outbox.flush();
    assert.equal(findPost((await as(bob).feed()).posts, first)!.likes, 0);
    await outbox.settle(await outbox.list());
  });

  test("keeps what it signed while there's no connection, and sends it when there is", async () => {
    online = false;
    const waiting = await composePost(me.fid, me.network, { text: "Written offline", pictures: [] }, members);
    await outbox.add(waiting);
    assert.deepEqual(await outbox.flush(), { changed: false, refused: [], offline: true });
    assert.deepEqual((await outbox.list()).map((each) => [each.id, each.sent ?? false]), [[waiting.id, false]]);
    // A new outbox over the same store, as after closing the tab: the message is still there.
    online = true;
    assert.deepEqual(await new Outbox(store, api).flush(), { changed: true, refused: [], offline: false });
    assert.ok(findPost((await as(alice).feed()).posts, waiting.id));
    assert.deepEqual((await outbox.list()).map((each) => each.sent), [true]);
    assert.equal((await outbox.settle(await outbox.list())).length, 0);
  });

  test("a retry after a lost acknowledgement leaves exactly one post on the network", async () => {
    const pending = await composePost(me.fid, me.network, { text: "One copy", pictures: [] }, members);
    await outbox.add(pending);
    const interrupted = new Api(store, async (path, init) => {
      const accepted = await send(path, init);
      assert.equal(accepted.status, 200);
      return new Response(null, { status: 502 });
    });
    interrupted.token = api.token;
    assert.equal((await new Outbox(store, interrupted).flush()).offline, true);
    assert.ok(findPost((await as(alice).feed()).posts, pending.id));
    assert.deepEqual(await outbox.flush(), { changed: true, refused: [], offline: false });
    const copies = (await as(alice).feed()).posts.filter(post => post.text === "One copy");
    assert.deepEqual(copies.map(post => post.hash), [pending.id]);
    assert.deepEqual(await outbox.settle(await outbox.list()), []);
  });

  test("drops what the network refuses, and says why", async () => {
    const theirs = (await as(alice).feed()).posts.find((post) => post.fid === alice.fid) ?? { hash: await as(alice).post({ text: "Alice's own" }), fid: alice.fid };
    await outbox.add(await composeRemoval(me.fid, me.network, theirs as Post));
    const flushed = await outbox.flush();
    assert.equal(flushed.refused.length, 1);
    assert.equal((await outbox.list()).length, 0);
    await outbox.add(await composeRemoval(me.fid, me.network, { hash: first, fid: me.fid } as Post));
    assert.deepEqual((await outbox.flush()).refused, []);
    assert.equal(findPost((await as(alice).feed()).posts, first), undefined);
    await outbox.settle(await outbox.list());
  });

  test("finds the links a post carries", () => {
    assert.deepEqual(linksIn("See https://a.example/x, https://b.example/y. And https://c.example and http://plain.example"), ["https://a.example/x", "https://b.example/y"]);
    assert.deepEqual(linksIn("Twice https://a.example https://a.example"), ["https://a.example"]);
    assert.deepEqual(linksIn(`Too long https://a.example/${"x".repeat(300)}`), []);
  });
});

describe("Settings from a browser", () => {
  // As erin, who nothing else in this file signs in, since she leaves at the end.
  const store = memoryStore();
  const api = new Api(store, send);

  test("changes a name, a bio and a picture, and takes the picture off again", async () => {
    assert.equal(await scanIn(api, store, erin), "approved");
    const saved = (await api.request<Member>("PATCH", "/me", { displayName: "Erin from the web", bio: "Typed on a computer." })).data;
    assert.equal(saved.displayName, "Erin from the web");
    const seen = (await as(alice).members()).find((member) => member.fid === erin.fid)!;
    assert.deepEqual([seen.displayName, seen.bio], ["Erin from the web", "Typed on a computer."]);

    const image = (await api.request<UploadedImage>("POST", "/media", TEST_PNG, { "content-type": "image/png" })).data;
    const pictured = (await api.request<Member>("PATCH", "/me", { avatar: image.id })).data;
    assert.ok(pictured.ownAvatar && pictured.avatar?.includes(`/media/${image.id}/`), JSON.stringify(pictured));
    assert.equal(pictured.displayName, "Erin from the web", "a picture alone leaves the name");
    assert.equal((await api.request<Member>("PATCH", "/me", { avatar: "farcaster" })).data.ownAvatar, false);

    const long = api.request("PATCH", "/me", { displayName: "x".repeat(33) });
    await assert.rejects(long, (error) => error instanceof ApiError && error.status === 400);
  });

  test("gives the admin's browser no way into the admin pages", async () => {
    const admin = new Api(memoryStore(), send);
    assert.equal(await scanIn(admin, memoryStore(), alice, "Safari on Mac"), "approved");
    assert.equal((await admin.read<NetworkInfo>("/network")).data.you.role, "admin");
    // The admin's browser is still a member's session: no link into the admin pages, and no admin routes.
    for (const path of ["/admin-link", "/admin/invites"]) {
      await assert.rejects(admin.request(path === "/admin-link" ? "POST" : "GET", path), (error) => error instanceof ApiError && error.status === 403, path);
    }
  });

  test("leaves, which ends this browser's key and the phone's, and takes their posts", async () => {
    const me = (await store.get<Identity>("identity"))!;
    const outbox = new Outbox(store, api);
    await outbox.add(await composePost(me.fid, me.network, { text: "Before I go", pictures: [] }, []));
    assert.deepEqual((await outbox.flush()).refused, []);
    assert.equal((await api.request("POST", "/leave")).status, 204);
    await assert.rejects(api.request("GET", "/network"), (error) => error instanceof ApiError && error.status === 401);
    assert.equal(await openSession(api, store, me), "refused", "its key is ended, so another tab says it's signed out");
    assert.ok(!(await as(alice).members()).some((member) => member.fid === erin.fid));
    assert.ok(!(await as(alice).feed()).posts.some((post) => post.fid === erin.fid));
    // The person who runs the network can't.
    await assert.rejects(as(alice).leave(), /can't leave/);
  });
});

describe("what's waiting, drawn at once", () => {
  const post = (hash: string, fid: number, extra: Partial<Post> = {}): Post =>
    ({ hash, fid, time: 100, text: hash, mentions: [], parent: null, parentFid: null, embeds: [], replies: 0, likes: 0, liked: false, deleted: false, ...extra });
  const feed: ThreadsPage = { items: [{ post: post("a", 1, { likes: 2 }), replies: [post("a1", 2, { parent: "a", parentFid: 1 })], more: false }, { post: post("b", 2), replies: [], more: false }], joins: [], next: null };
  const pending = (kind: Pending["kind"], id: string, extra: Partial<Pending> = {}): Pending => ({ id, kind, bytes: new Uint8Array(), time: 200, ...extra });

  test("preview retries only read lists that hold a matching post", () => {
    const run = { ...feed, items: [{ ...feed.items[0]!, run: [post("continued", 1)] }] };
    const thread = { data: { post: post("other", 2), replies: [] }, conversation: null };
    assert.deepEqual(postReads(new Set(["continued"]), run, null, thread), { feed: true, activity: false, thread: false });
    assert.deepEqual(postReads(new Set(["gone"]), feed, null, thread), { feed: false, activity: false, thread: false });
  });

  test("like reads follow the post across Home, Activity and an open conversation", () => {
    const activity: ActivityPage = { items: [{ kind: "mention", post: post("c", 3), parent: null }], next: null };
    const thread = { data: { post: post("d", 4), replies: [] }, conversation: feed.items[0]! };
    const like = pending("like", "1", { target: "b" });
    const unlike = pending("unlike", "2", { target: "a1" });
    const reads = (...sent: Pending[]) => reactionReads(sent, feed, activity, thread);
    assert.deepEqual(reads(like), { feed: true, activity: false, thread: false });
    assert.deepEqual(reads(like, unlike), { feed: true, activity: false, thread: true });
    assert.deepEqual(reads({ ...like, target: "c" }), { feed: false, activity: true, thread: false });
    assert.deepEqual(reads({ ...like, target: "d" }), { feed: false, activity: false, thread: true });
    assert.equal(reads(like, pending("post", "3")), null);
    assert.equal(reads(pending("vote", "4")), null);
  });

  test("in the feed", () => {
    const drawn = feedWith(feed, [
      pending("post", "new", { post: post("new", 9) }),
      pending("like", "l", { target: "a" }),
      pending("post", "r", { post: post("r", 9, { parent: "a1", parentFid: 2 }), target: "a1" }),
      pending("remove", "d", { target: "b" }),
    ]);
    assert.deepEqual(drawn.items.map((item) => item.post.hash), ["new", "a"], "the new post first, and the deleted one gone");
    assert.deepEqual([drawn.items[1]!.post.liked, drawn.items[1]!.post.likes, drawn.items[1]!.replies[0]!.replies], [true, 3, 1]);
    assert.equal(feedWith(feed, []), feed);
    // Once a read has the post, it isn't drawn twice; and a like already there isn't counted twice.
    const read: ThreadsPage = { ...feed, items: [{ post: post("new", 9), replies: [], more: false }, { post: post("a", 1, { likes: 3, liked: true }), replies: [], more: false }] };
    const again = feedWith(read, [pending("post", "new", { post: post("new", 9), sent: true }), pending("like", "l", { target: "a", sent: true })]);
    assert.deepEqual(again.items.map((item) => [item.post.hash, item.post.likes]), [["new", 0], ["a", 3]]);
  });

  test("in a post's run, which ends before a post of it that's deleted", () => {
    const withRun: ThreadsPage = { items: [{ post: post("a", 1), run: [post("r1", 1, { parent: "a", parentFid: 1 }), post("r2", 1, { parent: "r1", parentFid: 1 }), post("r3", 1, { parent: "r2", parentFid: 1 })], replies: [], more: false, behind: { count: 0, fids: [] } }], joins: [], next: null };
    const drawn = feedWith(withRun, [pending("like", "l", { target: "r1" }), pending("remove", "d", { target: "r2" }), pending("remove", "e", { target: "a" })]);
    assert.deepEqual(drawn.items[0]!.run!.map((each) => [each.hash, each.liked]), [["r1", true]]);
    assert.equal(drawn.items[0]!.post.deleted, true, "a deleted post with a run under it stays, as its placeholder");
    assert.deepEqual(feedWith(withRun, [pending("post", "r1", { post: post("r1", 1) })]).items.length, 1, "a run's post isn't drawn again as new");
  });

  test("in a post's pane", () => {
    const thread: Thread = { post: post("a", 1), replies: [post("a1", 2, { parent: "a", parentFid: 1 })] };
    const drawn = threadWith(thread, [
      pending("post", "r", { post: post("r", 9, { parent: "a1", parentFid: 2 }), target: "a1" }),
      pending("post", "elsewhere", { post: post("elsewhere", 9, { parent: "zzz", parentFid: 3 }), target: "zzz" }),
      pending("unlike", "u", { target: "a" }),
      pending("remove", "d", { target: "a1" }),
    ]);
    assert.deepEqual(drawn.replies.map((reply) => [reply.hash, reply.deleted]), [["a1", true], ["r", false]]);
    assert.equal(drawn.post.replies, 0, "a reply to a reply counts on that reply");
    assert.equal(drawn.replies[0]!.replies, 1);
  });
});

describe("the feed's rows", () => {
  const post = (hash: string, fid: number, time: number, parentFid: number | null = null, extra: Partial<Post> = {}): Post =>
    ({ hash, fid, time, text: hash, mentions: [], parent: parentFid ? "p" : null, parentFid, embeds: [], replies: 0, likes: 0, liked: false, deleted: false, ...extra });
  const picture = { type: "image" as const, url: "/i/x", src: "/i/x", full: "/i/x", width: 10, height: 10 };
  const long = (words: number) => Array.from({ length: words }, (_, index) => `word${index}`).join(" ");
  /**
   * A row as a few characters: a post by its hash, a run as
   * `R=a=b`, faces as `(count:fids)`, Show more as `...`; `^` and `v` for the line in and out, `>fid` for
   * Replying to, and `.` where the stack's rule follows.
   */
  const drawn = (rows: ReturnType<typeof feedRows>) => rows.map((row) => {
    const shown = row.kind === "post" ? `${row.post.hash}${row.replyingTo ? `>${row.replyingTo}` : ""}`
      : row.kind === "run" ? [row.post, ...row.run].map((each) => each.hash).join("=")
      : row.kind === "faces" ? `(${row.count}:${row.fids.join(",")})`
      : "...";
    return `${shown}${row.above ? "^" : ""}${row.below ? "v" : ""}${row.last ? "." : ""}`;
  });
  const page = (...items: ThreadsPage["items"]): ThreadsPage => ({ items, joins: [], next: null });

  test("from a network before threads=2, Show more in place of a count", () => {
    const rows = feedRows(page(
      { post: post("a", 1, 100), replies: [post("a1", 2, 400, 1, { embeds: [picture] }), post("a2", 3, 500, 2, { embeds: [picture], parent: "a1" })], more: true },
      { post: post("b", 2, 300), replies: [], more: false },
    ));
    assert.deepEqual(drawn(rows), ["av", "...^v", "a1^v", "a2>2^.", "b."]);
  });

  test("one or two replies show as posts; past two, faces and a count, then the newest", () => {
    const rows = feedRows(page(
      { post: post("R", 1, 100), replies: [post("a", 2, 200, 1)], more: false, behind: { count: 0, fids: [] } },
      { post: post("S", 1, 100), replies: [post("b", 2, 200, 1), post("c", 3, 300, 1)], more: false, behind: { count: 0, fids: [] } },
      { post: post("T", 1, 100), replies: [post("d", 4, 400, 1)], more: true, behind: { count: 3, fids: [3, 2, 9, 8, 7, 6] } },
      { post: post("U", 1, 100), replies: [post("e", 2, 200, 1), post("f", 3, 300, 2, { parent: "e" })], more: true, behind: { count: 1, fids: [4] } },
    ));
    assert.deepEqual(drawn(rows), [
      "Rv", "a^.",
      "Sv", "b^", "c.",
      "Tv", "(3:3,2,9,8,7)^v", "d^.",
      "Uv", "(1:4)^v", "e^v", "f>2^.",
    ], "at most 5 faces");
  });

  test("the line joins only a reply to what it answers", () => {
    // The second of two replies to the post, joined to the first by the line, would read as answering it.
    const rows = feedRows(page(
      { post: post("R", 1, 100), replies: [post("a", 2, 200, 1, { parent: "R" }), post("b", 3, 300, 1, { parent: "R" })], more: false, behind: { count: 0, fids: [] } },
      { post: post("S", 1, 100), replies: [post("c", 2, 200, 1, { parent: "S" }), post("d", 3, 300, 2, { parent: "c" })], more: false, behind: { count: 0, fids: [] } },
      { post: post("T", 1, 100), run: [post("t1", 1, 150, 1, { parent: "T" })], replies: [post("e", 2, 200, 1, { parent: "T" }), post("f", 3, 300, 1, { parent: "t1" })], more: false, behind: { count: 0, fids: [] } },
      { post: post("U", 1, 100), replies: [post("g", 3, 300, 1, { parent: "U" })], more: true, behind: { count: 2, fids: [2, 4] } },
    ));
    assert.deepEqual(drawn(rows), [
      "Rv", "a^", "b>1.",
      "Sv", "c^v", "d>2^.",
      "T=t1v", "e^", "f>1.",
      "Uv", "(2:2,4)^v", "g^.",
    ], "siblings apart, a reply to a reply joined, one to the run apart from the reply above, and through faces");
  });

  test("only a sibling with a visible parent needs the extra name", () => {
    const root = post("R", 1, 100);
    const first = post("a", 2, 200, 1, { parent: "R" });
    const photo = post("b", 3, 300, 1, { parent: "R", embeds: [picture] });
    const stack = { post: root, replies: [first, photo], more: false };
    const rows = feedRows(page(
      stack,
      { ...stack, replies: [first, { ...photo, embeds: [], text: long(30) }] },
      { ...stack, run: [post("part", 1, 150, 1)], replies: [first, { ...photo, parent: "part" }] },
      { ...stack, replies: [photo] },
      { ...stack, replies: [first, { ...photo, deleted: true }] },
      { ...stack, post: { ...root, deleted: true } },
      { ...stack, replies: [first, { ...photo, parent: "unknown" }] },
    ));
    assert.deepEqual(drawn(rows), [
      "Rv", "a^", "b>1.",
      "Rv", "a^", "b>1.",
      "R=partv", "a^", "b>1.",
      "Rv", "b^.",
      "Rv", "a^", "b.",
      "Rv", "a^", "b.",
      "Rv", "a^", "b.",
    ]);
  });

  test("a post and its run are one row, without the deleted post's", () => {
    const rows = feedRows(page(
      { post: post("R", 1, 100), run: [post("a", 1, 200, 1), post("b", 1, 300, 1)], replies: [post("c", 2, 400, 1)], more: false, behind: { count: 0, fids: [] } },
      { post: post("S", 1, 100), run: [post("s1", 1, 200, 1)], replies: [], more: false, behind: { count: 0, fids: [] } },
      { post: post("T", 1, 100, null, { deleted: true }), run: [post("t1", 1, 200, 1)], replies: [post("t2", 2, 300, 1)], more: false, behind: { count: 0, fids: [] } },
    ));
    assert.deepEqual(drawn(rows), ["R=a=bv", "c^.", "S=s1.", "Tv", "t2^."]);
  });

  test("all feed replies use post rows and keep their full text and line breaks", () => {
    const root = post("R", 1, 100);
    const older = post("a", 2, 200, 1, { parent: "R", text: long(30) + "\nLast line" });
    const newest = post("b", 3, 300, 1, { parent: "R", text: "Yes!\n👍🏽" });
    const rows = feedRows(page({ post: root, replies: [older, newest], more: false }));
    assert.deepEqual(drawn(rows), ["Rv", "a^", "b>1."]);
    assert.deepEqual(rows.map((row) => row.kind === "post" && row.post.text), [root.text, older.text, newest.text]);
  });
});

describe("a post's pane, a stack under each reply", () => {
  const post = (hash: string, parent: string | null, time: number, fid = 1): Post =>
    ({ hash, fid, time, text: hash, mentions: [], parent, parentFid: parent ? 1 : null, embeds: [], replies: 0, likes: 0, liked: false, deleted: false });
  // Faces open in place are in brackets, as "Hide replies"; "Show more" for the next page is `+`; `@fid`
  // is Replying to.
  const drawn = (rows: ReturnType<typeof replyStacks>) => rows.map((row) =>
    `${row.kind === "post" ? `${row.post.hash}${row.replyingTo ? `@${row.replyingTo}` : ""}` : row.kind === "faces" ? (row.open ? `[${row.count}:${row.fids.join(",")}]>${row.opens.hash}` : `(${row.count}:${row.fids.join(",")})>${row.opens.hash}`) : row.kind === "next" ? `+${row.of.hash}` : row.kind}${row.above ? "^" : ""}${row.below ? "v" : ""}${row.last ? "." : ""}`);
  // O, with a<O alone; b<O with two under it; c<O with three, the newest answering c1; d<O with three
  // answering d; and x<Q, another conversation's.
  const replies = [
    post("a", "O", 1), post("b", "O", 2), post("b1", "b", 3), post("b2", "b1", 4), post("c", "O", 5), post("c1", "c", 6, 2), post("c2", "c", 7, 3),
    post("d", "O", 8), post("d1", "d", 9, 4), post("d2", "d", 10, 5), post("d3", "d", 11, 6), post("c3", "c1", 12, 7), post("x", "Q", 13),
  ];

  test("up to two show; past two, the newest after its parent, and faces for the rest that open the reply", () => {
    const rows = replyStacks(post("O", null, 0), replies);
    assert.ok(rows.every((row) => row.kind !== "post" || row.replyingTo === null), "no Replying to in a stack: the line says it");
    assert.deepEqual(drawn(rows), [
      "a.",
      "bv", "b1^v", "b2^.",
      "cv", "(1:3)>c^v", "c1^v", "c3^.",
      "dv", "(2:5,4)>d^v", "d3^.",
    ]);
  });

  test("open on a reply, only what's under it, from its whole conversation", () => {
    assert.deepEqual(drawn(replyStacks(post("c", "O", 5), replies)), ["c1v", "c3^.", "c2."]);
    assert.deepEqual(drawn(replyStacks(post("a", "O", 1), replies)), []);
  });

  test("faces open in place: everything under the reply, oldest first, a page at a time", () => {
    const open = (pages: Record<string, number>) => drawn(replyStacks(post("O", null, 0), replies, new Map(Object.entries(pages))));
    assert.deepEqual(open({ c: 1 }).slice(4, 9), ["cv", "[1:3]>c^v", "c1^", "c2", "c3@1."],
      "c's three, in time order, under Hide replies: the line joins only a reply to what it answers, and c3, answering c1, says whom");
    assert.deepEqual(open({ d: 1, a: 1 }).slice(-5), ["dv", "[2:5,4]>d^v", "d1^", "d2", "d3."], "three answers to d: no line between them");
    assert.equal(open({ a: 1 })[0], "a.", "a reply with nothing behind has no faces to open");
    // e, with a page and two more under it.
    const many = Array.from({ length: IN_PLACE_PAGE + 2 }, (_, index) => post(`e${index + 1}`, "e", 20 + index));
    const stack = (pages: number) => drawn(replyStacks(post("O", null, 0), [post("e", "O", 19), ...many], new Map([["e", pages]])));
    assert.deepEqual(stack(0), ["ev", `(${IN_PLACE_PAGE + 1}:1)>e^v`, `e${IN_PLACE_PAGE + 2}^.`]);
    assert.deepEqual(stack(1), ["ev", `[${IN_PLACE_PAGE + 1}:1]>e^v`, "e1^", ...many.slice(1, IN_PLACE_PAGE - 1).map((each) => each.hash), `e${IN_PLACE_PAGE}v`, "+e^."],
      "the line comes down into the first, and goes on into Show more");
    assert.deepEqual(stack(2).slice(-2), [`e${IN_PLACE_PAGE + 1}`, `e${IN_PLACE_PAGE + 2}.`], "Show more shows the rest, and goes");
  });
});

describe("what a reply answers, above it in its pane", () => {
  const post = (hash: string, parent: string | null = null): Post =>
    ({ hash, fid: 1, time: 100, text: hash, mentions: [], parent, parentFid: parent ? 1 : null, root: parent ? "R" : null, embeds: [], replies: 0, likes: 0, liked: false, deleted: false });
  const shown = (above: ReturnType<typeof aboveReply>) => above.map((each) => (each.kind === "more" ? "..." : each.post.hash));
  // R, with a<R, b<a, c<b, d<c, and x<R beside them.
  const conversation: Thread = { post: post("R"), replies: [post("a", "R"), post("x", "R"), post("b", "a"), post("c", "b"), post("d", "c")] };

  test("is the conversation's post, then the parent, with Show more for a longer chain", () => {
    assert.deepEqual(shown(aboveReply(post("R"), conversation)), [], "a post answers nothing");
    assert.deepEqual(shown(aboveReply(post("a", "R"), conversation)), ["R"]);
    assert.deepEqual(shown(aboveReply(post("b", "a"), conversation)), ["R", "a"]);
    assert.deepEqual(shown(aboveReply(post("d", "c"), conversation)), ["R", "...", "c"]);
    assert.deepEqual(shown(aboveReply(post("d", "c"), conversation, true)), ["R", "a", "b", "c"], "Show more fills in the rest");
  });

  test("waits for the conversation, and shows its post when the parent isn't in it", () => {
    assert.deepEqual(shown(aboveReply(post("b", "a"), null)), []);
    assert.deepEqual(shown(aboveReply(post("z", "gone"), conversation)), ["R"]);
    assert.equal(conversationOf(post("b", "a")), "R");
    assert.equal(conversationOf(post("R")), null);
    assert.equal(conversationOf({ ...post("b", "a"), root: undefined }), "a", "a network from before roots: its parent");
  });
});

describe("Activity's lines", () => {
  test("who liked it, by name up to three, as the iPhone says it", () => {
    assert.equal(peopleNames(["sam"], 1), "sam");
    assert.equal(peopleNames(["sam", "ava"], 2), "sam and ava");
    assert.equal(peopleNames(["sam", "ava", "jules"], 3), "sam, ava, and jules");
    assert.equal(peopleNames(["sam", "ava", "jules"], 12), "sam, ava, and 10 others");
    assert.equal(peopleNames(["sam", "ava"], 3), "sam, ava, and 1 other", "a liker the page left out");
    assert.equal(peopleNames(["sam"], 2), "sam and 1 other");
  });

  const post = (hash: string, time: number): Post =>
    ({ hash, fid: 2, time, text: hash, mentions: [], parent: null, parentFid: null, embeds: [], replies: 0, likes: 0, liked: false, deleted: false });

  test("put a browser that signed in among the rest by when, and leave this browser out", () => {
    const page: ActivityPage = {
      items: [
        { kind: "like", post: post("liked", 100), parent: null, likers: [{ fid: 3, username: "sam" }], count: 1, time: 500 },
        { kind: "mention", post: post("said", 300), parent: null },
      ],
      next: null,
      browsers: [
        { key: "0xnew", label: "Safari on Mac", added: 600, ended: null },
        { key: "0xown", label: "Chrome on Mac", added: 400, ended: null },
        { key: "0xold", label: "Firefox on Windows", added: 200, ended: 250 },
      ],
    };
    const drawn = activityLines(page, "0xown").map((line) => ("browser" in line ? line.browser.label : "item" in line ? line.item.post.hash : "joins"));
    assert.deepEqual(drawn, ["Safari on Mac", "liked", "said", "Firefox on Windows"]);
    assert.deepEqual(activityLines({ items: page.items, next: null }, "0xown").map((line) => line.at), [500, 300], "a network that sends none");
  });

  test("say the newest thing Activity shows, by when it happened, for what's been read", () => {
    const join: FeedJoin = { fid: 9, username: "ava", avatar: null, time: 450 };
    const items: ActivityPage["items"] = [
      { kind: "like", post: post("liked", 100), parent: null, likers: [{ fid: 3, username: "sam" }], count: 1, time: 500 },
      { kind: "mention", post: post("said", 300), parent: null },
    ];
    assert.equal(newestActivity({ items, next: null }), 500, "a like by its newest like, not its post");
    assert.equal(newestActivity({ items, next: null, joins: [{ ...join, time: 700 }] }), 700);
    assert.equal(newestActivity({ items, next: null, browsers: [{ key: "0xnew", label: "Safari on Mac", added: 800, ended: null }] }), 800);
    assert.equal(newestActivity({ items: [], next: null }), 0);
  });

  test("take how far Activity was read elsewhere, except while it's being read here", () => {
    assert.equal(seenAfterRead(100, 500, false), 500, "read on the phone, and Activity not being read here");
    assert.equal(seenAfterRead(100, 500, true), 100, "nothing moves under the reader");
    assert.equal(seenAfterRead(600, 500, false), 600, "never back");
    assert.equal(seenAfterRead(100, undefined, false), 100, "a network that doesn't say");
  });

  test("put who joined among the rest by when, joins with nothing between them on one line", () => {
    const join = (username: string, time: number): FeedJoin => ({ fid: time, username, avatar: null, time });
    const page: ActivityPage = {
      items: [
        { kind: "like", post: post("liked", 100), parent: null, likers: [{ fid: 3, username: "sam" }], count: 1, time: 500 },
        { kind: "mention", post: post("said", 300), parent: null },
      ],
      next: null,
      joins: [join("new", 600), join("mid2", 360), join("mid", 350), join("old", 50)],
    };
    const drawn = activityLines(page, "0xown").map((line) => ("joins" in line ? line.joins.map((each) => each.username).join("+") : "browser" in line ? line.browser.label : line.item.post.hash));
    assert.deepEqual(drawn, ["new", "liked", "mid2+mid", "said", "old"]);
    const split = activityLines(page, "0xown", 355).map((line) => ("joins" in line ? line.joins.map((each) => each.username).join("+") : "item" in line ? line.item.post.hash : ""));
    assert.deepEqual(split, ["new", "liked", "mid2", "mid", "said", "old"], "a new join and one seen before don't share a line");
  });

  test("show a post's words, or what it has when it has none, and a picture's for its own", () => {
    const image = (name: string) => ({ type: "image" as const, url: name, width: 64, height: 48, src: `${name}.display`, full: `${name}.original` });
    const link = { type: "link" as const, url: "https://www.example.org/closures" };
    const quote = { type: "post" as const, hash: "0xq", post: null };
    const bare = { ...post("", 100), text: " \n" };
    const HOST = "cabin.example";
    assert.equal(postLine(post("said", 100), HOST), "said");
    assert.equal(postLine({ ...bare, embeds: [image("cat"), image("dog")] }, HOST), "", "pictures say it");
    assert.equal(firstPicture({ ...bare, embeds: [quote, image("cat"), image("dog")] })?.src, "cat.display");
    assert.equal(firstPicture(post("said", 100)), undefined);
    assert.equal(postLine({ ...bare, embeds: [image("cat"), link] }, HOST), "example.org/closures", "a link over its picture");
    assert.equal(postLine({ ...bare, embeds: [quote] }, HOST), "Quoted post");
    assert.deepEqual([postLine(bare, HOST), postLine({ ...bare, parent: "0xp" }, HOST)], ["Post", "Reply"]);
  });

  test("leave a quoted post's link off the end of the text, where its card says it", () => {
    const HOST = "cabin.example";
    const hash = `0x${"ab".repeat(20)}`;
    const url = `https://${HOST}/p/${hash}`;
    const quoted = post("first", 50);
    const pasted = { type: "link" as const, url, post: { ...quoted, hash } };
    const quote = { type: "post" as const, hash, post: { ...quoted, hash } };
    const says = (text: string, ...embeds: Post["embeds"]) => shownText({ ...post("", 100), text, embeds }, HOST);
    assert.equal(says(`New for @feedback\n\n${url}`, pasted), "New for @feedback");
    assert.equal(says(`look ${url.replace("ab", "AB")} \n`, quote), "look", "a quote from the iPhone, in any case");
    assert.equal(says(url, pasted), "", "only the link");
    assert.equal(says(`${url} is the one`, pasted), `${url} is the one`, "a link in the middle stays");
    assert.equal(says(`see ${url}.`, pasted), `see ${url}.`, "and one with a full stop after it");
    assert.equal(says(`see ${url}`, { type: "link", url, post: null }), "see", "a deleted post's card says so");
    assert.equal(says(`see ${url}`, { type: "link", url }), `see ${url}`, "a network before quotes sends no card");
    assert.equal(says(`see https://other.example/p/${hash}`, quote), `see https://other.example/p/${hash}`, "another network's post");
    const before = `https://before.example/p/${hash}`;
    assert.equal(says(`see ${before}`, { type: "link", url: before, post: { ...quoted, hash } }), "see", "the address a network had before it moved, which it sent a post for");
    assert.equal(says(`see ${before}`, { type: "link", url: before }), `see ${before}`, "and not without that post");
    assert.equal(says(`see ${before}`, pasted), `see ${before}`, "nor with a card for another link");
    assert.equal(says(`see https://${HOST}/p/0x${"cd".repeat(20)}`, quote), `see https://${HOST}/p/0x${"cd".repeat(20)}`, "another post");
    assert.equal(postLine({ ...post("", 100), text: url, embeds: [pasted] }, HOST), "Quoted post");
    assert.equal(postLine({ ...post("", 100), text: `nice ${url}`, embeds: [pasted] }, HOST), "nice");
  });

  test("a link at the end is left out when its card shows", () => {
    const HOST = "cabin.example";
    const page = "https://x.com/someone/status/1";
    const card = { type: "link" as const, url: page, preview: { title: "Someone (@someone) on X", description: "Hello" } };
    const says = (text: string, ...embeds: Post["embeds"]) => shownText({ ...post("", 100), text, embeds }, HOST);
    assert.equal(says(page, card), "", "only the link");
    assert.equal(says(`Look at this\n\n${page} `, card), "Look at this");
    assert.equal(says("see x.com/someone/status/1", card), "see", "typed without https, as an app sends it with");
    assert.equal(says(`${page} is the one`, card), `${page} is the one`, "a link in the middle stays");
    assert.equal(says(`see ${page}.`, card), `see ${page}.`, "and one with a full stop after it");
    assert.equal(says(`see ${page}`, { type: "link", url: page, preview: null }), `see ${page}`, "no card, so the link is all there is");
    assert.equal(says(`see ${page}`, { type: "link", url: page }), `see ${page}`);
    assert.equal(says(`see ${page}`, { type: "link", url: page, preview: { description: "Hello" } }), `see ${page}`, "a card needs a title");
    assert.equal(says(`see ${page}?s=20`, card), `see ${page}?s=20`, "a card for another link");
    const other = { type: "link" as const, url: "https://example.com/menu", preview: { title: "Menu" } };
    assert.equal(says(`two https://example.com/menu ${page}`, other, card), "two", "both cards' links");
    assert.equal(says(`two https://example.com/menu ${page}`, card), "two https://example.com/menu", "only the one with a card");
    const hash = `0x${"ab".repeat(20)}`;
    const quote = { type: "post" as const, hash, post: { ...post("first", 50), hash } };
    assert.equal(says(`https://${HOST}/p/${hash} ${page}`, quote, card), "", "a quote and a card");
    assert.equal(postLine({ ...post("", 100), text: page, embeds: [card] }, HOST), "x.com/someone/status/1", "Activity names the link");
    assert.equal(postLine({ ...post("", 100), text: `https://${HOST}/p/${hash} ${page}`, embeds: [quote, card] }, HOST), "Quoted post");
    assert.equal(postLine({ ...post("", 100), text: `nice ${page}`, embeds: [card] }, HOST), "nice");
  });
});

describe("small things", () => {
  test("times read short", () => {
    const now = Date.UTC(2026, 10, 25, 12) / 1000;
    assert.deepEqual([0, 59, 60, 3599, 3600, 86399].map((seconds) => ago(now - seconds, now)), ["now", "now", "1m", "59m", "1h", "23h"]);
    assert.match(ago(now - 2 * 86400, now), /^(Sun|Mon|Tue|Wed|Thu|Fri|Sat)$/);
    assert.match(ago(now - 30 * 86400, now), /^Oct 2[5-6]$/);
  });

  test("a browser names itself", () => {
    assert.equal(browserName("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36"), "Chrome on Mac");
    assert.equal(browserName("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.0 Safari/605.1.15"), "Safari on Mac");
    assert.equal(browserName("Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:140.0) Gecko/20100101 Firefox/140.0"), "Firefox on Windows");
    assert.equal(browserName("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36 Edg/140.0.0.0"), "Edge on Windows");
    assert.equal(browserName("Mozilla/5.0 (iPhone; CPU iPhone OS 27_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.0 Mobile/15E148 Safari/604.1"), "Safari on iPhone");
    assert.equal(browserName("Mozilla/5.0 (iPhone; CPU iPhone OS 27_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) CriOS/140.0.0.0 Mobile/15E148 Safari/604.1"), "Chrome on iPhone");
    assert.equal(browserName("Mozilla/5.0 (Linux; Android 16; Pixel 10) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Mobile Safari/537.36"), "Chrome on Android");
    assert.equal(browserName("curl/8"), "A browser");
  });

  test("a member with no photo has a picture made from their name, at every size (picture-vectors.json)", () => {
    assert.deepEqual(pictureLook("Ada", 1002, 40), { letter: "A", style: { backgroundImage: "linear-gradient(135deg, #41D2A9, #276891)", fontSize: "17px" } });
    assert.deepEqual([24, 32, 40, 64].map((size) => pictureLook("ada", 3, size).style.fontSize), ["10px", "13px", "17px", "27px"]);
    assert.deepEqual(pictureLook("", 1000000000001, 32), { letter: "1", style: { backgroundImage: "linear-gradient(135deg, #D2B341, #539127)", fontSize: "13px" } });
  });
});

describe("how often a tab left open checks", () => {
  const used = 1_800_000_000_000;

  test("each minute while the app was used in the last five", () => {
    assert.equal(due(used + TICK_MS, used, used), true);
    assert.equal(due(used + IDLE_AFTER_MS - 1, used, used + 4 * TICK_MS), true);
  });

  test("every five once it's left alone, the tick a hair early or late", () => {
    const checked = used + IDLE_AFTER_MS;
    assert.equal(due(used + 6 * TICK_MS, used, checked), false);
    assert.equal(due(used + 9 * TICK_MS, used, checked), false);
    assert.equal(due(used + 10 * TICK_MS - 2_000, used, checked), true);
  });

  test("using it again after five minutes checks at once", () => {
    assert.equal(returns(used + 2 * TICK_MS, used), false);
    assert.equal(returns(used + IDLE_AFTER_MS, used), true);
  });
});

describe("a reply to a story's time left", () => {
  test("hours rounded, then minutes, then nothing once it's ended", async () => {
    const { goneIn } = await import("../web/src/lib/time.ts");
    assert.equal(goneIn(undefined, 1000), "");
    assert.equal(goneIn(1000 + 3 * 3600 - 10, 1000), "gone in 3h");
    assert.equal(goneIn(1000 + 40 * 60, 1000), "gone in 40m");
    assert.equal(goneIn(1000 + 20, 1000), "gone in 1m");
    assert.equal(goneIn(1000, 1000), "");
  });
});

describe("link cards", () => {
  test("a wide picture goes across the top, a square or small one beside the words", () => {
    assert.equal(isWide({ title: "GitHub", image: "https://n/p", width: 1200, height: 630 }), true);
    assert.equal(isWide({ title: "Square", image: "https://n/p", width: 512, height: 512 }), false);
    assert.equal(isWide({ title: "Small", image: "https://n/p", width: 300, height: 150 }), false);
    assert.equal(isWide({ title: "Old network", image: "https://n/p" }), false, "no size, as from an older network");
    assert.equal(isWide({ title: "No picture", width: 1200, height: 630 }), false);
  });

  test("a post on X shows as a post: its author, its text, and its photo apart from the author's picture", () => {
    const text = { title: "Ada Lovelace (@ada) on X", description: "Found a great bakery today.\n\nBread, rolls", image: "https://n/a", width: 400, height: 400 };
    assert.deepEqual(xPost("https://x.com/ada/status/1", text),
      { name: "Ada Lovelace", handle: "ada", text: "Found a great bakery today.\n\nBread, rolls", avatar: "https://n/a", photo: null });
    const photo = { title: "Ada & Friends (@AdaAndFriends) on X", description: "Best photo ever.", image: "https://n/p", width: 1920, height: 1080 };
    assert.deepEqual(xPost("https://twitter.com/AdaAndFriends/status/1234567890123456780?s=20", photo),
      { name: "Ada & Friends", handle: "AdaAndFriends", text: "Best photo ever.", avatar: null, photo: "https://n/p" });
    assert.equal(xPost("https://x.com/ada", text), null, "a profile isn't a post");
    assert.equal(xPost("https://example.com/ada/status/1", text), null);
    assert.equal(xPost("https://x.com/ada/status/1", { title: "X" }), null, "a title X didn't write");
  });
});

describe("cards for links to posts on X from the web (lib/xcards.ts)", () => {
  // Posted from a browser, which can't read X's page.
  const BREAD_POST = "https://x.com/breadandrolls/status/1234567890123456781";
  /** X's oEmbed answer for it, trimmed, in X's own HTML: line breaks, a t.co link, and the photo's link last. */
  const bread = {
    url: BREAD_POST, author_name: "Bread&Rolls", author_url: "https://x.com/breadandrolls", type: "rich", provider_name: "X", version: "1.0",
    html: '<blockquote class="twitter-tweet" data-dnt="true"><p lang="en" dir="ltr">I have a hack for you<br><br>Do not buy the first loaf you see<br><br>' +
      'Take the second one, still warm, for $9 <a href="https://t.co/aaaaaaaaaa">https://t.co/aaaaaaaaaa</a> <a href="https://t.co/bbbbbbbbbb">pic.twitter.com/bbbbbbbbbb</a></p>' +
      '&mdash; Bread&amp;Rolls (@breadandrolls) <a href="https://x.com/breadandrolls/status/1234567890123456781?ref_src=twsrc%5Etfw">December 4, 2026</a></blockquote>\n\n',
  };
  const breadText = "I have a hack for you\n\nDo not buy the first loaf you see\n\nTake the second one, still warm, for $9 https://t.co/aaaaaaaaaa";

  test("reads X's oEmbed as the apps read X's page: the title, and the text with its lines but not the photo's link", () => {
    const card = previewFromOEmbed(BREAD_POST, bread)!;
    assert.deepEqual(card, { url: BREAD_POST, title: "Bread&Rolls (@breadandrolls) on X", description: breadText });
    assert.deepEqual(xPost(BREAD_POST, card), { name: "Bread&Rolls", handle: "breadandrolls", text: breadText, avatar: null, photo: null }, "drawn as a post, with the handle's letter");
    // A mention and a quote mark as X writes them, and a post that's only a video.
    const kay = { author_name: "Kay Z", author_url: "https://twitter.com/kayz", html: '<blockquote><p lang="en" dir="ltr">&quot;BREAD&quot; by <a href="https://x.com/lee35?ref_src=twsrc%5Etfw">@lee35</a> <br><br><br>- 3.2 kg flour &amp; salt</p>&mdash; Kay Z</blockquote>' };
    assert.equal(previewFromOEmbed("https://x.com/kayz/status/1234567890123456782", kay)!.description, "\"BREAD\" by @lee35\n\n- 3.2 kg flour & salt");
    const sam = { author_name: "Sam - rolls.gg", author_url: "https://x.com/samrolls", html: '<blockquote><p lang="en" dir="ltr"><a href="https://t.co/cccccccccc">pic.twitter.com/cccccccccc</a></p>&mdash;</blockquote>' };
    assert.deepEqual(previewFromOEmbed("https://x.com/samrolls/status/1234567890123456783", sam), { url: "https://x.com/samrolls/status/1234567890123456783", title: "Sam - rolls.gg (@samrolls) on X" }, "no text, no description");
    assert.equal(previewFromOEmbed(BREAD_POST, { ...bread, author_url: "https://example.com/breadandrolls" }), null, "an author X didn't name");
    assert.equal(previewFromOEmbed(BREAD_POST, "<html>"), null);
  });

  test("keeps to what a network takes: nothing hidden, 300 characters, and a long name cut before the handle", () => {
    assert.equal(previewText("Zero​width‮ and   tabs\t\there", false), "Zerowidth and tabs here");
    assert.equal(previewText("one\n\n\n\ntwo \n three", true), "one\n\ntwo\nthree");
    assert.equal(previewText("👍🏽".repeat(400), true), "👍🏽".repeat(300), "characters as a person counts them");
    assert.equal(previewText("​\n ", true), undefined);
    const named = previewFromOEmbed(BREAD_POST, { ...bread, author_name: "W".repeat(200) })!;
    assert.equal(named.title, `${"W".repeat(100)} (@breadandrolls) on X`);
    assert.equal(previewFromOEmbed(BREAD_POST, { ...bread, author_name: "⁦​" })!.title, "breadandrolls (@breadandrolls) on X", "a name of nothing but hidden marks is the handle");
  });

  test("asks X by the post's handle and ID alone, and only about posts on X", () => {
    const address = new URL(oembedAddress("https://twitter.com/1a_b2/status/1234567890123456784/photo/1?s=20")!);
    assert.equal(address.origin + address.pathname, "https://publish.x.com/oembed");
    assert.equal(address.searchParams.get("url"), "https://x.com/1a_b2/status/1234567890123456784");
    assert.equal(address.searchParams.get("dnt"), "true");
    assert.equal(oembedAddress("https://x.com/breadandrolls"), null, "a profile");
    assert.equal(oembedAddress("https://example.com/breadandrolls/status/1"), null);
  });

  // As bob, from a browser of his own.
  const store = memoryStore();
  const api = new Api(store, send);
  const outbox = new Outbox(store, api);

  test("sends its card for the member's own post from here, once, with no cookies and no referrer, and every app sees a post on X", async () => {
    assert.equal(await scanIn(api, store, bob, "Chrome on Mac"), "approved");
    const me = (await store.get<Identity>("identity"))!;
    const pending = await composePost(me.fid, me.network, { text: `A hack ${BREAD_POST}`, pictures: [] }, []);
    await outbox.add(pending);
    assert.deepEqual((await outbox.flush()).refused, []);
    const asks: { address: string; init: RequestInit }[] = [];
    const get: Get = async (address, init) => (asks.push({ address, init }), Response.json(bread));
    const cards = new XCards(api, get);
    const posts = () => api.read<ThreadsPage>("/feed?threads=2").then((read) => read.data.items.map((item) => item.post));

    assert.equal(await cards.fill(await posts(), me.fid, new Set([pending.id])), true);
    assert.equal(asks.length, 1);
    assert.equal(asks[0]!.init.credentials, "omit");
    assert.equal(asks[0]!.init.referrerPolicy, "no-referrer");
    const embed = findPost((await as(alice).feed()).posts, pending.id)!.embeds[0]!;
    assert.ok(embed.type === "link" && embed.url === BREAD_POST && embed.preview);
    assert.deepEqual(xPost(embed.url, embed.preview), { name: "Bread&Rolls", handle: "breadandrolls", text: breadText, avatar: null, photo: null });

    assert.equal(await cards.fill(await posts(), me.fid, new Set([pending.id])), false, "it has its card now");
    assert.equal(asks.length, 1);
  });

  test("leaves others' posts, waits for an app's own card, and asks X again later when it didn't answer", async () => {
    const me = (await store.get<Identity>("identity"))!;
    const post = (hash: string, fid: number, time: number, preview?: { title: string }): Post => ({
      hash, fid, time, text: BREAD_POST, mentions: [], parent: null, parentFid: null, root: null, replies: 0, likes: 0, liked: false, deleted: false,
      embeds: [{ type: "link", url: BREAD_POST, preview: preview ?? null }],
    });
    const now = 1_800_000_000_000;
    const recent = now / 1000 - 10;
    const list = [post("0xmine", me.fid, recent), post("0xtheirs", carol.fid, recent - 1000), post("0xcarded", me.fid, recent - 1000, { title: "Walks" })];
    assert.deepEqual(missingXCards(list, me.fid, new Set(), now), [], "an app's post a moment old may still send its own, with the picture");
    assert.deepEqual(missingXCards(list, me.fid, new Set(), now + APP_WAIT_SECONDS * 1000), [{ hash: "0xmine", url: BREAD_POST }]);
    assert.deepEqual(missingXCards(list, me.fid, new Set(["0xmine"]), now), [{ hash: "0xmine", url: BREAD_POST }], "one sent from here goes at once");

    const pending = await composePost(me.fid, me.network, { text: `Again ${BREAD_POST}`, pictures: [] }, []);
    await outbox.add(pending);
    assert.deepEqual((await outbox.flush()).refused, []);
    const mine = findPost((await api.read<ThreadsPage>("/feed?threads=2")).data.items.map((item) => item.post), pending.id)!;
    let answer = new Response("Not Found", { status: 404 });
    let asked = 0;
    const cards = new XCards(api, async () => (asked++, answer));
    const ours = new Set([pending.id]);
    assert.equal(await cards.fill([mine], me.fid, ours, now), false);
    assert.equal(await cards.fill([mine], me.fid, ours, now + 60_000), false);
    assert.equal(asked, 1, "not every read");
    answer = Response.json(bread);
    assert.equal(await cards.fill([mine], me.fid, ours, now + RETRY_MS), true);
    assert.equal(asked, 2);
  });

  test("signs, posts, votes, moves a vote, and reads voters through the real network", async () => {
    const me = (await store.get<Identity>("identity"))!;
    const members = (await api.read<{ members: Member[] }>("/members")).data.members;

    const pendingPoll = await composePost(me.fid, me.network, { text: "Lunch spot?", pictures: [], poll: ["Tartine", "Zuni Café", "Nopa"] }, members);
    assert.equal(pendingPoll.kind, "post");
    assert.deepEqual(pendingPoll.post?.poll, { options: ["Tartine", "Zuni Café", "Nopa"], counts: [0, 0, 0], fids: [[], [], []], voted: null });
    assert.equal(pendingPoll.post?.text, "Lunch spot?\n\n1. Tartine\n2. Zuni Café\n3. Nopa");

    await outbox.add(pendingPoll);
    assert.deepEqual((await outbox.flush()).refused, []);
    await outbox.settle(await outbox.list());

    const feed = (await api.read<ThreadsPage>("/feed?threads=2")).data;
    const live = findPost(feed.items.map((item) => item.post), pendingPoll.id)!;
    assert.ok(live.poll);
    assert.deepEqual(live.poll.options, ["Tartine", "Zuni Café", "Nopa"]);
    assert.equal(live.poll.voted, null);

    // Optimistic vote in feedWith and threadWith before flushing.
    const v0 = await composeVote(me.fid, me.network, live, 0);
    const drawnFeed = feedWith(feed, [v0]);
    const drawnPost = findPost(drawnFeed.items.map((item) => item.post), live.hash)!;
    assert.equal(drawnPost.poll?.voted, 0);
    assert.deepEqual(drawnPost.poll?.counts, [1, 0, 0]);
    const drawnThread = threadWith({ post: live, replies: [] }, [v0]);
    assert.equal(drawnThread.post.poll?.voted, 0);

    // Flush vote 0, then move to option 2.
    await outbox.add(v0);
    assert.deepEqual((await outbox.flush()).refused, []);
    await outbox.settle(await outbox.list());

    const v2 = await composeVote(me.fid, me.network, live, 2, new Date(Date.now() + 2000));
    await outbox.add(v2);
    assert.deepEqual((await outbox.flush()).refused, []);
    await outbox.settle(await outbox.list());

    const after = (await api.read<Thread>(`/posts/${live.hash}`)).data.post;
    assert.equal(after.poll?.voted, 2);
    assert.deepEqual(after.poll?.counts, [0, 0, 1]);

    const voters = (await api.request<{ voters: { fid: number; option: number }[]; next: string | null }>("GET", `/posts/${live.hash}/votes`)).data;
    assert.equal(voters.voters.length, 1);
    assert.equal(voters.voters[0]?.fid, me.fid);
    assert.equal(voters.voters[0]?.option, 2);

    // Deleting a poll clears `poll` in outbox projection too.
    const del = await composeRemoval(me.fid, me.network, after);
    const removed = threadWith({ post: after, replies: [] }, [del]);
    assert.equal(removed.post.deleted, true);
    assert.equal(removed.post.poll, undefined);
  });
});

describe("polls on the web (lib/poll.ts, lib/write.ts, lib/outbox.ts)", () => {
  test("poll helpers: question, totals, faces, optimistic vote moves, and option cleaning", () => {
    assert.equal(pollQuestion("Dinner?\n\n1. Zuni\n2. Tartine"), "Dinner?");
    assert.equal(pollQuestion("1. First\n2. Second\n\n1. Yes\n2. No"), "1. First\n2. Second");
    assert.equal(pollQuestion("Plain post"), "Plain post");

    const poll = { options: ["Zuni", "Tartine", "Nopa"], counts: [2, 1, 0], fids: [[10, 11], [12], []], voted: null as number | null };
    assert.equal(pollTotal(poll), 3);
    assert.equal(pollCountLabel(0), "No votes yet");
    assert.equal(pollCountLabel(1), "1 vote");
    assert.equal(pollCountLabel(3), "3 votes");
    assert.deepEqual(pollFaces(poll, 0, 99), [10, 11]);

    const voted = votePoll(poll, 0, 99);
    assert.equal(voted.voted, 0);
    assert.deepEqual(voted.counts, [3, 1, 0]);
    assert.deepEqual(voted.fids[0], [99, 10, 11]);
    assert.deepEqual(pollFaces(voted, 0, 99), [99, 10, 11]);

    // Tapping the same option changes nothing.
    assert.equal(votePoll(voted, 0, 99), voted);

    // Moving the vote decrements the old option, removes the voter's face, and adds them first on the new one.
    const moved = votePoll(voted, 2, 99);
    assert.equal(moved.voted, 2);
    assert.deepEqual(moved.counts, [2, 1, 1]);
    assert.deepEqual(moved.fids[0], [10, 11]);
    assert.deepEqual(moved.fids[2], [99]);

    // Up to 3 others plus yourself first on your option.
    const crowded = { options: ["A", "B"], counts: [5, 0], fids: [[1, 2, 3, 4], []], voted: 0 };
    assert.deepEqual(pollFaces(crowded, 0, 99), [99, 1, 2, 3]);
    assert.deepEqual(pollFaces(crowded, 0, 2), [2, 1, 3, 4]);

    // Option cleaning turns line breaks into spaces and caps at 40 graphemes.
    assert.equal(cleanOption("One\nTwo\r\nThree"), "One Two Three");
    assert.equal(cleanOption("😀".repeat(45)), "😀".repeat(40));
  });

  test("shownText strips numbered lines only when a post has poll", () => {
    const base: Post = {
      hash: "0x" + "11".repeat(20), fid: 1, time: 1, text: "Dinner?\n\n1. Zuni\n2. Tartine",
      mentions: [], parent: null, parentFid: null, root: null, embeds: [], replies: 0, likes: 0, liked: false, deleted: false,
    };
    assert.equal(shownText(base, "example.test"), "Dinner?\n\n1. Zuni\n2. Tartine");
    assert.equal(shownText({ ...base, poll: { options: ["Zuni", "Tartine"], counts: [0, 0], fids: [[], []], voted: null } }, "example.test"), "Dinner?");
  });
});

test("a read still on its way at sign-out isn't kept, and a deleted post's kept copy goes", async () => {
  const store = memoryStore();
  let land = () => {};
  const slow = new Api(store, async () => {
    await new Promise<void>((resolve) => { land = resolve; });
    return Response.json({ secret: true });
  });
  slow.token = "t";
  const reading = slow.read("/feed");
  await new Promise((resolve) => setTimeout(resolve, 0));
  slow.forget();
  await store.clear();
  land();
  await reading;
  assert.equal(slow.token, undefined);
  assert.equal(await slow.kept("/feed"), undefined);

  let gone = false;
  const api = new Api(store, async () => (gone ? Response.json({ message: "No such post." }, { status: 404 }) : Response.json({ text: "hi" })));
  await api.read("/posts/0xab");
  assert.deepEqual(await api.kept("/posts/0xab"), { text: "hi" });
  gone = true;
  await assert.rejects(api.read("/posts/0xab"));
  assert.equal(await api.kept("/posts/0xab"), undefined);
});
