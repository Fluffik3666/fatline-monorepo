import assert from "node:assert/strict";
import { describe, test } from "node:test";
import { TEST_PNG } from "../client/local.ts";
import type { Lobby, LobbyLine } from "../src/protocol/api.ts";
import { alice, bob, carol, erin, now, rejects, useCabin } from "./fixtures.ts";

/** The Lobby (docs/NETWORK.md, Lobby), features-off.test.ts has a network without it. */

const fixture = useCabin();
const { as } = fixture;

/** A live room's socket, what it has heard, and a wait for what it hears next. */
async function opened(socket: WebSocket) {
  const heard: string[] = [];
  socket.addEventListener("message", (event) => heard.push(String(event.data)));
  await new Promise<void>((resolve, reject) => {
    socket.addEventListener("open", () => resolve());
    socket.addEventListener("error", () => reject(new Error("The socket didn't open.")));
  });
  return {
    socket,
    heard,
    async next(wait = 3000) {
      for (const deadline = Date.now() + wait; heard.length === 0;) {
        if (Date.now() > deadline) throw new Error("Heard nothing.");
        await new Promise((resolve) => setTimeout(resolve, 20));
      }
      return heard.shift()!;
    },
    async closed() {
      const done = new Promise((resolve) => socket.addEventListener("close", resolve));
      socket.close(1000);
      await done;
    },
  };
}

describe("the Lobby", () => {
  test("the network says it has one, and sends Lobby alerts", async () => {
    const network = await as(bob).network();
    assert.equal(network.lobby, true);
    assert.equal(network.lobbyAlerts, true);
  });

  test("it has no voice: no word of it, even to an app that asks, and its routes answer 404", async () => {
    assert.equal("lobbyVoice" in (await as(bob).network()), false);
    as(bob).features = "lobby-24h, lobby-voice";
    try {
      assert.equal("voice" in (await as(bob).lobby()), false);
      const token = as(bob).membership.token!;
      for (const path of ["join", "talk", "listen", "mic", "leave"]) {
        const answer = await fixture.network.fetch(`/api/v1/lobby/voice/${path}`, { method: "POST", headers: { authorization: `Bearer ${token}` } });
        assert.equal(answer.status, 404, path);
      }
    } finally {
      as(bob).features = "";
    }
  });

  test("a line is everyone's at once, oldest first, and a later read asks for what's new", async () => {
    const first = await as(bob).say("anyone around for lunch?");
    assert.equal(first.username, "bob");
    assert.equal(first.ends, first.time + 60 * 60);
    const second = await as(carol).say("me,\nlanding in 20");
    assert.equal(second.text, "me, landing in 20", "one line");
    const page = await as(alice).lobby();
    const mine = page.lines.filter((line) => [first.id, second.id].includes(line.id));
    assert.deepEqual(mine.map((line) => line.text), ["anyone around for lunch?", "me, landing in 20"]);
    assert.deepEqual((await as(alice).lobby(first.id)).lines.map((line) => line.id), [second.id]);
  });

  test("who's here is who has it open, and Home's bar doesn't count", async () => {
    await as(erin).lobby(0, false);
    assert.ok(!(await as(alice).lobby()).here.some((person) => person.fid === erin.fid));
    const opened = await as(erin).lobby(0, true);
    assert.ok(opened.here.some((person) => person.fid === erin.fid), "counted at once");
    assert.ok((await as(alice).lobby()).here.some((person) => person.fid === erin.fid));
  });

  test("someone you muted is left out", async () => {
    const said = await as(carol).say("from carol");
    await as(alice).mute(carol.fid);
    const page = await as(alice).lobby();
    assert.ok(!page.lines.some((line) => line.id === said.id));
    assert.ok((await as(bob).lobby()).lines.some((line) => line.id === said.id), "still everyone else's");
    await as(alice).unmute(carol.fid);
  });

  test("a line counts as a member's last activity", async () => {
    const start = now();
    await as(erin).say("erin, in the Lobby");
    const listed = (await as(bob).members()).find((member) => member.fid === erin.fid)!;
    assert.ok(listed.active! >= start);
  });

  test("the server holds a line's rules", async () => {
    await rejects(as(bob).say("   "), 400, /Say something/);
    await rejects(as(bob).say("x".repeat(281)), 400, /280/);
    await rejects(as(bob).say("abc‮def"), 400, /reverse or hide/);
    assert.ok(await as(bob).say("x".repeat(280)));
  });

  test("a line lasts 24 hours for an app that says lobby-24h, six for lobby-6h, and an hour for older builds", async () => {
    as(bob).features = "feedback-replies, lobby-6h, lobby-24h";
    try {
      const said = await as(bob).say("a day");
      assert.equal(said.ends, said.time + 24 * 60 * 60);
      const line = (await as(bob).lobby(said.id - 1)).lines.find((each) => each.id === said.id);
      assert.equal(line?.ends, said.time + 24 * 60 * 60);
    } finally {
      as(bob).features = "";
    }
    as(carol).features = "feedback-replies, lobby-6h";
    try {
      const six = (await as(carol).lobby()).lines.at(-1)!;
      assert.equal(six.ends, six.time + 6 * 60 * 60, "builds before lobby-24h drop a line whose end is more than six hours on");
    } finally {
      as(carol).features = "";
    }
    const old = (await as(carol).lobby()).lines.at(-1)!;
    assert.equal(old.ends, old.time + 60 * 60, "the oldest builds drop a line whose end isn't an hour on");
  });

  test("a line goes 24 hours after it's sent", async () => {
    const said = await as(bob).say("gone soon");
    await fixture.network.runHourly(now() + 6 * 60 * 60 + 60);
    for (const person of [alice, bob, carol, erin]) assert.equal(await as(person).signIn(), "approved");
    assert.ok((await as(alice).lobby()).lines.some((line) => line.id === said.id), "still there after six hours");
    await fixture.network.runHourly(now() + 24 * 60 * 60 + 60);
    for (const person of [alice, bob, carol, erin]) assert.equal(await as(person).signIn(), "approved");
    assert.ok(!(await as(alice).lobby()).lines.some((line) => line.id === said.id));
  });

  test("the live room says when to read: when someone comes, says something, or goes", async () => {
    assert.equal((await as(bob).network()).lobbyLive, true);
    await as(bob).lobby(0, true);
    const bobs = await opened(as(bob).live());
    await as(carol).lobby(0, true);
    const carols = await opened(as(carol).live());
    assert.equal(await bobs.next(), "new", "carol came");
    const said = await as(alice).say("live?");
    assert.equal(await bobs.next(), "new");
    assert.equal(await carols.next(), "new");
    assert.ok((await as(bob).lobby(said.id - 1)).lines.some((line) => line.id === said.id), "and the read has it");
    carols.socket.send("ping");
    assert.equal(await carols.next(), "pong", "kept alive without a read");
    assert.ok((await as(bob).lobby()).here.some((person) => person.fid === carol.fid));
    await carols.closed();
    assert.equal(await bobs.next(), "new", "carol went");
    assert.equal((await as(bob).lobby()).here.find((person) => person.fid === carol.fid)?.away, true, "and shows as away at once");
    assert.deepEqual(carols.heard, [], "nothing but new and pong goes down a socket");
    await bobs.closed();
  });

  test("only a member gets a live room, and only as a WebSocket", async () => {
    const stranger = new WebSocket(`ws://${fixture.network.host}/api/v1/lobby/live`);
    await assert.rejects(opened(stranger), /didn't open/);
    const token = as(bob).membership.token!;
    const plain = await fixture.network.fetch("/api/v1/lobby/live", { headers: { authorization: `Bearer ${token}` } });
    assert.equal(plain.status, 426);
  });

  test("a reply quotes the line it answers while that's there", async () => {
    const asked = await as(bob).say("who's bringing chairs?");
    const answered = await as(carol).say("I've got four", asked.id);
    assert.deepEqual(answered.reply, { id: asked.id, fid: bob.fid, username: "bob", text: "who's bringing chairs?" }, "the answer quotes it");
    const read = (await as(alice).lobby(asked.id)).lines.find((line) => line.id === answered.id);
    assert.deepEqual(read?.reply, answered.reply, "and so does a read");
    assert.equal((await as(alice).lobby(asked.id - 1)).lines.find((line) => line.id === asked.id)?.reply, undefined, "a plain line quotes nothing");
    await as(alice).mute(bob.fid);
    assert.equal((await as(alice).lobby(asked.id)).lines.find((line) => line.id === answered.id)?.reply, undefined, "nor a muted member's line");
    await as(alice).unmute(bob.fid);
    const astray = await as(carol).say("to nothing", 999_999);
    assert.equal(astray.reply, undefined, "a reply to a line that's gone goes as a plain line");
    await rejects(as(carol).say("to what?", -1), 400, /reply/);
  });

  test("who's typing shows to the others until their line comes", async () => {
    await as(alice).lobby(0, true);
    await as(bob).lobby(0, true);
    await as(bob).typing();
    const seen = (await as(alice).lobby()).typing;
    assert.deepEqual(seen.map((person) => person.fid), [bob.fid]);
    assert.ok(seen[0]!.until > now() && seen[0]!.until <= now() + 6 + 1, "for six seconds");
    assert.deepEqual((await as(bob).lobby()).typing, [], "not to the one typing");
    await as(alice).mute(bob.fid);
    assert.deepEqual((await as(alice).lobby()).typing, [], "nor to someone who muted them");
    await as(alice).unmute(bob.fid);
    await as(bob).say("done typing");
    assert.deepEqual((await as(alice).lobby()).typing, [], "their line ends it");
  });

  test("the live room says when someone starts typing", async () => {
    await as(bob).lobby(0, true);
    const bobs = await opened(as(bob).live());
    await as(carol).lobby(0, true);
    await as(carol).typing();
    assert.equal(await bobs.next(), "new", "carol is typing");
    assert.ok((await as(bob).lobby()).typing.some((person) => person.fid === carol.fid));
    await as(carol).say("hi");
    await bobs.closed();
  });

  // Faces come from three places, the members here, the speaker's line, and a read of anyone else, so each
  // must name people as GET /members does (lobby.ts).
  test("a read names everyone as the member list does, and a line's answer is the line a read sends", async () => {
    const picture = await as(carol).uploadImage(TEST_PNG, "image/png");
    await as(carol).updateProfile({ avatar: picture.id });
    await as(bob).lobby(0, true);
    await as(carol).lobby(0, true);
    const asked = await as(erin).say("who has the key?");
    const answered = await as(bob).say("carol does", asked.id);
    const told = await as(carol).say("on my way");
    await as(carol).typing();
    const faces = new Map((await as(alice).members()).map((member) => [member.fid, { username: member.username, avatar: member.avatar }]));
    const face = (fid: number) => ({ fid, ...faces.get(fid)! });
    assert.ok(faces.get(carol.fid)!.avatar, "carol's own picture");
    const line = (said: LobbyLine) => ({
      id: said.id, fid: said.fid, ...faces.get(said.fid)!, time: said.time, text: said.text, ends: said.ends, ...(said.reply ? { reply: said.reply } : {}),
    });
    assert.deepEqual(answered.reply, { id: asked.id, fid: erin.fid, username: faces.get(erin.fid)!.username, text: "who has the key?" });

    // From Home's bar: not all the lines' authors are here.
    const bar = await as(alice).lobby(asked.id - 1);
    assert.deepEqual(bar.lines, [asked, answered, told].map(line));
    assert.deepEqual(bar.lines, [asked, answered, told], "each line's answer is the line as reads send it");
    for (const fid of [bob.fid, carol.fid]) assert.ok(bar.here.some((person) => person.fid === fid), `${fid} is here`);
    assert.deepEqual(bar.here, bar.here.map((person) => face(person.fid)));
    assert.deepEqual(bar.typing.map(({ until: _, ...person }) => person), [face(carol.fid)]);

    // Opening it, the viewer is named before anyone else; a poll with nothing new names who's here.
    const opened = await as(erin).lobby(told.id, true);
    assert.deepEqual(opened.lines, []);
    assert.deepEqual(opened.here[0], face(erin.fid));
    assert.deepEqual(opened.here, opened.here.map((person) => face(person.fid)));
    const quiet = await as(bob).lobby(told.id, true);
    assert.deepEqual(quiet.lines, []);
    assert.deepEqual(quiet.here, quiet.here.map((person) => face(person.fid)));
    assert.ok(quiet.here.some((person) => person.fid === erin.fid));
  });

  test("removing a member takes their lines", async () => {
    const said = await as(erin).say("bye");
    await as(alice).removeMember(erin.fid);
    assert.ok(!(await as(bob).lobby()).lines.some((line) => line.id === said.id));
  });

  test("the feed scope says new on posts and deletes without counting the listener in the Lobby", async () => {
    // Ensure alice doesn't have the room open from earlier tests: closing it leaves her away.
    const out = await opened(as(alice).live());
    await out.closed();
    const open = (page: Lobby) => page.here.some((person) => person.fid === alice.fid && !person.away);
    assert.ok(!open(await as(alice).lobby()), "alice starts out of the Lobby");
    const feedSocket = await opened(as(alice).live("feed"));
    // Feed listeners don't count as here in the Lobby.
    assert.ok(!open(await as(alice).lobby()), "feed socket does not count alice as here");
    // A new post pokes the feed socket.
    const postedHash = await as(carol).post({ text: "hello feed" });
    assert.equal(await feedSocket.next(), "new", "new post pokes feed");
    // Deleting a post also pokes the feed socket so deletes take effect everywhere.
    await as(carol).remove(postedHash);
    assert.equal(await feedSocket.next(), "new", "delete pokes feed");
    // Closing a feed socket does not remove a member who is in the Lobby.
    await as(alice).lobby(0, true);
    await feedSocket.closed();
    assert.ok(open(await as(bob).lobby()), "closing feed socket keeps alice in lobby_here, with the room open");
  });

  // Last: these move the network's clock on, past the five minutes the lines before them were said in.
  test("someone who leaves stays here, away, for five minutes after their last read, and isn't typing", async () => {
    const seen = async () => (await as(alice).lobby()).here.find((person) => person.fid === bob.fid);
    await as(bob).lobby(0, true);
    const bobs = await opened(as(bob).live());
    assert.deepEqual(await seen(), { fid: bob.fid, username: "bob", avatar: null }, "open: not away");
    await as(bob).typing();
    await bobs.closed();
    assert.equal((await seen())?.away, true, "away once the live room closes");
    assert.ok(!(await as(alice).lobby()).typing.some((person) => person.fid === bob.fid), "and not typing");
    await as(bob).lobby(0, true);
    assert.equal((await seen())?.away, undefined, "opening it again ends being away");
    assert.equal((await as(bob).lobby(0, true)).here[0]?.fid, bob.fid, "and the one opening it comes first");
    const everyone = (await as(alice).lobby()).here;
    const firstAway = everyone.findIndex((person) => person.away);
    assert.ok(firstAway === -1 || everyone.slice(firstAway).every((person) => person.away), "those with it open come before those away");
    await fixture.network.advanceClock(61);
    assert.equal((await seen())?.away, true, "a minute without a read is away too");
    await fixture.network.advanceClock(240);
    assert.equal(await seen(), undefined, "and five minutes is gone");
  });

  test("Home's read says when two or more others are talking, without anyone you muted", async () => {
    await fixture.network.advanceClock(301);
    const asked = await as(bob).say("anyone around for the game tonight?");
    assert.equal((await as(alice).lobby()).talk, undefined, "one person isn't a conversation");
    const answered = await as(carol).say("me, at 8");
    assert.deepEqual((await as(alice).lobby()).talk, {
      since: asked.time,
      people: [{ fid: carol.fid, username: "carol", avatar: answered.avatar }, { fid: bob.fid, username: "bob", avatar: asked.avatar }],
      line: { fid: carol.fid, username: "carol", text: "me, at 8" },
    });
    assert.equal((await as(bob).lobby()).talk, undefined, "not to someone talking in it");
    assert.equal((await as(alice).lobby(0, true)).talk, undefined, "nor to a read with the room open");
    await as(alice).mute(carol.fid);
    assert.equal((await as(alice).lobby()).talk, undefined, "nor when one of the two is muted");
    await as(alice).unmute(carol.fid);
    await fixture.network.advanceClock(301);
    assert.equal((await as(alice).lobby()).talk, undefined, "five minutes on, it's over");
  });
});
