import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { describe, test } from "node:test";
import { Ed25519Key } from "../client/keys.ts";
import { makePoll, makeVote } from "../src/protocol/messages.ts";
import type { PostRef } from "../src/protocol/messages.ts";
import { pollText, readPoll } from "../src/protocol/poll.ts";

// The same cases as apple/Tests/NetworkPollTests.swift, so both apps read and write polls alike.
interface TextCase {
  name: string;
  text: string;
  positions: number[];
  valid: boolean;
  question?: string;
  options?: string[];
}
interface PollCase { name: "poll"; key: string; fid: number; time: number; text: string; options: string[]; base64: string }
interface VoteCase { name: "vote"; key: string; fid: number; time: number; target: PostRef; option: number; base64: string }

const vectors = JSON.parse(readFileSync(new URL("./poll-vectors.json", import.meta.url), "utf8")) as { texts: TextCase[]; messages: (PollCase | VoteCase)[] };
const base64 = (bytes: Uint8Array) => Buffer.from(bytes).toString("base64");

describe("poll text", () => {
  test("there are cases of each kind", () => {
    assert.ok(vectors.texts.length >= 20);
    assert.ok(vectors.texts.some((one) => one.valid) && vectors.texts.some((one) => !one.valid));
    const counts = new Set(vectors.texts.filter((one) => one.valid).map((one) => one.options!.length));
    assert.deepEqual([...counts].sort(), [2, 3, 4]);
  });

  for (const one of vectors.texts) {
    test(one.name, () => {
      const read = readPoll(one.text, one.positions);
      if (!one.valid) {
        assert.equal(read, null);
        return;
      }
      assert.deepEqual(read, { question: one.question, options: one.options });
      assert.equal(pollText(one.question!, one.options!), one.text);
    });
  }
});

describe("writing a poll's text", () => {
  test("the rules on options are the writer's too", () => {
    const refused = [[], ["Only"], ["a", "b", "c", "d", "e"], ["a", ""], ["a", "x".repeat(41)], [" a", "b"], ["a", "b "], ["a", " ́"], ["a", "b\tc"], ["a", "b\r"]];
    for (const options of refused) assert.throws(() => pollText("Q", options), { name: "Error" }, JSON.stringify(options));
  });

  test("nothing is trimmed", () => {
    assert.equal(pollText(" Q \n", ["a", "b"]), " Q \n\n\n1. a\n2. b");
  });
});

describe("poll messages", () => {
  const [poll, vote] = vectors.messages as [PollCase, VoteCase];

  test("a poll is made byte for byte", async () => {
    const message = await makePoll(poll.fid, { text: poll.text, options: poll.options }, Ed25519Key.fromHex(poll.key), new Date(poll.time * 1000));
    assert.equal(base64(message.bytes), poll.base64);
  });

  test("a vote is made byte for byte", async () => {
    const message = await makeVote(vote.fid, vote.target, vote.option, Ed25519Key.fromHex(vote.key), new Date(vote.time * 1000));
    assert.equal(base64(message.bytes), vote.base64);
  });

  test("the vote's target is the poll", async () => {
    const message = await makePoll(poll.fid, { text: poll.text, options: poll.options }, Ed25519Key.fromHex(poll.key), new Date(poll.time * 1000));
    assert.deepEqual(vote.target, { fid: poll.fid, hash: message.hash });
  });

  test("a poll refuses what a post would take", async () => {
    const key = Ed25519Key.fromHex(poll.key);
    await assert.rejects(makePoll(1, { text: "  ", options: ["a", "b"] }, key), /question/);
    await assert.rejects(makePoll(1, { text: "Q", options: ["a"] }, key), /options/);
    await assert.rejects(makePoll(1, { text: "x".repeat(1100), options: ["a", "b"] }, key), /1,024/);
    await assert.rejects(makeVote(1, vote.target, 4, key), /4 options/);
    await assert.rejects(makeVote(1, vote.target, -1, key), /4 options/);
  });

  test("a mention stays in the question", async () => {
    const key = Ed25519Key.fromHex(poll.key);
    const message = await makePoll(1, { text: "@ada lunch?", handles: new Map([["ada", 3]]), options: ["a", "b"] }, key, new Date(poll.time * 1000));
    assert.ok(message.bytes.length > 0);
    // An @name in an option is plain text: no mention is taken from it.
    const plain = await makePoll(1, { text: "Q", handles: new Map([["ada", 3]]), options: ["@ada", "b"] }, key, new Date(poll.time * 1000));
    assert.notEqual(base64(plain.bytes), base64(message.bytes));
  });
});
