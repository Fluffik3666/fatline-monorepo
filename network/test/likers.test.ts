import assert from "node:assert/strict";
import { describe, test } from "node:test";
import { TEST_PNG } from "../client/local.ts";
import type { Person } from "../client/local.ts";
import { makeReaction, makeLike, makePost, makeRemoval, makeStory } from "../src/protocol/messages.ts";
import type { Draft, PostRef } from "../src/protocol/messages.ts";
import { base64url } from "../src/server/http.ts";
import { alice, bob, carol, erin, now, rejects, useCabin } from "./fixtures.ts";

/** GET /posts/{hash}/likes, Liked by: who liked a post, newest first. Against the real Worker on a local D1. */

const fixture = useCabin();
const { as } = fixture;

const start = now() - 20 * 60 * 60;
const at = (second: number) => new Date((start + second) * 1000);
const post = (person: Person, draft: Draft, second: number) =>
  makePost(person.fid, draft, as(person).membership.networkKey, at(second)).then((message) => as(person).submit(message));
const like = (person: Person, target: PostRef, second: number) =>
  makeLike(person.fid, target, as(person).membership.networkKey, at(second)).then((message) => as(person).submit(message));
const names = (page: { likers: { username: string }[] }) => page.likers.map((liker) => liker.username);

describe("Liked by", () => {
  let liked: string;

  test("an emoji replaces a like once, and only its sender sees it as theirs", async () => {
    const hash = await post(bob, { text: "New sweater" }, 40);
    const target = { fid: bob.fid, hash };
    const react = async (type: 32 | 33, time: number) => as(alice).submit(
      await makeReaction(alice.fid, target, type, as(alice).membership.networkKey, at(time)));
    await like(alice, target, 41);
    await like(carol, target, 42);
    await react(32, 43);
    await react(33, 43);
    await react(32, 42);
    for (const person of [alice, bob, carol, alice]) {
      const row = (await as(person).feed()).posts.find(p => p.hash === hash)!;
      assert.equal(row.likes, 2);
      assert.equal(row.liked, person !== bob);
      assert.equal(row.reaction, person === alice ? 33 : undefined);
      assert.deepEqual(row.reactions, { 33: 1 });
    }
    assert.equal((await as(bob).likers(hash)).likers[0]?.reaction, 33);
    await as(alice).unlike(target);
    const left = (await as(bob).feed()).posts.find(p => p.hash === hash)!;
    assert.equal(left.likes, 1);
    assert.equal(left.reactions, undefined);
  });

  test("names everyone who liked a post, newest first, for any member", async () => {
    liked = await post(bob, { text: "Liked by four" }, 0);
    await like(alice, { fid: bob.fid, hash: liked }, 1);
    await like(carol, { fid: bob.fid, hash: liked }, 2);
    await like(erin, { fid: bob.fid, hash: liked }, 3);
    await like(bob, { fid: bob.fid, hash: liked }, 4);
    const page = await as(alice).likers(liked);
    assert.deepEqual(names(page), ["bob", "erin", "carol", "alice"], "the author's own like counts, as in the count");
    assert.equal(page.next, null);
    assert.equal(page.likers[3]!.time, start + 1);
  });

  test("leaves out people the viewer muted, only for that viewer", async () => {
    await as(carol).mute(alice.fid);
    assert.deepEqual(names(await as(carol).likers(liked)), ["bob", "erin", "carol"]);
    assert.deepEqual(names(await as(erin).likers(liked)), ["bob", "erin", "carol", "alice"]);
    await as(carol).unmute(alice.fid);
  });

  test("a cursor starts after the like it names", async () => {
    const cursor = base64url(new TextEncoder().encode(`${start + 2}:${carol.fid}`));
    assert.deepEqual(names(await as(alice).likers(liked, cursor)), ["alice"]);
    await rejects(as(alice).likers(liked, "not-a-cursor"), 400);
  });

  test("a limit names that many, with a cursor to the rest", async () => {
    const first = await as(alice).likers(liked, undefined, 3);
    assert.deepEqual(names(first), ["bob", "erin", "carol"]);
    assert.deepEqual(names(await as(alice).likers(liked, first.next!, 3)), ["alice"]);
    await rejects(as(alice).likers(liked, undefined, 0), 400);
    await rejects(as(alice).likers(liked, undefined, 101), 400);
  });

  test("names each liker as the member list does", async () => {
    const picture = await as(carol).uploadImage(TEST_PNG, "image/png");
    await as(carol).updateProfile({ avatar: picture.id });
    const faces = new Map((await as(bob).members()).map((member) => [member.fid, { username: member.username, avatar: member.avatar }]));
    assert.ok(faces.get(carol.fid)!.avatar, "carol's own picture");
    const liker = (person: Person, second: number) => ({ fid: person.fid, ...faces.get(person.fid)!, time: start + second });
    assert.deepEqual(await as(bob).likers(liked), { likers: [liker(bob, 4), liker(erin, 3), liker(carol, 2), liker(alice, 1)], next: null });
    const first = await as(bob).likers(liked, undefined, 2);
    assert.deepEqual(first.likers, [liker(bob, 4), liker(erin, 3)]);
    assert.deepEqual((await as(bob).likers(liked, first.next!, 2)).likers, [liker(carol, 2), liker(alice, 1)]);
  });

  test("an unliked post has none; a story, a deleted post, or no post isn't there", async () => {
    const quiet = await post(carol, { text: "Nobody yet" }, 10);
    assert.deepEqual(await as(bob).likers(quiet), { likers: [], next: null });
    const story = await as(bob).submit(await makeStory(bob.fid, { text: "Today" }, as(bob).membership.networkKey));
    await rejects(as(alice).likers(story), 404);
    await as(carol).submit(await makeRemoval(carol.fid, quiet, as(carol).membership.networkKey));
    await rejects(as(alice).likers(quiet), 404);
    await rejects(as(alice).likers(`0x${"0".repeat(40)}`), 404);
  });
});
