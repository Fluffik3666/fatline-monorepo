import assert from "node:assert/strict";
import { after, before, describe, test } from "node:test";
import { NetworkClient } from "../client/client.ts";
import { Ed25519Key } from "../client/keys.ts";
import { toHex } from "../src/protocol/protobuf.ts";
import { open } from "../src/protocol/push.ts";
import type { Note } from "../src/protocol/push.ts";
import { rejects } from "./fixtures.ts";
import { FakeRelay } from "./relay.ts";
import { oldMember, pictureRow, seededNetwork } from "./seeded.ts";
import type { OldMember, SeededNetwork } from "./seeded.ts";

/**
 * What a network keeps for members and posts from before some of today's rules, laid in by hand
 * (seeded.ts) since no route makes them: a device a custody address approved is a device like any other;
 * the picture copied in for them is still the member's where they uploaded none; a custody approval
 * sent with a join is ignored; an invite locked to one account opens nothing; and a reply to a
 * story with no end of its own stays off profiles.
 */

const relay = new FakeRelay();
await relay.start();
after(() => relay.stop());

const hash = (n: number) => `0x${String(n).padStart(40, "0")}`;
/** An ordinary post of Ann's, a reply of hers to a story that has gone, from before those had `ends`, and her reply under that. */
const ANNS_POSTS = [
  `INSERT INTO posts (hash, fid, time, text, mentions, embeds, received) VALUES ('${hash(1)}', 3, 1001, 'An ordinary post', '[]', '[]', 1001)`,
  `INSERT INTO posts (hash, fid, time, text, mentions, embeds, received, story_reply, story_reply_fid)
    VALUES ('${hash(2)}', 3, 1002, 'To a story', '[]', '[]', 1002, '${hash(9)}', 7)`,
  `INSERT INTO posts (hash, fid, time, text, mentions, embeds, received, parent, parent_fid, root)
    VALUES ('${hash(3)}', 3, 1003, 'Under it', '[]', '[]', 1003, '${hash(2)}', 3, '${hash(2)}')`,
];

describe("what a network keeps for older members", () => {
  const ann = oldMember(3, "ann", { role: "admin", joined: 100, how: "invite" });
  // An account the network opened, with only the picture copied in for them.
  const bob = oldMember(1_000_000_000_001, "bob", { joined: 200, how: "invite", copiedPicture: "copied-picture-of-bob0" });
  // Older members, each one's device one a custody address approved.
  const carol = oldMember(7, "carol", { joined: 300 });
  const erin = oldMember(8, "erin", { joined: 400 });
  const frank = oldMember(9, "frank", { joined: 500 });
  let network: SeededNetwork;
  let admin: NetworkClient;
  const host = () => network.host;
  const join = (body: unknown) =>
    network.fetch("/api/v1/join", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
  const message = async (response: Response) => ((await response.json()) as { message: string }).message;

  before(async () => {
    network = await seededNetwork([
      "INSERT INTO settings (key, value) VALUES ('name', 'Cabin'), ('admin_fid', '3')",
      pictureRow("copied-picture-of-bob0", 1_000_000_000_001),
      ...[ann, bob, carol, erin, frank].flatMap((member: OldMember) => member.rows),
      // An invite the admin made for one account.
      "INSERT INTO invites (code, uses_left, expires, created, created_by, for_fid) VALUES ('FOR-ONE-PERSON-1', 1, NULL, 100, 3, 12)",
      ...ANNS_POSTS,
    ], { vars: { PUSH_RELAYS: relay.url } });
    admin = ann.client(network);
    assert.equal(await admin.signIn(), "approved");
  });
  after(async () => {
    await network?.stop();
  });

  test("a stray custody approval in a join from a device the network knows is ignored", async () => {
    const phone = NetworkClient.forNetwork(carol.client(network).identity, host());
    const response = await join({ ...phone.joinRequest(), deviceApproval: carol.approval });
    assert.equal(response.status, 200);
    assert.equal(await phone.signIn(), "approved");
  });

  test("a device a custody address approved can be named, and revoked when its last key ends", async () => {
    const named = NetworkClient.forNetwork(carol.client(network).identity, host());
    assert.equal((await join({ ...named.joinRequest(), name: "Carol's iPhone" })).status, 200);
    assert.equal(await named.signIn(), "approved");
    const keys = await named.keys();
    assert.equal(keys.find((key) => key.current)?.name, "Carol's iPhone");
    // Every other key of the device ends, then its own: the device is done.
    for (const key of keys.filter((key) => !key.current)) await named.endKey(key.key);
    await named.endKey(toHex(named.membership.networkKey.publicKey));
    const again = NetworkClient.forNetwork(carol.client(network).identity, host());
    const refused = await join(again.joinRequest());
    assert.equal(refused.status, 401);
    assert.match(await message(refused), /isn't signed in to that account any more/);
  });

  test("a device a custody address approved goes with its member, whether they leave or are removed", async () => {
    const leaving = erin.client(network);
    assert.equal(await leaving.signIn(), "approved");
    await leaving.leave();
    const gone = await join(NetworkClient.forNetwork(leaving.identity, host()).joinRequest());
    assert.equal(gone.status, 401);
    assert.match(await message(gone), /doesn't know that device/, "erin's device left with her");

    await admin.removeMember(frank.fid);
    const removed = await join(NetworkClient.forNetwork(frank.client(network).identity, host()).joinRequest());
    assert.equal(removed.status, 401);
    assert.match(await message(removed), /isn't signed in to that account any more/, "frank's is ended, as he's blocked");
  });

  test("a member with only the picture copied in for them shows it, in the members and on a push's face", async () => {
    const row = (await admin.members()).find((member) => member.fid === bob.fid)!;
    assert.match(row.avatar ?? "", /copied-picture-of-bob0/);
    assert.equal(row.ownAvatar, false, "it's the copied picture, not one bob uploaded");

    const handle = "ann-phone".padEnd(22, "0");
    const key = crypto.getRandomValues(new Uint8Array(32));
    await admin.setPush({ relay: relay.url, handle, key: toHex(key), level: "all" });
    const poster = bob.client(network);
    assert.equal(await poster.signIn(), "approved");
    await poster.post({ text: "Still my picture" });
    const [sent] = await relay.next();
    const bytes = await open(key, sent!.sealed);
    const note = JSON.parse(new TextDecoder().decode(bytes!)) as Note;
    assert.equal(note.fid, bob.fid);
    assert.match(note.face ?? "", /copied-picture-of-bob0/);
  });

  test("a reply to a story, from before those ended with it, stays off its author's profile, with what's under it", async () => {
    const listed = async (kind: string) => {
      const response = await network.fetch(`/api/v1/members/3/posts?kind=${kind}`, { headers: { authorization: `Bearer ${admin.membership.token}` } });
      return ((await response.json()) as { posts: { hash: string }[] }).posts.map((post) => post.hash);
    };
    assert.deepEqual(await listed("posts"), [hash(1)]);
    assert.deepEqual(await listed("replies"), []);
  });

  test("an invite locked to one account still opens no account, and spends nothing", async () => {
    await rejects(NetworkClient.openAccount(host(), { invite: "FOR-ONE-PERSON-1", username: "sam" }), 404, /isn't valid/);
    assert.equal((await network.fetch("/api/v1/invites/FOR-ONE-PERSON-1")).status, 404);
    const invite = (await admin.invites()).find((row) => row.code === "FOR-ONE-PERSON-1")!;
    assert.deepEqual([invite.used, invite.usesLeft], [0, 1]);
    assert.ok(!("forFid" in invite) && !("forUsername" in invite), "nothing says whom it was for");
    // A good invite still opens one, so it's that invite, not the way in.
    const { code } = await admin.createInvite();
    const opened = await NetworkClient.openAccount(host(), { invite: code, username: "sam", device: Ed25519Key.random() });
    assert.ok(opened.fid > 0);
  });
});
