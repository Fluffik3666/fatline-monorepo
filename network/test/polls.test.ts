import assert from "node:assert/strict";
import { after, describe, test } from "node:test";
import { Ed25519Key } from "../client/keys.ts";
import type { Person } from "../client/local.ts";
import { MessageType, makePoll, makePost, makeVote, signMessage } from "../src/protocol/messages.ts";
import type { PollDraft, PostRef } from "../src/protocol/messages.ts";
import { fromHex, Protobuf, toHex } from "../src/protocol/protobuf.ts";
import { POLL_MARK } from "../src/protocol/text.ts";
import { alice, bob, carol, castBody, findPost, handles, now, rejects, useCabin } from "./fixtures.ts";
import { oldMember, seededNetwork } from "./seeded.ts";
import type { SeededNetwork } from "./seeded.ts";

/**
 * Polls and votes (docs/NETWORK.md, Polls): what the server takes, what it refuses and
 * in what words, and what it keeps. Against the real Worker on a local D1.
 */

const fixture = useCabin();
const { as } = fixture;

const start = now() - 20 * 60 * 60;
const at = (second: number) => new Date((start + second) * 1000);
const OPTIONS = ["Tartine", "Zuni", "Swan Oyster Depot"];
const ref = (fid: number, hash: string): PostRef => ({ fid, hash });

const poll = (person: Person, draft: PollDraft, second: number) =>
  makePoll(person.fid, draft, as(person).membership.networkKey, at(second)).then((message) => as(person).submit(message));
const vote = (person: Person, target: PostRef, option: number, second: number) =>
  makeVote(person.fid, target, option, as(person).membership.networkKey, at(second)).then((message) => as(person).submit(message));
/** A cast body with the mark as an embed, built by hand so tests can send what makePoll would refuse. */
const marked = (text: string, extra: (body: Protobuf) => void = () => {}) =>
  castBody(text, (body) => {
    const mark = new Protobuf();
    mark.string(1, POLL_MARK);
    body.bytes(6, mark.data);
    extra(body);
  });
const send = (person: Person, body: Uint8Array, second: number) =>
  signMessage(MessageType.castAdd, body, person.fid, as(person).membership.networkKey, at(second)).then((message) => as(person).submit(message));
/** A post's id as a message names it. */
const castId = (fid: number, hash: string) => {
  const id = new Protobuf();
  id.integer(1, fid);
  id.bytes(2, fromHex(hash)!);
  return id.data;
};
const A_POLL = "Lunch?\n\n1. Tartine\n2. Zuni";

describe("taking a poll", () => {
  test("a poll is accepted and shows as its text, with no embeds", async () => {
    const hash = await poll(bob, { text: "Where for lunch?", options: OPTIONS }, 0);
    const found = findPost((await as(alice).feed()).posts, hash)!;
    assert.equal(found.text, "Where for lunch?\n\n1. Tartine\n2. Zuni\n3. Swan Oyster Depot");
    assert.deepEqual(found.embeds, []);
  });

  test("a poll with a mention in its question is accepted", async () => {
    const hash = await poll(bob, { text: "Lunch, @carol?", handles: await handles(as(bob)), options: ["Yes", "No"] }, 1);
    const found = findPost((await as(alice).feed()).posts, hash)!;
    assert.equal(found.text, "Lunch, @carol?\n\n1. Yes\n2. No");
    assert.deepEqual(found.mentions, [{ fid: carol.fid, username: "carol" }]);
  });

  test("a poll can be liked, replied to and deleted, and a member can vote in their own", async () => {
    const hash = await poll(bob, { text: "Mine", options: ["a", "b"] }, 2);
    await as(carol).like(ref(bob.fid, hash));
    await as(carol).reply(ref(bob.fid, hash), { text: "Both" });
    await vote(bob, ref(bob.fid, hash), 1, 3);
    assert.equal(findPost((await as(alice).feed()).posts, hash)!.likes, 1);
    await as(bob).remove(hash);
  });

  test("a reply can't be a poll", async () => {
    const parent = await as(bob).post({ text: "A post" });
    await rejects(send(carol, marked(A_POLL, (body) => body.bytes(3, castId(bob.fid, parent))), 4), 400, /^A poll can't be a reply\.$/);
  });

  test("a picture, a link or a quote beside the mark is refused", async () => {
    const other = await as(bob).post({ text: "Quote me" });
    const embeds: ((body: Protobuf) => void)[] = [
      (body) => {
        const link = new Protobuf();
        link.string(1, "https://example.com/");
        body.bytes(6, link.data);
      },
      (body) => {
        const quote = new Protobuf();
        quote.bytes(2, castId(bob.fid, other));
        body.bytes(6, quote.data);
      },
    ];
    for (const [index, extra] of embeds.entries()) {
      await rejects(send(carol, marked(A_POLL, extra), 6 + index), 400, /^A poll can't have pictures, links or a quoted post\.$/);
    }
  });

  test("a text that isn't a poll's is refused, however the mark sits", async () => {
    const words = /^That message isn't one this network takes: A poll is a question and 2 to 4 numbered options\.$/;
    for (const [index, text] of ["No options at all", "Lunch?\n\n1. Only one", "Lunch?\n\n1. A\n3. C", "Lunch?\n\n1. A\n2. B\n3. C\n4. D\n5. E", "\n\n1. A\n2. B", "Lunch?\n\n1.A\n2. B"].entries()) {
      await rejects(send(carol, marked(text), 8 + index), 400, words);
    }
  });

  test("the mark's refusals come with the day's count, and a plain post with that text is still just a post", async () => {
    const hash = await as(bob).post({ text: A_POLL });
    const found = findPost((await as(alice).feed()).posts, hash)!;
    assert.equal(found.text, A_POLL);
    await rejects(as(alice).vote(ref(bob.fid, hash), 0), 400, /^The poll you're voting in isn't here\.$/);
  });
});

describe("voting", () => {
  let lunch: string;
  const target = () => ref(bob.fid, lunch);

  test("a vote on a poll is taken, and so is a vote that moves", async () => {
    lunch = await poll(bob, { text: "Where for lunch?", options: OPTIONS }, 20);
    await vote(alice, target(), 0, 21);
    await vote(alice, target(), 2, 22);
  });

  test("a like on a poll still works", async () => {
    await as(carol).like(target());
    assert.equal(findPost((await as(alice).feed()).posts, lunch)!.likes, 1);
    await as(carol).unlike(target());
  });

  test("a vote on a post that isn't a poll, isn't here, or is deleted is refused", async () => {
    const plain = await as(bob).post({ text: "Not a poll" });
    const words = /^The poll you're voting in isn't here\.$/;
    await rejects(as(alice).vote(ref(bob.fid, plain), 0), 400, words);
    await rejects(as(alice).vote(ref(bob.fid, `0x${"ab".repeat(20)}`), 0), 400, words);
    await rejects(as(alice).vote(ref(carol.fid, lunch), 0), 400, words);
    const gone = await poll(bob, { text: "Gone", options: ["a", "b"] }, 23);
    await as(bob).remove(gone);
    await rejects(as(alice).vote(ref(bob.fid, gone), 0), 400, words);
  });

  test("a vote past the poll's last option is refused", async () => {
    await rejects(as(alice).vote(target(), 3), 400, /^That poll doesn't have that option\.$/);
  });

  test("a vote can't be taken back", async () => {
    const body = new Protobuf();
    body.integer(1, 16);
    body.bytes(2, castId(bob.fid, lunch));
    const message = await signMessage(MessageType.reactionRemove, body.data, alice.fid, as(alice).membership.networkKey, at(30));
    await rejects(as(alice).submit(message), 400, /^A vote can be moved, not taken back\.$/);
  });

  test("a vote signed by a key that has been signed out is refused", async () => {
    const extra = Ed25519Key.random();
    assert.equal(await as(carol).approveBrowser(extra.publicKey, "Another key"), "approved");
    await as(carol).endKey(toHex(extra.publicKey));
    const message = await makeVote(carol.fid, target(), 1, extra, at(31));
    await rejects(as(carol).submit(message), 400, /one of your keys/);
  });

  test("a reaction of any other type is still refused", async () => {
    const body = new Protobuf();
    body.integer(1, 20);
    body.bytes(2, castId(bob.fid, lunch));
    const message = await signMessage(MessageType.reactionAdd, body.data, alice.fid, as(alice).membership.networkKey, at(33));
    await rejects(as(alice).submit(message), 400, /^Unknown reaction\.$/);
  });
});

describe("what the server keeps", () => {
  const ann = oldMember(3, "ann", { role: "admin", joined: 100 });
  const bobby = oldMember(5, "bobby", { joined: 200 });
  const carly = oldMember(7, "carly", { joined: 300 });
  const networks: SeededNetwork[] = [];
  after(async () => {
    for (const network of networks) await network.stop();
  });

  // Use one epoch so same-second votes stay tied even when a request crosses a wall-clock second.
  const epoch = now() - 3600;
  const when = (second: number) => new Date((epoch + second) * 1000);
  const seeded = async () => {
    const network = await seededNetwork([
      "INSERT INTO settings (key, value) VALUES ('name', 'Cabin'), ('admin_fid', '3')",
      ...[ann, bobby, carly].flatMap((member) => member.rows),
    ]);
    networks.push(network);
    const [admin, author, other] = [ann.client(network), bobby.client(network), carly.client(network)];
    for (const client of [admin, author, other]) assert.equal(await client.signIn(), "approved");
    const lunch = await author.submit(await makePoll(bobby.fid, { text: "Lunch?", options: ["Tartine", "Zuni", "Swan"] }, author.membership.networkKey, when(0)));
    const voting = (client: typeof admin, fid: number, option: number, second: number) =>
      makeVote(fid, ref(bobby.fid, lunch), option, client.membership.networkKey, when(second)).then((message) => client.submit(message).then(() => message));
    return { network, admin, author, other, lunch, voting };
  };
  const VOTES = "SELECT post, fid, choice, time FROM votes ORDER BY fid";
  const POST = "SELECT poll, embeds, deleted FROM posts ORDER BY time";

  test("a vote moves to a later one, and an earlier one, the same bytes and a repeat at the same time change nothing", async () => {
    const { network, other, lunch } = await seeded();
    const sent = (option: number, second: number) =>
      makeVote(carly.fid, ref(bobby.fid, lunch), option, other.membership.networkKey, when(second));
    await other.submit(await sent(0, 10));
    const move = await sent(1, 11);
    await other.submit(move);
    await other.submit(await sent(2, 9));
    await other.submit(move);
    await other.submit(await sent(0, 11));
    const [posts, votes] = await network.stopAndRead([POST, VOTES]);
    assert.equal(posts![0]!.poll, JSON.stringify(["Tartine", "Zuni", "Swan"]));
    assert.equal(posts![0]!.embeds, "[]");
    assert.equal(votes!.length, 1);
    assert.equal(votes![0]!.choice, 0, "the same second with another option takes the last to arrive");
    assert.equal(votes![0]!.fid, carly.fid);
  });

  test("an older vote and the same bytes again move no version", async () => {
    const { network, other, lunch } = await seeded();
    const sent = (option: number, second: number) =>
      makeVote(carly.fid, ref(bobby.fid, lunch), option, other.membership.networkKey, when(second));
    const original = await sent(1, 11);
    await other.submit(original);
    const tag = async () => (await network.fetch("/api/v1/feed", { headers: { authorization: `Bearer ${other.membership.token}` } })).headers.get("etag");
    const before = await tag();
    await other.submit(await sent(2, 9));
    await other.submit(original);
    assert.equal(await tag(), before);
    await other.submit(await sent(2, 12));
    assert.notEqual(await tag(), before);
    const [votes] = await network.stopAndRead([VOTES]);
    assert.deepEqual(votes!.map((row) => row.choice), [2]);
  });

  test("deleting a poll takes its votes, and what a reply keeps of it is a placeholder with no options", async () => {
    const { network, admin, author, other, lunch, voting } = await seeded();
    await voting(admin, ann.fid, 0, 1);
    await voting(other, carly.fid, 2, 2);
    await other.submit(await makePost(carly.fid, { text: "Both", parent: ref(bobby.fid, lunch) }, other.membership.networkKey, when(3)));
    await author.remove(lunch);
    const [posts, votes] = await network.stopAndRead([POST, VOTES]);
    assert.deepEqual(votes, []);
    assert.equal(posts![0]!.deleted !== null, true, "the poll stays as a placeholder for its reply");
    assert.equal(posts![0]!.poll, null);
  });

  test("removing a voter takes their votes", async () => {
    const { network, admin, other, voting } = await seeded();
    await voting(other, carly.fid, 1, 1);
    await voting(admin, ann.fid, 0, 2);
    await admin.removeMember(carly.fid);
    const [votes] = await network.stopAndRead([VOTES]);
    assert.deepEqual(votes!.map((row) => row.fid), [ann.fid]);
  });
});
