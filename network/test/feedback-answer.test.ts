import assert from "node:assert/strict";
import { describe, test } from "node:test";
import type { NetworkClient } from "../client/client.ts";
import type { ActivityItem } from "../src/protocol/api.ts";
import { alice, bob, carol, erin, useCabin } from "./fixtures.ts";

/**
 * The admin answers feedback with an ordinary signed reply, from an app (docs/NETWORK.md, Feedback).
 * Under a post that started with @feedback, it reaches the post's author as any reply does, in the
 * thread, Activity and every feed, and the admin; nobody else's feeds or Activity have the post or the
 * reply. Hidden, not private: either still opens by its hash. Apps send no `Fatline-Features` here.
 * Against the real Worker on a local D1, with a network of this file's own: alice runs it.
 */

const fixture = useCabin();
const { as } = fixture;

/** The feeds an app can ask for: posts alone, with replies, and one conversation an item (iPhone and web). */
const FEEDS = ["posts", "replies", "threads=1", "threads=2"] as const;
type Feed = (typeof FEEDS)[number];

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

/** Every post `client`'s Activity names, likes included. */
async function activityHashes(client: NetworkClient): Promise<string[]> {
  const items = (await client.activity(undefined, { likes: true })).items as ActivityItem[];
  return items.flatMap((item) => [item.post.hash, ...(item.parent ? [item.parent.hash] : [])]);
}

describe("the admin answers feedback with an ordinary reply", () => {
  let asked = "";
  let answer = "";

  test("bob's @feedback is saved, with the receipt", async () => {
    for (const person of [alice, bob, carol, erin]) assert.equal(as(person).features, "", "no app here says it shows anything");
    assert.equal((await as(alice).updateSettings({ feedback: true })).feedback, true);
    asked = await as(bob).post({ text: "@feedback Tapping Home while I'm on it should go back to the top." });
    const { post } = await as(bob).thread(asked);
    assert.equal(post.likes, 1, "feedback's like, the receipt");
  });

  test("alice answers with a signed reply, as from any app", async () => {
    answer = await as(alice).reply({ fid: bob.fid, hash: asked }, { text: "Fixed: tap Home again. Thanks!" });
    const { replies } = await as(bob).thread(asked);
    const reply = replies.find((each) => each.hash === answer);
    assert.ok(reply, "in bob's thread");
    assert.equal(reply.fid, alice.fid);
    assert.ok(reply.message, "signed, as every member's post is");
  });

  test("bob has it in Activity and every feed, and alice has it too", async () => {
    const activity = (await as(bob).activity()).items as ActivityItem[];
    assert.ok(activity.some((item) => item.kind === "reply" && item.post.hash === answer), "a reply to bob");
    for (const person of [bob, alice]) {
      assert.deepEqual(await feedsWith(as(person), asked), [...FEEDS], `${person.username}: the post`);
      // A feed of posts alone lists no reply; the others have it.
      assert.deepEqual(await feedsWith(as(person), answer), ["replies", "threads=1", "threads=2"], `${person.username}: the reply`);
    }
    assert.equal((await as(alice).thread(asked)).replies.length, 1);
  });

  test("carol and erin have neither in any feed or in Activity, and can still open both by hash", async () => {
    for (const person of [carol, erin]) {
      for (const hash of [asked, answer]) assert.deepEqual(await feedsWith(as(person), hash), [], `${person.username}: ${hash === asked ? "post" : "reply"}`);
      const named = await activityHashes(as(person));
      assert.ok(!named.includes(asked) && !named.includes(answer), `${person.username}'s Activity`);
      // Hidden, not private.
      assert.equal((await as(person).thread(asked)).replies[0]?.hash, answer);
      assert.equal((await as(person).thread(answer)).post.hash, answer);
    }
  });
});
