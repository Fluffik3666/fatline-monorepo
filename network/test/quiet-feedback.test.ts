import assert from "node:assert/strict";
import { after, describe, test } from "node:test";
import { Ed25519Key, signSession } from "../client/keys.ts";
import type { NetworkClient } from "../client/client.ts";
import type { FeedPage, ThreadsPage } from "../src/protocol/api.ts";
import { toHex } from "../src/protocol/protobuf.ts";
import { open } from "../src/protocol/push.ts";
import type { Note } from "../src/protocol/push.ts";
import { statements } from "../client/feedback.ts";
import { alice, bob, carol, erin, handles, useCabin } from "./fixtures.ts";
import { FakeRelay } from "./relay.ts";

/**
 * Quiet feedback (docs/NETWORK.md, Feedback): a post, not a reply, that starts with @feedback on a
 * network with Feedback on is in its author's feed and the admin's, and nobody else's, and only the
 * admin hears of it as a new post. Against the real Worker on a local D1, with a network of this file's
 * own: alice runs it, and bob, carol and erin are members.
 */

const relay = new FakeRelay();
await relay.start();
after(() => relay.stop());

const fixture = useCabin({ PUSH_RELAYS: relay.url,  });
const { as } = fixture;

/** The feeds an app can ask for, by name: posts alone, with replies, and one conversation an item (iPhone and web). */
const FEEDS = ["posts", "replies", "threads=1", "threads=2"] as const;
type Feed = (typeof FEEDS)[number];

/** Every post and reply `client`'s feed has, by hash, in the feed named. */
async function hashesIn(client: NetworkClient, feed: Feed): Promise<string[]> {
  if (feed === "posts" || feed === "replies") return (await client.feed(undefined, { replies: feed === "replies" })).posts.map((post) => post.hash);
  const page = await client.threads(undefined, feed === "threads=1" ? 1 : 2);
  return page.items.flatMap((item) => [item.post.hash, ...item.replies.map((reply) => reply.hash)]);
}

/** The feeds of `client` that have `hash`. */
async function feedsWith(client: NetworkClient, hash: string): Promise<Feed[]> {
  const found: Feed[] = [];
  for (const feed of FEEDS) if ((await hashesIn(client, feed)).includes(hash)) found.push(feed);
  return found;
}

describe("quiet feedback", () => {
  let top = "";
  let under = "";

  test("with Feedback off, a post that starts with @feedback is in everyone's feed", async () => {
    const plain = await as(bob).post({ text: "@feedback is this on?" });
    for (const person of [alice, bob, carol]) assert.deepEqual(await feedsWith(as(person), plain), [...FEEDS], person.username);
    assert.equal((await as(alice).updateSettings({ feedback: true })).feedback, true);
    assert.deepEqual(await feedsWith(as(carol), plain), [...FEEDS], "turning Feedback on hides nothing posted before");
  });

  test("with it on, the post is in its author's feed and the admin's, and nobody else's", async () => {
    top = await as(bob).post({ text: "@feedback The feed jumps when I come back." });
    under = await as(alice).reply({ fid: bob.fid, hash: top }, { text: "Which screen were you on?" });
    assert.deepEqual(await feedsWith(as(bob), top), [...FEEDS], "its author");
    assert.deepEqual(await feedsWith(as(alice), top), [...FEEDS], "the admin");
    for (const person of [carol, erin]) assert.deepEqual(await feedsWith(as(person), top), [], person.username);
  });

  test("nor is anything under it, where replies show on their own or in a stack", async () => {
    assert.deepEqual(await feedsWith(as(bob), under), ["replies", "threads=1", "threads=2"], "its author has the reply");
    assert.deepEqual(await feedsWith(as(alice), under), ["replies", "threads=1", "threads=2"], "and so does the admin, who wrote it");
    assert.deepEqual(await feedsWith(as(carol), under), []);
    // carol answers it, having opened it from a link: her reply is in the conversation, not in her feed.
    const hers = await as(carol).reply({ fid: bob.fid, hash: top }, { text: "Same here." });
    assert.deepEqual(await feedsWith(as(carol), hers), []);
    // threads=1 shows only a conversation's newest reply, which either of two in one second can be.
    assert.deepEqual((await feedsWith(as(bob), hers)).filter((feed) => feed !== "threads=1"), ["replies", "threads=2"]);
  });

  test("it still opens by its hash, for anyone, with its replies", async () => {
    const opened = await as(carol).thread(top);
    assert.equal(opened.post.hash, top);
    assert.ok(opened.replies.some((reply) => reply.hash === under));
    assert.equal((await as(carol).thread(under)).post.hash, under);
  });

  test("only a post that starts with it: not a reply, not one that says it later, not a longer word", async () => {
    const dinner = await as(carol).post({ text: "Dinner at 7?" });
    const reply = await as(bob).reply({ fid: carol.fid, hash: dinner }, { text: "@feedback replies here load slowly." });
    const later = await as(bob).post({ text: "Thanks to @feedback for the fix." });
    const word = await as(bob).post({ text: "@feedbackloop is a band." });
    assert.deepEqual(await feedsWith(as(erin), reply), ["replies", "threads=1", "threads=2"], "a reply that says @feedback shows as any reply");
    assert.deepEqual(await feedsWith(as(erin), later), [...FEEDS]);
    assert.deepEqual(await feedsWith(as(erin), word), [...FEEDS]);
    const spaced = await as(bob).post({ text: "\n  @FEEDBACK: caps and a line break first." });
    assert.deepEqual(await feedsWith(as(erin), spaced), []);
    assert.deepEqual(await feedsWith(as(bob), spaced), [...FEEDS]);
  });

  test("a reply to a story that starts with it is a post of its own, so it's hidden too", async () => {
    const story = await as(erin).story({ text: "Fog on the bridge" });
    const reply = await as(bob).post({ text: "@feedback this story's text is cut off.", embeds: [{ post: { fid: erin.fid, hash: story } }] });
    assert.deepEqual(await feedsWith(as(carol), reply), []);
    assert.deepEqual(await feedsWith(as(bob), reply), [...FEEDS]);
    assert.deepEqual(await feedsWith(as(alice), reply), [...FEEDS]);
  });

  test("a member who reads right after the author, or the admin, doesn't get their answer", async () => {
    // Each feed without replies is built once for every member with the same mutes (posts.ts, readSkeleton).
    const post = await as(bob).post({ text: "@feedback Photos open sideways." });
    for (const feed of FEEDS) {
      assert.ok((await hashesIn(as(bob), feed)).includes(post), `${feed}: its author`);
      assert.ok(!(await hashesIn(as(carol), feed)).includes(post), `${feed}: carol, after its author`);
    }
    const next = await as(bob).post({ text: "@feedback And upside down." });
    for (const feed of FEEDS) {
      assert.ok((await hashesIn(as(alice), feed)).includes(next), `${feed}: the admin`);
      assert.ok(!(await hashesIn(as(erin), feed)).includes(next), `${feed}: erin, after the admin`);
    }
    // And the other way: the author, after a member whose answer is shared, still has their own.
    const last = await as(carol).post({ text: "@feedback Mine too." });
    for (const feed of FEEDS) {
      assert.ok(!(await hashesIn(as(erin), feed)).includes(last), `${feed}: erin`);
      assert.ok((await hashesIn(as(carol), feed)).includes(last), `${feed}: its author, after erin`);
      assert.ok((await hashesIn(as(alice), feed)).includes(last), `${feed}: the admin, after erin`);
    }
  });

  test("the admin has them in a browser too, whose session is a member's", async () => {
    const chrome = Ed25519Key.random();
    assert.equal(await as(alice).approveBrowser(chrome.publicKey, "Chrome on Mac"), "approved");
    const host = fixture.network.host;
    const session = await fixture.network.fetch("/api/v1/session", {
      method: "POST", headers: { "content-type": "application/json" },
      body: JSON.stringify({ fid: alice.fid, networkKey: toHex(chrome.publicKey), ...signSession(alice.fid, host, chrome) }),
    });
    assert.equal(session.status, 200);
    const { token } = (await session.json()) as { token: string };
    const read = async <T>(path: string) => (await (await fixture.network.fetch(`/api/v1${path}`, { headers: { authorization: `Bearer ${token}` } })).json()) as T;
    assert.ok((await read<ThreadsPage>("/feed?threads=2")).items.some((item) => item.post.hash === top));
    assert.ok((await read<FeedPage>("/feed")).posts.some((post) => post.hash === top));
  });

  test("a page still comes full, and the next one follows, with hidden posts among them", async () => {
    const mine: string[] = [];
    const hidden: string[] = [];
    for (let index = 0; index < 54; index++) {
      mine.push(await as(index % 2 ? carol : erin).post({ text: `Post ${index}` }));
      if (index % 18 === 9) hidden.push(await as(bob).post({ text: `@feedback Hidden ${index}` }));
    }
    assert.equal(hidden.length, 3);
    for (const feed of ["posts", "threads=2"] as const) {
      const first = feed === "posts" ? await as(carol).feed() : await as(carol).threads(undefined, 2);
      const firstHashes = "posts" in first ? first.posts.map((post) => post.hash) : first.items.map((item) => item.post.hash);
      assert.equal(firstHashes.length, 50, `${feed}: a full page`);
      assert.ok(first.next, `${feed}: and a next one`);
      const second = feed === "posts" ? await as(carol).feed(first.next!) : await as(carol).threads(first.next!, 2);
      const secondHashes = "posts" in second ? second.posts.map((post) => post.hash) : second.items.map((item) => item.post.hash);
      const all = new Set([...firstHashes, ...secondHashes]);
      assert.equal(all.size, firstHashes.length + secondHashes.length, `${feed}: no post twice`);
      for (const hash of mine) assert.ok(all.has(hash), `${feed}: every ordinary post`);
      for (const hash of hidden) assert.ok(!all.has(hash), `${feed}: none of bob's to feedback`);
      // bob's pages have his own among the rest, so his first is as full and his two hold three more.
      const pageOf = async (cursor?: string) => {
        const page = feed === "posts" ? await as(bob).feed(cursor) : await as(bob).threads(cursor, 2);
        return { hashes: "posts" in page ? page.posts.map((post) => post.hash) : page.items.map((item) => item.post.hash), next: page.next };
      };
      const bobFirst = await pageOf();
      assert.equal(bobFirst.hashes.length, 50);
      const bobs = [...bobFirst.hashes, ...(await pageOf(bobFirst.next!)).hashes];
      assert.deepEqual(hidden.filter((hash) => bobs.includes(hash)), hidden, `${feed}: bob has his own`);
      for (const hash of mine) assert.ok(bobs.includes(hash), `${feed}: and every ordinary post`);
    }
    // Times are whole seconds, and a fast run puts most of these 57 posts in one. A feed sorts a second's
    // posts by hash, so the next test's post, in that same second, could sort past 50 of them, off the first
    // page. On a second, so what comes next is the newest.
    await fixture.network.advanceClock(2);
  });

  test("deleting the copy, or turning Feedback off, doesn't put it back in everyone's feed", async () => {
    for (const sql of statements("delete", [top])) assert.equal((await fixture.network.sql(sql)).length, 1);
    assert.deepEqual(await feedsWith(as(carol), top), []);
    await as(alice).updateSettings({ feedback: false });
    assert.deepEqual(await feedsWith(as(carol), top), []);
    const plain = await as(bob).post({ text: "@feedback is this off?" });
    assert.deepEqual(await feedsWith(as(carol), plain), [...FEEDS], "one posted while it's off is an ordinary post");
    await as(alice).updateSettings({ feedback: true });
  });
});

describe("who hears of one", () => {
  const keys = new Map<string, Uint8Array>();
  const handleFor = (name: string) => name.padEnd(22, "0");

  /** `client` hears every new post on the handle named `name`. */
  async function listen(client: NetworkClient, name: string) {
    const key = crypto.getRandomValues(new Uint8Array(32));
    keys.set(handleFor(name), key);
    await client.setPush({ relay: relay.url, handle: handleFor(name), key: toHex(key), level: "all" });
  }

  /** The next event's notes, opened, by the name of the device that heard each. */
  async function heard(): Promise<Map<string, Note>> {
    const out = new Map<string, Note>();
    for (const sent of await relay.next()) {
      const bytes = await open(keys.get(sent.handle)!, sent.sealed);
      assert.ok(bytes, "the note opens");
      out.set(sent.handle.replace(/0+$/, ""), JSON.parse(new TextDecoder().decode(bytes)) as Note);
    }
    return out;
  }

  after(() => assert.deepEqual(relay.problems, []));

  test("only the admin's devices set to all posts hear of it as a new post", async () => {
    relay.taken();
    for (const person of [alice, bob, carol, erin]) await listen(as(person), `${person.username}-phone`);
    const post = await as(bob).post({ text: "@feedback The badge never clears." });
    const notes = await heard();
    assert.deepEqual([...notes.keys()], ["alice-phone"], "not carol or erin, who don't have it in their feeds");
    assert.deepEqual([notes.get("alice-phone")!.kind, notes.get("alice-phone")!.post], ["post", post]);

    const ordinary = await as(bob).post({ text: "Anyone up for a hike?" });
    const all = await heard();
    assert.deepEqual([...all.keys()].sort(), ["alice-phone", "carol-phone", "erin-phone"]);
    assert.equal(all.get("carol-phone")!.post, ordinary);
  });

  test("nobody does when the admin wrote it", async () => {
    await as(alice).post({ text: "@feedback A note to myself." });
    await relay.quiet();
  });

  test("someone it mentions still hears, as of any mention, and can open it", async () => {
    const post = await as(bob).post({ text: "@feedback @carol's photo shows sideways.", handles: await handles(as(bob)) });
    const notes = await heard();
    assert.deepEqual([...notes.keys()].sort(), ["alice-phone", "carol-phone"]);
    assert.equal(notes.get("carol-phone")!.kind, "mention");
    assert.equal(notes.get("alice-phone")!.kind, "post");
    assert.equal((await as(carol).thread(post)).post.hash, post);
    assert.ok((await as(carol).activity()).items.some((item) => item.kind === "mention" && item.post.hash === post), "and it's in her Activity");
    assert.deepEqual(await feedsWith(as(carol), post), [], "though not in her feed");
  });

  test("a reply under one reaches its author as any reply does", async () => {
    const post = await as(bob).post({ text: "@feedback Likes take a second to show." });
    await heard();
    const reply = await as(alice).reply({ fid: bob.fid, hash: post }, { text: "Looking into it." });
    const notes = await heard();
    assert.deepEqual([...notes.keys()], ["bob-phone"]);
    assert.deepEqual([notes.get("bob-phone")!.kind, notes.get("bob-phone")!.post], ["reply", reply]);
  });
});
