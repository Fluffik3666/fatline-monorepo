import assert from "node:assert/strict";
import { describe, test } from "node:test";
import type { ErrorRow } from "../client/feedback.ts";
import { NEW_ERRORS } from "../src/protocol/agentfeedback.ts";
import type { ActivityPage } from "../src/protocol/api.ts";
import { alice, bob, carol, rejects, useCabin } from "./fixtures.ts";

/** Errors from the apps, kept in the database for an agent to read (client/feedback.ts). Against the real Worker on a local D1. */

const fixture = useCabin({ DIAGNOSTICS: "on" });
const { as } = fixture;
const errors = () => fixture.network.sql<ErrorRow>(NEW_ERRORS);

describe("errors from the apps", () => {
  test("a member's error is kept, tidied to one line, with its request, status, and build", async () => {
    assert.deepEqual(await errors(), []);
    await as(bob).reportError({ message: "The network answered 500.\nTry again.", request: "POST /messages", status: 500 },
      { "fatline-app": "iphone/0.5", "fatline-features": "left-farcaster" });
    await as(carol).reportError({ message: "x".repeat(400) });
    const [first, long] = await errors();
    assert.deepEqual({ ...first, id: 0, time: 0 },
      { id: 0, fid: bob.fid, username: "bob", time: 0, app: "iphone/0.5", request: "POST /messages", status: 500, message: "The network answered 500. Try again." });
    assert.equal(long!.username, "carol");
    assert.equal([...long!.message].length, 300);
    assert.ok(long!.message.endsWith("…"));
    assert.deepEqual([long!.request, long!.status], ["", null], "nothing but the words");
  });

  test("a bad error is a 400", async () => {
    await rejects(as(bob).reportError({ message: "  " }), 400);
    await rejects(as(bob).reportError({ message: "Bad", status: 1234 }), 400);
  });

  test("they're in nobody's Activity, though an iPhone from before still asks", async () => {
    const response = await fixture.network.fetch("/api/v1/activity?inbox=1", { headers: { authorization: `Bearer ${as(alice).membership.token}` } });
    assert.equal(response.status, 200);
    assert.ok(!("inbox" in ((await response.json()) as ActivityPage)));
  });
});
