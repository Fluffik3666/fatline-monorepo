import assert from "node:assert/strict";
import { test } from "node:test";
import { RecentThreads } from "../src/server/recent-threads.ts";
import { alice, bob, carol, useCabin } from "./fixtures.ts";

test("reopening a thread reuses only that answer, for 15 seconds from construction", async () => {
  const recent = new RecentThreads();
  const key = "https://example.test/__answers/abc";
  const text = JSON.stringify({ message: "Hello 👋" });
  const body = recent.encode(key, text, 10);
  assert.equal(await new Response(body).text(), text);
  assert.equal(recent.get(key, 11), body);
  assert.equal(await new Response(recent.get(key, 24)).text(), text);
  assert.equal(recent.get(key + "d", 12), undefined);
  assert.equal(recent.get(key.replace("example", "other"), 12), undefined);
  assert.equal(recent.get(key, 25), undefined);
});

test("recent threads cap both encoded bytes per answer and number of answers", () => {
  const recent = new RecentThreads();
  for (let i = 0; i < 4; i++) recent.encode(String(i), "ok", 0);
  const large = recent.encode("large", "👋".repeat(65537), 1);
  assert.ok(large.byteLength > 256 * 1024);
  assert.equal(recent.get("large", 1), undefined);
  assert.ok(recent.get("0", 1));
  recent.encode("0", "new", 2);
  recent.encode("4", "ok", 2);
  assert.equal(recent.get("1", 2), undefined);
  assert.equal(new TextDecoder().decode(recent.get("0", 2)), "new");
  recent.clear();
  assert.equal(recent.get("0", 2), undefined);
});

const { as } = useCabin();

test("a reopened thread follows the viewer, likes, new replies and mutes", async () => {
  const hash = await as(alice).post({ text: "Anyone around?" });
  const ref = { fid: alice.fid, hash };
  assert.equal((await as(bob).thread(hash)).post.liked, false);
  await as(bob).like(ref);
  const liked = await as(bob).thread(hash);
  assert.equal(liked.post.liked, true);
  assert.deepEqual(await as(bob).thread(hash), liked);
  assert.equal((await as(carol).thread(hash)).post.liked, false);
  await as(carol).reply(ref, { text: "Yes!" });
  assert.equal((await as(bob).thread(hash)).replies.length, 1);
  await as(bob).mute(carol.fid);
  assert.equal((await as(bob).thread(hash)).replies.length, 0);
  assert.equal((await as(alice).thread(hash)).replies.length, 1);
});
