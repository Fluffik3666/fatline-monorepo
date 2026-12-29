import assert from "node:assert/strict";
import { describe, test } from "node:test";
import type { Person } from "../client/local.ts";
import type { Post } from "../src/protocol/api.ts";
import { makePoll, makeVote } from "../src/protocol/messages.ts";
import type { PollDraft, PostRef } from "../src/protocol/messages.ts";
import { pollTally } from "../src/server/posts.ts";
import { alice, bob, carol, erin, findPost, handles, now, rejects, useCabin } from "./fixtures.ts";

/**
 * What the server sends of a poll (docs/NETWORK.md, Polls): `poll` on a post in the feed,
 * in stacks and on its own page, laid over per viewer on a feed's shared copy; who voted; and where a poll
 * is only its text. Against the real Worker on a local D1.
 */

const fixture = useCabin();
const { as } = fixture;

const start = now() - 20 * 60 * 60;
const at = (second: number) => new Date((start + second) * 1000);
const ref = (fid: number, hash: string): PostRef => ({ fid, hash });
const poll = (person: Person, draft: PollDraft, second: number) =>
  makePoll(person.fid, draft, as(person).membership.networkKey, at(second)).then((message) => as(person).submit(message));
const vote = (person: Person, target: PostRef, option: number, second: number) =>
  makeVote(person.fid, target, option, as(person).membership.networkKey, at(second)).then((message) => as(person).submit(message));
const read = (person: Person, path: string, tag?: string) =>
  fixture.network.fetch(`/api/v1${path}`, { headers: { authorization: `Bearer ${as(person).membership.token}`, ...(tag ? { "if-none-match": tag } : {}) } });

const OPTIONS = ["Tartine", "Zuni", "Swan Oyster Depot"];
const names = (page: { voters: { username: string }[] }) => page.voters.map((voter) => voter.username);

describe("a poll in a read", () => {
  let lunch: string;
  let ref0: PostRef;

  test("has its options, counts, faces and the viewer's vote in the feed, in stacks and on its own page", async () => {
    lunch = await poll(carol, { text: "Where for lunch?", options: OPTIONS }, 0);
    ref0 = ref(carol.fid, lunch);
    await vote(alice, ref0, 0, 1);
    await vote(bob, ref0, 1, 2);
    await vote(erin, ref0, 0, 3);
    await vote(carol, ref0, 0, 4);
    const options = OPTIONS;
    const expected = (voted: number | null) => ({ options, counts: [3, 1, 0], fids: [[carol.fid, erin.fid, alice.fid], [bob.fid], []], voted });
    const flat = (person: Person) => as(person).feed().then((page) => findPost(page.posts, lunch));
    const stacked = (person: Person) => as(person).threads(undefined, 1, true).then((page) => page.items.map((item) => item.post).find((post) => post.hash === lunch));
    const own = (person: Person) => as(person).thread(lunch).then((page) => page.post);
    // Each feed twice per viewer, interleaved, so the second read of each is from the shared copy.
    for (const read of [flat, stacked]) {
      for (const round of [1, 2]) {
        assert.deepEqual((await read(alice))?.poll, expected(0), `alice, read ${round}`);
        assert.deepEqual((await read(bob))?.poll, expected(1), `bob, read ${round}`);
        assert.deepEqual((await read(erin))?.poll, expected(0), `erin, read ${round}`);
      }
    }
    assert.deepEqual((await own(alice)).poll, expected(0));
    assert.deepEqual((await own(bob)).poll, expected(1));
    const post = (await flat(alice))!;
    assert.equal(post.text, "Where for lunch?\n\n1. Tartine\n2. Zuni\n3. Swan Oyster Depot", "its text stays whole");
    assert.deepEqual(post.embeds, []);
  });

  test("a viewer who hasn't voted has null, even where the shared copy was built from a voter", async () => {
    const quiet = await poll(bob, { text: "Anyone?", options: ["Yes", "No"] }, 10);
    await vote(bob, ref(bob.fid, quiet), 1, 11);
    for (const round of [1, 2]) {
      assert.equal(findPost((await as(bob).feed()).posts, quiet)?.poll?.voted, 1, `bob, read ${round}`);
      assert.equal(findPost((await as(alice).feed()).posts, quiet)?.poll?.voted, null, `alice, read ${round}`);
      assert.equal(findPost((await as(bob).threads(undefined, 1, true)).items.map((item) => item.post), quiet)?.poll?.voted, 1);
      assert.equal(findPost((await as(alice).threads(undefined, 1, true)).items.map((item) => item.post), quiet)?.poll?.voted, null);
    }
  });

  test("a vote that moves shows in the next read, and a muted voter is counted but not shown", async () => {
    await vote(alice, ref0, 2, 20);
    const after = findPost((await as(bob).feed()).posts, lunch)!.poll!;
    assert.deepEqual(after.counts, [2, 1, 1]);
    assert.deepEqual(after.fids, [[carol.fid, erin.fid], [bob.fid], [alice.fid]]);
    await as(bob).mute(erin.fid);
    for (const round of [1, 2]) {
      const muted = findPost((await as(bob).feed()).posts, lunch)!.poll!;
      assert.deepEqual(muted.counts, [2, 1, 1], `counted, read ${round}`);
      assert.deepEqual(muted.fids, [[carol.fid], [bob.fid], [alice.fid]], `not named, read ${round}`);
      assert.deepEqual(findPost((await as(carol).feed()).posts, lunch)!.poll!.fids[0], [carol.fid, erin.fid], "carol didn't mute her");
    }
    assert.deepEqual(names(await as(bob).voters(lunch)), ["alice", "carol", "bob"]);
    assert.deepEqual(names(await as(carol).voters(lunch)), ["alice", "carol", "erin", "bob"]);
    await as(bob).unmute(erin.fid);
  });
});

describe("pollTally", () => {
  test("sends 4 of 5 voters, newest first, and counts all", () => {
    const votes = [1, 2, 3, 4, 5].map((fid) => ({ fid, choice: 0, time: 100 + fid, muted: 0 }));
    const tally = pollTally(["a", "b"], votes);
    assert.deepEqual(tally.counts, [5, 0]);
    assert.deepEqual(tally.fids, [[5, 4, 3, 2], []]);
  });

  test("breaks a tie by the higher FID, skips the muted in faces but not in counts, and ignores a place the options lack", () => {
    const tally = pollTally(["a", "b"], [
      { fid: 1, choice: 1, time: 5, muted: 0 },
      { fid: 9, choice: 1, time: 5, muted: 0 },
      { fid: 4, choice: 1, time: 9, muted: 1 },
      { fid: 2, choice: 3, time: 9, muted: 0 },
    ]);
    assert.deepEqual(tally.counts, [0, 3]);
    assert.deepEqual(tally.fids, [[], [9, 1]]);
  });
});

describe("where a poll is only its text", () => {
  test("a quoted poll, a poll in Activity and a deleted poll's placeholder have no poll", async () => {
    const hash = await poll(carol, { text: "@alice, where?", handles: await handles(as(carol)), options: ["Here", "There"] }, 30);
    await vote(bob, ref(carol.fid, hash), 0, 31);
    const quoting = await as(bob).post({ text: "Look at this", embeds: [{ post: ref(carol.fid, hash) }] });
    const quote = findPost((await as(alice).feed()).posts, quoting)!;
    const quoted = quote.embeds.find((embed) => embed.type === "post");
    assert.ok(quoted && "post" in quoted && quoted.post, "the quote carries it");
    assert.equal((quoted.post as Post).hash, hash);
    assert.equal((quoted.post as Post).poll, undefined);
    assert.equal((quoted.post as Post).text, "@alice, where?\n\n1. Here\n2. There");

    const items = (await as(alice).activity(undefined, { quotes: true })).items;
    const mention = items.find((item) => item.kind === "mention" && item.post.hash === hash);
    assert.ok(mention, "alice is mentioned");
    assert.equal(mention.post.poll, undefined, "a poll in Activity is its text");
    const quote2 = items.find((item) => item.kind === "quote" && item.post.hash === quoting);
    assert.equal(quote2?.parent?.poll, undefined, "and the poll above an item");
    assert.equal(findPost((await as(alice).feed()).posts, hash)?.poll?.counts[0], 1, "while the feed has it");

    await as(erin).reply(ref(carol.fid, hash), { text: "Here, I think" });
    await as(carol).remove(hash);
    const placeholder = (await as(alice).thread(hash)).post;
    assert.equal(placeholder.deleted, true);
    assert.equal(placeholder.poll, undefined);
    const stacked = (await as(alice).threads(undefined, 1, true)).items.find((item) => item.post.hash === hash);
    if (stacked) assert.equal(stacked.post.poll, undefined);
  });
});

describe("the tag", () => {
  test("a compressed response's weak tag validates only the same viewer's current page", async () => {
    for (const path of ["/feed?threads=1&stacks=2&replies=1", "/members", "/activity"]) {
      const first = await read(alice, path);
      await first.arrayBuffer();
      const tag = first.headers.get("etag");
      assert.ok(tag, path);
      const same = await read(alice, path, `W/${tag}`);
      assert.equal(same.status, 304, path);
      assert.equal(same.headers.get("etag"), tag);
      assert.equal(await same.text(), "");
      const different = await read(alice, path, 'W/"outdated"');
      assert.equal(different.status, 200, path);
      await different.arrayBuffer();
      if (path.startsWith("/feed")) {
        const other = await read(bob, path, `W/${tag}`);
        assert.equal(other.status, 200);
        await other.arrayBuffer();
      }
    }
  });

  test("moves after a vote and stays after the same bytes again", async () => {
    const hash = await poll(erin, { text: "Tag?", options: ["Yes", "No"] }, 40);
    const tagOf = async () => {
      const answer = await read(alice, "/feed?threads=1&stacks=2");
      await answer.arrayBuffer();
      return answer.headers.get("etag")!;
    };
    const first = await tagOf();
    const message = await makeVote(bob.fid, ref(erin.fid, hash), 0, as(bob).membership.networkKey, at(41));
    await as(bob).submit(message);
    const second = await tagOf();
    assert.notEqual(second, first, "a vote moves it");
    assert.equal((await read(alice, "/feed?threads=1&stacks=2", second)).status, 304);
    await as(bob).submit(message);
    assert.equal((await read(alice, "/feed?threads=1&stacks=2", second)).status, 304, "the same bytes again move nothing");
    assert.equal((await read(alice, `/posts/${hash}`, (await read(alice, `/posts/${hash}`)).headers.get("etag")!)).status, 304);
  });
});

describe("Who voted", () => {
  let lunch: string;

  test("names each voter with the option, newest first, and pages with a limit", async () => {
    lunch = await poll(alice, { text: "Votes?", options: ["One", "Two", "Three"] }, 50);
    await vote(bob, ref(alice.fid, lunch), 2, 51);
    await vote(carol, ref(alice.fid, lunch), 0, 52);
    await vote(erin, ref(alice.fid, lunch), 2, 53);
    const all = await as(alice).voters(lunch);
    assert.deepEqual(all.voters.map((voter) => [voter.username, voter.option, voter.time]), [["erin", 2, start + 53], ["carol", 0, start + 52], ["bob", 2, start + 51]]);
    assert.equal(all.next, null);
    const first = await as(alice).voters(lunch, undefined, 2);
    assert.deepEqual(names(first), ["erin", "carol"]);
    assert.ok(first.next);
    const second = await as(alice).voters(lunch, first.next!, 2);
    assert.deepEqual(names(second), ["bob"]);
    assert.equal(second.next, null);
    await rejects(as(alice).voters(lunch, undefined, 0), 400);
    await rejects(as(alice).voters(lunch, undefined, 101), 400);
    await rejects(as(alice).voters(lunch, "not-a-cursor"), 400);
  });

  test("a moved vote is listed once, at its new time, and a poll with no votes has none", async () => {
    await vote(bob, ref(alice.fid, lunch), 1, 60);
    assert.deepEqual((await as(carol).voters(lunch)).voters.map((voter) => [voter.username, voter.option]), [["bob", 1], ["erin", 2], ["carol", 0]]);
    const empty = await poll(alice, { text: "Nobody yet?", options: ["A", "B"] }, 61);
    assert.deepEqual(await as(bob).voters(empty), { voters: [], next: null });
  });

  test("isn't there for a plain post, a deleted poll or no post", async () => {
    const plain = await as(bob).post({ text: "Not a poll" });
    await rejects(as(alice).voters(plain), 404);
    const gone = await poll(carol, { text: "Soon gone", options: ["A", "B"] }, 70);
    await as(carol).remove(gone);
    await rejects(as(alice).voters(gone), 404);
    await rejects(as(alice).voters(`0x${"0".repeat(40)}`), 404);
  });
});

describe("GET /network", () => {
  test("says the network takes polls", async () => {
    assert.equal((await as(bob).network()).polls, true);
  });
});
