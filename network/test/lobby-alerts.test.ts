import assert from "node:assert/strict";
import { after, describe, test } from "node:test";
import type { NetworkClient } from "../client/client.ts";
import type { PushSettings } from "../src/protocol/api.ts";
import { toHex } from "../src/protocol/protobuf.ts";
import { open } from "../src/protocol/push.ts";
import type { Note } from "../src/protocol/push.ts";
import { alice, bob, carol, erin, useCabin } from "./fixtures.ts";
import { FakeRelay } from "./relay.ts";

/**
 * Lobby alerts (docs/NETWORK.md, Notifications): when two or more members have spoken in the Lobby in five
 * minutes, those who chose `lobby` hear of it, at most once an hour, unless they spoke, have the room open, or
 * muted a speaker. Against the real Worker and a stand-in relay.
 */

const relay = new FakeRelay();
await relay.start();
after(() => relay.stop());

const fixture = useCabin({ PUSH_RELAYS: relay.url,  });
const { as } = fixture;

const keys = new Map<string, Uint8Array>();
const handleFor = (name: string) => name.padEnd(22, "0");

/** `client` hears from the network on the handle named `name`, with `choices`. */
async function listen(client: NetworkClient, name: string, choices: Partial<PushSettings> = {}) {
  const handle = handleFor(name);
  if (!keys.has(handle)) keys.set(handle, crypto.getRandomValues(new Uint8Array(32)));
  await client.setPush({ relay: relay.url, handle, key: toHex(keys.get(handle)!), ...choices });
}

/** The next event's notes, opened, by the name of the device that heard each. */
async function heard(): Promise<Map<string, Note>> {
  const out = new Map<string, Note>();
  for (const sent of await relay.next()) {
    const name = sent.handle.replace(/0+$/, "");
    assert.ok(!out.has(name), `${name} heard twice`);
    assert.equal(sent.collapse, undefined, "a Lobby alert doesn't collapse");
    const bytes = await open(keys.get(sent.handle)!, sent.sealed);
    assert.ok(bytes, `${name}'s note didn't open`);
    out.set(name, JSON.parse(new TextDecoder().decode(bytes)) as Note);
  }
  return out;
}

const names = (notes: Map<string, Note>) => [...notes.keys()].sort();

after(() => assert.deepEqual(relay.problems, []));

describe("Lobby alerts", () => {
  test("a second speaker's line tells who chose them, once an hour, but not the speakers or anyone with the room open", async () => {
    await listen(as(alice), "alice-phone", { lobby: true });
    await listen(as(bob), "bob-phone", { lobby: true });
    await listen(as(carol), "carol-phone", { level: "all" });
    await listen(as(erin), "erin-phone", { lobby: true });
    await as(erin).lobby(0, true);

    await as(bob).say("anyone around for the game tonight?");
    await relay.quiet();

    await as(carol).say("me, at 8");
    const notes = await heard();
    assert.deepEqual(names(notes), ["alice-phone"], "bob spoke, carol spoke and didn't choose them, and erin has the room open");
    assert.deepEqual(notes.get("alice-phone"), {
      v: 1, kind: "lobby", fid: carol.fid, username: "carol", text: "me, at 8", pictures: 0, post: null, thread: null, usernames: ["carol", "bob"],
    });

    await as(bob).say("great");
    await relay.quiet();
  });

  test("an hour on, the next conversation tells them again, but not someone who muted a speaker", async () => {
    await fixture.network.advanceClock(60 * 60 + 1);
    await as(erin).mute(bob.fid);
    await as(bob).say("again tonight?");
    await relay.quiet();
    await as(carol).say("sure");
    assert.deepEqual(names(await heard()), ["alice-phone"], "erin's room is long closed, but she muted bob");
    await as(erin).unmute(bob.fid);
  });

  test("a device that stops choosing them hears no more", async () => {
    await fixture.network.advanceClock(60 * 60 + 1);
    await listen(as(alice), "alice-phone");
    await as(bob).say("one more?");
    await relay.quiet();
    await as(carol).say("go on");
    assert.deepEqual(names(await heard()), ["erin-phone"], "PUT /me/push without lobby turns them off");
  });
});
