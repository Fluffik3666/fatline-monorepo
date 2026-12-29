import assert from "node:assert/strict";
import { before, describe, test } from "node:test";
import type { Person } from "../client/local.ts";
import type { FeedThread } from "../src/protocol/api.ts";
import { makePost } from "../src/protocol/messages.ts";
import type { PostRef } from "../src/protocol/messages.ts";
import { alice, bob, carol, erin, frank, now, useCabin } from "./fixtures.ts";

/**
 * The feed one conversation an item (`/feed?threads=1`), against the real Worker on a local D1, with a
 * network of this file's own. docs/NETWORK.md, Conversations in the feed, has the rules.
 *
 * Each row posts as members, reads alice's feed, and writes it back in the table's notation:
 * - Posts, oldest first. `a<R` means a replies to R. `R!` is deleted once everything is posted, and `b~`
 *   is by frank, whom alice muted.
 * - The feed: conversations newest first, ` / ` between. `...` is "Show more".
 * A row's own posts are newer than every earlier row's, so its conversations top the first page.
 */

const fixture = useCabin();
const { as, joined } = fixture;

// Messages are signed a second apart from here on, across the whole file, so order never ties.
const start = now() - 20 * 60 * 60;
let second = 0;
async function post(person: Person, text: string, parent?: PostRef) {
  const message = await makePost(person.fid, { text, ...(parent ? { parent } : {}) }, as(person).membership.networkKey, new Date((start + ++second) * 1000));
  return as(person).submit(message);
}

const AUTHORS = [bob, carol, erin, alice];
/** `threads=2`'s rows: bob writes the posts, and only a reply marked `=` is by whoever it answers. */
const REPLIERS = [carol, erin, alice];

/** Posts a row, and answers each post's letter by its hash. */
async function play(spec: string, version: 1 | 2 = 1) {
  const posted = new Map<string, { hash: string; person: Person }>();
  const letters = new Map<string, string>();
  const deleting: string[] = [];
  let replied = 0;
  for (const [index, token] of spec.split(" ").entries()) {
    const [own, parent] = token.split("<") as [string, string | undefined];
    const letter = own.replace(/[!~=]+$/, "");
    const to = parent ? posted.get(parent) : undefined;
    const person = own.includes("~") ? frank
      : own.includes("=") && to ? to.person
      : version === 1 ? AUTHORS[index % AUTHORS.length]!
      : to ? REPLIERS[replied++ % REPLIERS.length]! : bob;
    const hash = await post(person, `${spec}: ${letter}`, to && { fid: to.person.fid, hash: to.hash });
    posted.set(letter, { hash, person });
    letters.set(hash, letter);
    if (own.includes("!")) deleting.push(letter);
  }
  for (const letter of deleting) {
    const { hash, person } = posted.get(letter)!;
    await as(person).remove(hash);
  }
  return letters;
}

/** This row's conversations in the feed, in the table's notation. */
function written(items: FeedThread[], letters: Map<string, string>) {
  const stacks = items
    .filter((item) => letters.has(item.post.hash))
    .map((item) => [
      letters.get(item.post.hash)! + (item.post.deleted ? "!" : ""),
      ...(item.more ? ["..."] : []),
      ...item.replies.map((reply) => (letters.get(reply.hash) ?? "?") + (reply.deleted ? "!" : "")),
    ].join(" "));
  return stacks.length > 0 ? stacks.join(" / ") : "(nothing)";
}

/**
 * `threads=2`'s notation: the run joined to its post with `=` (`R=a=b`), then `(N)` when N replies are
 * behind the shown ones, then those.
 */
function written2(items: FeedThread[], letters: Map<string, string>) {
  const name = (post: { hash: string; deleted: boolean }) => (letters.get(post.hash) ?? "?") + (post.deleted ? "!" : "");
  const stacks = items
    .filter((item) => letters.has(item.post.hash))
    .map((item) => [
      [item.post, ...(item.run ?? [])].map(name).join("="),
      ...(item.behind && item.behind.count > 0 ? [`(${item.behind.count})`] : []),
      ...item.replies.map(name),
    ].join(" "));
  return stacks.length > 0 ? stacks.join(" / ") : "(nothing)";
}

/** `threads=2`: posts (`a=<R` is by whoever wrote R), what the feed shows, and what the row checks. */
const TABLE2: [string, string, string][] = [
  ["R", "R", "D1 · A post, no replies"],
  ["R a<R", "R a", "D2 · One reply"],
  ["R a<R b<R", "R a b", "D3 · Two replies: both show"],
  ["R a<R b<R c<R", "R (2) c", "D4 · Three: the newest, and two behind"],
  ["R a<R b<R c<R d<R e<R", "R (4) e", "D5 · Five"],
  ["R a<R b<a", "R a b", "D6 · A chain of three"],
  ["R a<R b<a c<b", "R (1) b c", "D7 · A chain of four: the newest brings its parent"],
  ["R a<R b<R c<a", "R (1) a c", "D8 · Two branches, newest on the deep one"],
  ["R a<R b<a c<R", "R (2) c", "D9 · Two branches, newest on the short one"],
  ["R a=<R b=<a", "R=a=b", "D10 · A self-thread is one post"],
  ["R a=<R b=<a c<R", "R=a=b c", "D11 · A self-thread with a reply"],
  ["R a=<R b<a c<a d<R", "R=a (2) d", "D12 · Replies to the run count as the conversation's"],
  ["R a=<R b=<R", "R=a b", "D13 · Only the author's first reply to the post continues it"],
  ["R a<R b=<a", "R a b", "D14 · Someone else's self-reply isn't the run"],
  ["R! a<R b<R", "R! a b", "D15 · The post was deleted"],
  ["R a<R b~<R c<R", "R a c", "D16 · A reply from someone you muted doesn't count"],
  ["R a!<R b<a", "R a! b", "D17 · A deleted parent shows as a card"],
  ["R a<R b<R c!<R d<c", "R (2) c! d", "D18 · The newest brings its deleted parent, the rest behind"],
  ["R S a<R", "R a / S", "D19 · An old post gets a reply: it moves up"],
  ["R S a=<R", "R=a / S", "D20 · The run moves its conversation up, as a reply does"],
  ["R!", "(nothing)", "D21 · Deleted, no replies: stays out"],
  ["R~ a<R", "(nothing)", "D22 · A muted person's post: whole conversation out"],
];

/** Posts, what the feed shows, and what the row checks. */
const TABLE: [string, string, string][] = [
  ["R a<R", "R a", "F1 · One reply"],
  ["R a<R b<R", "R ... b", "F2 · Two replies"],
  ["R a<R b<R c<R d<R e<R", "R ... e", "F3 · Five replies"],
  ["R S a<R", "R a / S", "F4 · An old post gets a reply: it moves up"],
  ["R S a<R b<S c<R", "R ... c / S b", "F5 · Two conversations"],
  ["R! a<R b<R", "R! ... b", "F6 · The post was deleted"],
  ["R a<R b~<R c<R", "R ... c", "F7 · A reply from someone you muted"],
  ["R", "R", "A post, no replies"],
  ["R!", "(nothing)", "Deleted, no replies: stays out"],
  ["R~ a<R", "(nothing)", "A muted person's post: whole conversation out"],
  ["R a<R S", "S / R a", "Newer post above an older conversation"],
  ["R a<R b<R c~<R", "R ... b", "Newest reply is muted: the one before shows"],
  ["R a<R b~<R", "R a", "Only other reply is muted: no Show more"],
  ["R a~<R b<a c<b", "R", "M1 · Everything under a muted reply stays out, however deep"],
  ["R a<R b~<a c<b d<c", "R a", "M2 · A muted reply deep in a chain: the reply above it shows, nothing under it"],
  ["R a<R b~<a c<R d<b e<d", "R ... c", "M3 · A newer reply under the muted one doesn't take the newest's place"],
  ["R a<R b<a", "R a b", "N1 · A chain of three"],
  ["R a<R b<a c<b", "R ... b c", "N2 · A chain of four"],
  ["R a<R b<a c<b d<c e<d", "R ... d e", "N3 · A long chain"],
  ["R a<R b<a c<R", "R ... c", "N4 · Two branches, newest on the short one"],
  ["R a<R b<R c<a", "R ... a c", "N5 · Two branches, newest on the deep one"],
  ["R a<R b<a c<a", "R ... a c", "N6 · Two replies to one reply"],
  ["R a!<R b<a", "R a! b", "A deleted parent shows as a card"],
];

describe("the feed one conversation an item", () => {
  before(async () => {
    assert.equal(await joined(frank, (await as(alice).createInvite()).code), "approved");
    assert.equal(await as(frank).signIn(), "approved");
    await as(alice).mute(frank.fid);
  });

  for (const [spec, shows, checks] of TABLE) {
    test(`${checks}: ${spec} → ${shows}`, async () => {
      const letters = await play(spec);
      assert.equal(written((await as(alice).threads()).items, letters), shows);
    });
  }

  test("a new reply between reads moves its conversation to the top, once", async () => {
    const older = await post(bob, "Bump: the older post");
    const newer = await post(carol, "Bump: the newer post");
    const top = async () => (await as(alice).threads()).items.slice(0, 2).map((item) => item.post.hash);
    assert.deepEqual(await top(), [newer, older]);
    const reply = await post(erin, "Bump: a reply", { fid: bob.fid, hash: older });
    const page = await as(alice).threads();
    assert.deepEqual(page.items.slice(0, 2).map((item) => item.post.hash), [older, newer]);
    assert.deepEqual(page.items[0]!.replies.map((post) => post.hash), [reply]);
    assert.equal(page.items.filter((item) => item.post.hash === older).length, 1, "and only once");
  });

  test("pages: a conversation shows once, even when its post is older than the cursor", async () => {
    const oldest = await post(bob, "Paging: the oldest post");
    const posts = [oldest];
    for (let index = 1; index < 55; index += 1) posts.push(await post(carol, `Paging: post ${index}`));
    const reply = await post(erin, "Paging: a reply to the oldest", { fid: bob.fid, hash: oldest });

    const one = await as(alice).threads();
    assert.equal(one.items.length, 50);
    assert.deepEqual([one.items[0]!.post.hash, one.items[0]!.replies[0]?.hash], [oldest, reply], "the reply brings its post to the top");
    assert.deepEqual(one.items.slice(1).map((item) => item.post.hash), posts.slice(6).reverse());
    assert.ok(one.next, "there's another page");

    const two = await as(alice).threads(one.next!);
    const shown = new Set(one.items.map((item) => item.post.hash));
    assert.ok(two.items.every((item) => !shown.has(item.post.hash)), "page 2 repeats nothing from page 1");
    assert.deepEqual(two.items.slice(0, 5).map((item) => item.post.hash), posts.slice(1, 6).reverse(), "and goes on where it stopped");
  });

  test("the post's screen leaves out a muted reply and everything under it", async () => {
    const letters = await play("Rt at<Rt bt~<at ct<bt dt<ct et<Rt");
    const hash = (letter: string) => [...letters].find(([, each]) => each === letter)![0];
    const shown = async (letter: string) => (await as(alice).thread(hash(letter))).replies.map((reply) => letters.get(reply.hash));
    assert.deepEqual(await shown("Rt"), ["at", "et"]);
    assert.deepEqual(await shown("at"), [], "nor on the screen of the reply it answers");
    assert.deepEqual(await shown("ct"), [], "nor on the screen of a reply under it");
  });

  for (const [spec, shows, checks] of TABLE2) {
    test(`threads=2, ${checks}: ${spec} → ${shows}`, async () => {
      const letters = await play(spec, 2);
      assert.equal(written2((await as(alice).threads(undefined, 2)).items, letters), shows);
    });
  }

  test("threads=2: whose replies are behind, newest first, each once", async () => {
    const root = await post(bob, "Faces: a post");
    const to = { fid: bob.fid, hash: root };
    for (const person of [carol, erin, carol, alice, erin]) await post(person, "Faces: a reply", to);
    const item = (await as(alice).threads(undefined, 2)).items.find((each) => each.post.hash === root)!;
    assert.deepEqual(item.behind, { count: 4, fids: [alice.fid, carol.fid, erin.fid] });
    assert.equal(item.more, true, "and more says so, for apps that read it");
  });

  test("threads=2 counts repeated authors behind the newest reply", async () => {
    const root = await post(bob, "Busy conversation");
    for (let i = 0; i < 12; i++) await post(carol, "Reply " + i, { fid: bob.fid, hash: root });
    const item = (await as(alice).threads(undefined, 2)).items.find((each) => each.post.hash === root)!;
    assert.deepEqual(item.behind, { count: 11, fids: [carol.fid] });
  });

  test("threads=1&stacks=2 answers as threads=2", async () => {
    const letters = await play("Rs as=<Rs bs<Rs cs<Rs ds<Rs", 2);
    assert.equal(written2((await as(alice).threads(undefined, 1, true)).items, letters), "Rs=as (2) ds");
  });

  test("threads=1 doesn't send a run or what's behind", async () => {
    const letters = await play("Rv av=<Rv bv<Rv", 2);
    const item = (await as(alice).threads()).items.find((each) => letters.get(each.post.hash) === "Rv")!;
    assert.equal(item.run, undefined);
    assert.equal(item.behind, undefined);
    assert.deepEqual(item.replies.map((reply) => letters.get(reply.hash)), ["bv"]);
  });

  test("an app that asks for replies=1 gets every reply as its own post, as before", async () => {
    const root = await post(bob, "Flat: a post");
    const first = await post(carol, "Flat: one", { fid: bob.fid, hash: root });
    const last = await post(erin, "Flat: two", { fid: bob.fid, hash: root });
    const page = await as(alice).feed(undefined, { replies: true });
    assert.deepEqual(page.posts.slice(0, 3).map((item) => item.hash), [last, first, root]);
  });
});
