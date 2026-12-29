import assert from "node:assert/strict";
import { test } from "node:test";
import type { Person } from "../client/local.ts";
import type { MemberPostsPage } from "../src/protocol/api.ts";
import { makePost } from "../src/protocol/messages.ts";
import { alice, bob, carol, erin, useCabin } from "./fixtures.ts";

const f = useCabin();
const { as } = f;
const read = (viewer: Person, fid: number, query = "") =>
  f.network.fetch(`/api/v1/members/${fid}/posts?${query}`, { headers: { authorization: `Bearer ${as(viewer).membership.token}` } });
async function page(viewer: Person, member: Person, query = "") {
  const r = await read(viewer, member.fid, query);
  assert.equal(r.status, 200);
  assert.equal(r.headers.get("cache-control"), "no-store");
  assert.equal(r.headers.get("etag"), null);
  return await r.json() as MemberPostsPage;
}

test("history is signed-in only and requires a real member and one valid tab and cursor", async () => {
  assert.equal((await as(alice).network()).memberPosts, true);
  assert.equal((await f.network.fetch(`/api/v1/members/${alice.fid}/posts`)).status, 401);
  for (const fid of [0, 999999999999999]) {
    assert.equal((await read(bob, fid)).status, 404);
  }
  for (const q of ["kind=likes", "kind=posts&kind=posts", "cursor=xxx", "cursor=&cursor="]) {
    assert.equal((await read(bob, alice.fid, q)).status, 400);
  }
  assert.deepEqual(await page(bob, alice, "cursor="), { posts: [], next: null });
});

test("two strictly ordered pages per tab, even across a new post between reads", async () => {
  const hash = await as(alice).post({ text: "Where?" });
  const date = new Date(Date.now() - 5000);
  for (const kind of ["posts", "replies"]) {
    const parent = kind === "replies" ? { fid: alice.fid, hash } : undefined;
    const hashes: string[] = [];
    for (let i = 0; i < 51; i++) {
      hashes.push(await as(erin).submit(await makePost(erin.fid, { text: `place ${i}`, parent }, as(erin).membership.networkKey, date)));
    }
    const first = await page(bob, erin, `kind=${kind}`);
    assert.equal(first.posts.length, 50);
    assert.ok(first.next);
    await as(erin).post({ text: "Later", parent });
    const last = await page(bob, erin, `kind=${kind}&cursor=${first.next}`);
    assert.equal(last.next, null);
    assert.deepEqual([...first.posts, ...last.posts].map(p => p.hash), hashes.sort().reverse());
  }
});

test("muted ancestors hide replies even through placeholders, quotes and pasted links", async () => {
  const root = await as(alice).post({ text: "top" });
  const mid = await as(carol).reply({ fid: alice.fid, hash: root }, { text: "middle" });
  const leaf = await as(bob).reply({ fid: carol.fid, hash: mid }, { text: "under" });
  const quote = await as(carol).post({ text: "quote", embeds: [{ post: { fid: bob.fid, hash: leaf } }] });
  const link = await as(carol).post({ text: "link", embeds: [{ url: `https://${f.network.host}/p/${leaf}` }] });
  const quoted = async () => (await page(erin, carol)).posts.filter(p => p.hash === quote || p.hash === link)
    .map(p => (p.embeds[0] as { post: { hash: string } | null }).post?.hash ?? null);
  assert.deepEqual(await quoted(), [leaf, leaf]);
  for (const person of [bob, carol, alice]) {
    await as(erin).mute(person.fid);
    assert.equal((await page(erin, bob, "kind=replies")).posts.length, 0);
    assert.deepEqual(await quoted(), person === carol ? [] : [null, null]);
    await as(erin).unmute(person.fid);
  }
  await as(carol).remove(mid);
  await as(alice).remove(root);
  assert.equal((await page(erin, bob, "kind=replies")).posts[0]?.hash, leaf);
  await as(erin).mute(alice.fid);
  assert.equal((await page(erin, bob, "kind=replies")).posts.length, 0);
  await as(erin).unmute(alice.fid);
  assert.ok(!(await page(erin, alice)).posts.some(p => p.hash === root));
});

test("no story or feedback conversations on any profile, including the author and admin", async () => {
  await as(alice).updateSettings({ feedback: true });
  const story = await as(carol).story({ text: "Sunrise" });
  const reply = await as(bob).post({ text: "Morning", embeds: [{ post: { fid: carol.fid, hash: story } }] });
  const feedback = await as(bob).post({ text: "@feedback Something is off" });
  for (const hash of [reply, feedback]) {
    await as(alice).reply({ fid: bob.fid, hash }, { text: "thanks" });
  }
  const quote = await as(carol).post({ text: "a quote", embeds: [{ post: { fid: bob.fid, hash: feedback } }] });
  for (const viewer of [alice, bob, carol]) {
    assert.equal((await page(viewer, bob)).posts.length, 0);
    assert.equal((await page(viewer, alice, "kind=replies")).posts.length, 0);
    const posts = (await page(viewer, carol)).posts;
    assert.ok(!posts.some(p => p.hash === story));
    assert.equal((posts.find(p => p.hash === quote)?.embeds[0] as { post: unknown }).post, null);
  }
});

test("viewer-specific votes and likes, removal and the retention cutoff before cleanup", async () => {
  const hash = await as(bob).poll({ text: "Which?", options: ["First", "Second"] });
  const target = { fid: bob.fid, hash };
  await as(alice).like(target);
  await as(alice).vote(target, 0);
  await as(carol).vote(target, 1);
  for (const viewer of [alice, carol]) {
    const post = (await page(viewer, bob)).posts[0]!;
    assert.equal(post.liked, viewer === alice);
    assert.equal(post.poll?.voted, viewer === alice ? 0 : 1);
  }
  await as(erin).leave();
  assert.equal((await read(bob, erin.fid)).status, 404);
  await as(alice).updateSettings({ retention: "14 days" });
  await f.network.advanceClock(15 * 86400);
  await as(bob).signIn();
  assert.equal((await page(bob, bob)).posts.length, 0);
});
