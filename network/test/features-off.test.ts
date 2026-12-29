import assert from "node:assert/strict";
import { describe, test } from "node:test";
import { MessageType, signMessage } from "../src/protocol/messages.ts";
import { Protobuf } from "../src/protocol/protobuf.ts";
import { STORY_MARK } from "../src/protocol/text.ts";
import { alice, bob, rejects, useCabin } from "./fixtures.ts";

/** A network whose admin turned Stories and the Lobby off. A new network has both (template-network.test.ts). */

const fixture = useCabin({}, (cabin) => cabin.as(alice).updateSettings({ stories: false, lobby: false }));
const { as } = fixture;

describe("stories, on a network without them", () => {
  test("refuses a story and answers 404 to their routes", async () => {
    assert.equal((await as(bob).network()).stories, undefined);
    const body = new Protobuf();
    body.string(4, "Hello");
    body.string(7, STORY_MARK);
    const key = as(bob).membership.networkKey;
    await rejects(as(bob).submit(await signMessage(MessageType.castAdd, body.data, bob.fid, key)), 400, /Unexpected field/);
    await rejects(as(bob).stories(), 404);
    await rejects(as(bob).seen("0x" + "ab".repeat(20)), 404);
    await rejects(as(bob).views("0x" + "ab".repeat(20)), 404);
  });
});

describe("the Lobby, on a network without it", () => {
  test("GET /network doesn't name it, and its routes answer 404", async () => {
    assert.equal((await as(bob).network()).lobby, undefined);
    assert.equal((await as(bob).network()).lobbyLive, undefined);
    await rejects(as(bob).lobby(), 404);
    await rejects(as(bob).say("hello"), 404);
    await rejects(as(bob).typing(), 404);
    const token = as(bob).membership.token!;
    const live = await fixture.network.fetch("/api/v1/lobby/live", { headers: { authorization: `Bearer ${token}` } });
    assert.equal(live.status, 404);
    const socket = as(bob).live();
    await new Promise<void>((resolve, reject) => {
      socket.addEventListener("open", () => reject(new Error("A live room opened.")));
      socket.addEventListener("error", () => resolve());
    });
  });
});
