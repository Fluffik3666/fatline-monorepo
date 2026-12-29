import assert from "node:assert/strict";
import { test } from "node:test";
import type { Post } from "../src/protocol/api.ts";
import { gifPlayback, firstFrame } from "../src/server/imagebytes.ts";
import { animation } from "./handmade.ts";
import { alice, bob, carol, useCabin } from "./fixtures.ts";

const cabin = useCabin();
const { as } = cabin;
async function search(person: typeof alice, filters: object, status = 200) {
  const response = await cabin.network.fetch("/api/v1/search", { method: "POST", body: JSON.stringify(filters),
    headers: { authorization: `Bearer ${as(person).membership.token}`, "content-type": "application/json" } });
  const body = await response.json();
  assert.equal(response.status, status, JSON.stringify(body));
  return (body as { posts: Post[] }).posts;
}

test("post search, saved order and visibility use the same member checks", async () => {
  const first = await as(bob).post({ text: "Train at sunset" });
  const reply = await as(carol).post({ text: "Train schedule", parent: { fid: bob.fid, hash: first } });
  assert.deepEqual((await search(alice, { q: "SCHEDULE train" })).map(p => p.hash), [reply]);
  assert.deepEqual((await search(alice, { q: "train", author: bob.fid })).map(p => p.hash), [first]);
  assert.deepEqual((await search(alice, { hashes: [first, reply] })).map(p => p.hash), [first, reply]);
  assert.deepEqual(await search(alice, { hashes: [] }), []);
  assert.deepEqual(await search(alice, { q: "train", media: true }), []);
  await search(alice, { hashes: ["bogus"] }, 400);
  await search(alice, { cursor: "wrong" }, 400);
  await as(alice).updateSettings({ feedback: true });
  const quiet = await as(bob).post({ text: "@feedback private suggestion" });
  assert.deepEqual(await search(carol, { hashes: [quiet] }), []);
  assert.equal((await search(alice, { hashes: [quiet] })).length, 1);
  await as(carol).mute(bob.fid);
  assert.deepEqual(await search(carol, { hashes: [first, reply] }), []);
});

test("GIFs have separately signed first frames and explicit original playback without an encoder", async () => {
  const gif = animation(1, 3);
  assert.deepEqual(gifPlayback(gif), { animated: true, convert: true });
  assert.equal(gifPlayback(firstFrame(gif)!).animated, false);
  const file = await as(bob).uploadImage(gif, "image/gif");
  const hash = await as(bob).post({ text: "Sunset loop", embeds: [{ url: file.url }] });
  const [post] = await search(alice, { media: true, hashes: [hash] });
  const picture = post?.embeds[0];
  assert.ok(picture?.type === "image");
  assert.equal(picture.loop?.bytes, gif.length);
  const path = new URL(picture.src);
  assert.ok(path.pathname.endsWith("/poster"));
  const read = (url: string) => cabin.network.fetch(url + path.search);
  assert.deepEqual(new Uint8Array(await (await read(path.pathname)).arrayBuffer()), firstFrame(gif));
  assert.equal((await read(path.pathname.replace("/poster", "/loop"))).status, 403);
});
