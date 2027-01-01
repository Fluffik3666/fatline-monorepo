import assert from "node:assert/strict";
import { DatabaseSync } from "node:sqlite";
import { after, before, describe, test } from "node:test";
import type { NetworkClient } from "../client/client.ts";
import { Ed25519Key, signLink } from "../client/keys.ts";
import { newPerson, startNetwork, TEST_PNG } from "../client/local.ts";
import type { TestNetwork } from "../client/local.ts";
import { makeLike, makePost, makeRemoval, makeStory } from "../src/protocol/messages.ts";
import { toHex } from "../src/protocol/protobuf.ts";
import { MIGRATIONS, SCHEMA } from "../src/server/migrations.ts";

/**
 * What each route costs in D1 rows, on a network of a known size, and the query plan of every statement
 * the routes and the hourly job run. The Worker reports both in COST_HEADERS mode. A route over its
 * budget, or a new full scan of a table that grows, fails here instead of reaching a reviewer.
 * COST_DEBUG=1 prints what each route measured, for setting a budget.
 */

const admin = newPerson("owner");
let network: TestNetwork;
let owner: NetworkClient;
const members: NetworkClient[] = [];
let root = "";
const statements = new Set<string>();

interface Cost {
  status: number;
  read: number;
  written: number;
  /** Calls to D1, a batch one however many statements it has (meter.ts, Trips). */
  trips: number;
  /** Of those, how many the request waited for in turn: calls made together count once. */
  waits: number;
}

async function cost(response: Response): Promise<Cost> {
  for (const sql of JSON.parse(Buffer.from(response.headers.get("x-sql") ?? "W10=", "base64").toString()) as string[]) statements.add(sql);
  await response.arrayBuffer();
  return {
    status: response.status, read: Number(response.headers.get("x-rows-read")), written: Number(response.headers.get("x-rows-written")),
    trips: Number(response.headers.get("x-d1-trips")), waits: Number(response.headers.get("x-d1-waits")),
  };
}

const api = (client: NetworkClient, method: string, path: string, body?: RequestInit["body"], type = "application/json") =>
  network.fetch(`/api/v1${path}`, { method, headers: { authorization: `Bearer ${client.membership.token}`, "content-type": type }, body });

/** As the iPhone app asks. */
const asPhone = (client: NetworkClient, path: string) =>
  network.fetch(`/api/v1${path}`, { headers: { authorization: `Bearer ${client.membership.token}` } });

const send = (client: NetworkClient, bytes: Uint8Array) => api(client, "POST", "/messages", bytes as RequestInit["body"], "application/octet-stream");

before(async () => {
  network = await startNetwork({
    vars: { COST_HEADERS: "1" },
  });
  owner = await network.open(admin);
  await owner.signIn();
  for (let index = 0; index < 12; index++) {
    const client = await network.open(newPerson(`m${index}`), (await owner.createInvite()).code);
    await client.signIn();
    members.push(client);
  }
  // 150 posts, and a thread of 250 replies with a like from everyone.
  for (let index = 0; index < 150; index++) await members[index % 12]!.post({ text: `Post ${index}` });
  root = await owner.post({ text: "A long thread" });
  for (let index = 0; index < 250; index++) await members[index % 12]!.reply({ fid: admin.fid, hash: root }, { text: `Reply ${index}` });
  for (const member of members) await member.like({ fid: admin.fid, hash: root });
  // A read that signs a picture link, which makes the network's link secret, read once an isolate after
  // (media.ts, linkSecret), so no route's round trips below count making it.
  await (await api(owner, "GET", `/posts/${root}/likes?limit=1`)).arrayBuffer();
});

after(async () => {
  await network?.stop();
});

/**
 * Ten checks' rows, by what they read, for "a device's checks while others post and like". Activity
 * and stories each have a tag of their own (store.ts, versionTag), so theirs stay small. The feed is
 * `threads=2`: each change reads every reply the viewer can see on the page once, here the long thread's
 * 250, for an exact count and whose they are.
 */
const GUARD = { feed: 5800, activity: 200, stories: 250 };

/**
 * Each route's budget, a little over what it measured on this network when the test was written. The hot
 * routes the iPhone waits on also carry their round trips to D1 (`trips`, and `waits`, those in turn),
 * counted for the whole request: the session, the daily check, and the read's count are each one. Exact,
 * not a budget, so a change that saves one moves its number down in the same commit.
 */
// A post, like or Lobby line also writes the member's `active`, unless it's already as late, and the
// `active` version, unless it's already odd (migrations.ts).
describe("what each route costs", () => {
  const within = (measured: Cost, budget: { read?: number; written?: number; trips?: number; waits?: number }, what: string) => {
    if (process.env.COST_DEBUG) console.log(what, measured.read, measured.written, `trips ${measured.trips}`, `waits ${measured.waits}`);
    assert.ok(measured.status < 400, `${what} answered ${measured.status}`);
    if (budget.read !== undefined) assert.ok(measured.read <= budget.read, `${what} read ${measured.read} rows, over ${budget.read}`);
    if (budget.written !== undefined) assert.ok(measured.written <= budget.written, `${what} wrote ${measured.written} rows, over ${budget.written}`);
    if (budget.trips !== undefined) assert.equal(measured.trips, budget.trips, `${what} made ${measured.trips} round trips to D1, not ${budget.trips}`);
    if (budget.waits !== undefined) assert.equal(measured.waits, budget.waits, `${what} waited for ${measured.waits} round trips in turn, not ${budget.waits}`);
  };

  test("reads", async () => {
    within(await cost(await api(owner, "GET", "/feed")), { read: 180, written: 8 }, "the feed");
    within(await cost(await api(owner, "GET", "/feed")), { read: 10, written: 0, trips: 1, waits: 1 }, "the feed again, from the cache");
    const profile = `/members/${members[0]!.fid}/posts`;
    within(await cost(await api(owner, "GET", profile)), { read: 95, written: 6 }, "member posts");
    within(await cost(await api(owner, "GET", profile + "?kind=replies")), { read: 180, written: 6 }, "member replies");
    within(await cost(await api(owner, "GET", "/feed?replies=1")), { read: 220, written: 6 }, "the feed with replies");
    within(await cost(await api(owner, "GET", "/feed?threads=1")), { read: 340, written: 6, trips: 5, waits: 4 }, "the feed one conversation an item");
    within(await cost(await api(owner, "GET", "/feed?threads=2")), { read: 600, written: 6, trips: 5, waits: 4 }, "the feed with `threads=2`");
    // The next page: the long thread was on the first, so these 50 posts have no replies.
    const { next } = (await (await api(owner, "GET", "/feed?threads=1")).json()) as { next: string };
    within(await cost(await api(owner, "GET", `/feed?threads=1&cursor=${next}`)), { read: 220, written: 6, trips: 3, waits: 2 },
      "the feed one conversation an item, a page without replies");
    within(await cost(await api(owner, "GET", `/feed?threads=2&cursor=${next}`)), { read: 220, written: 6, trips: 3, waits: 2 },
      "the feed with `threads=2`, a page without replies");
    // Activity's calls hang on whether a like makes the page, which same-second hashes decide, so only its
    // waits are held: the likers are read beside the posts, in no turn of their own.
    within(await cost(await api(owner, "GET", "/activity")), { read: 400, written: 4, waits: 5 }, "activity");
    within(await cost(await api(owner, "GET", "/activity?likes=1")), { read: 480, written: 4, waits: 4 }, "activity with likes");
    within(await cost(await api(owner, "GET", "/activity?likes=1&quotes=1&joins=1&browsers=1")), { read: 400, written: 4, waits: 4 }, "activity with joins and browsers");
    within(await cost(await api(owner, "GET", `/posts/${root}`)), { read: 600, written: 4, trips: 3, waits: 2 }, "a thread's first page of 200");
    // Every app gets the same answer, so the iPhone's is the one kept.
    within(await cost(await asPhone(owner, `/posts/${root}`)), { read: 10, written: 0, trips: 1, waits: 1 }, "a thread's first page, as the iPhone asks, from the cache");
    await members[2]!.mute(members[3]!.fid);
    within(await cost(await api(members[2]!, "GET", `/posts/${root}`)), { read: 800, written: 4, trips: 4, waits: 3 }, "a thread's first page, muting someone in it");
    within(await cost(await api(members[2]!, "GET", "/feed?threads=1")), { read: 420, written: 6, trips: 6, waits: 5 },
      "the feed one conversation an item, muting someone");
    within(await cost(await api(members[2]!, "GET", "/feed?threads=2")), { read: 950, written: 6, trips: 6, waits: 4 },
      "the feed with `threads=2`, muting someone");
    await members[2]!.unmute(members[3]!.fid);
    within(await cost(await api(members[5]!, "GET", `/posts/${root}/likes`)), { read: 80, written: 4, trips: 2, waits: 2 }, "who liked a post, all 12");
    within(await cost(await api(members[5]!, "GET", `/posts/${root}/likes?limit=3`)), { read: 30, written: 4, trips: 2, waits: 2 },
      "the 3 newest likers, for an opened post");
    // The first read after anyone posts, likes or speaks moves `active` on to even, once for every reader, in a
    // trip of its own. The next reads don't.
    within(await cost(await api(owner, "GET", "/members")), { read: 60, written: 1, trips: 3, waits: 3 }, "the member list");
    within(await cost(await api(members[1]!, "GET", "/members")), { read: 60, written: 0, trips: 2, waits: 2 }, "the member list, once it's even");
    within(await cost(await api(owner, "GET", "/network")), { read: 15, written: 0 }, "the network");
  });

  test("unchanged pages validate membership and the tag in one round trip", async () => {
    const reader = members[1]!;
    for (const path of ["/feed?threads=1&stacks=2", `/posts/${root}`, "/members", "/activity?likes=1&browsers=1"]) {
      const first = await asPhone(reader, path);
      assert.equal(first.status, 200);
      const tag = first.headers.get("etag");
      assert.ok(tag);
      await first.arrayBuffer();
      const response = await network.fetch("/api/v1" + path, { headers: {
        authorization: `Bearer ${reader.membership.token}`, "if-none-match": tag,
      } });
      const result = await cost(response);
      assert.equal(result.status, 304, path);
      within(result, { written: 0, trips: 1, waits: 1 }, path);
    }
  });

  test("changes", async () => {
    const handles = new Map((await owner.members()).map((member) => [member.username, member.fid]));
    const mentions = [...handles.keys()].filter((name) => name.startsWith("m")).slice(0, 10).map((name) => `@${name}`).join(" ");
    const [poster, liker] = [members[0]!, members[1]!];
    const post = await makePost(poster.fid, { text: mentions, handles, embeds: [{ url: "https://x.example/test/page.html" }, { url: "https://y.example/a" }] },
      poster.membership.networkKey);
    within(await cost(await send(poster, post.bytes)), { read: 100, written: 60 }, "a post with ten mentions and two links");
    const previews = JSON.stringify({ previews: [{ url: "https://x.example/test/page.html", title: "A page", description: "About it" }] });
    within(await cost(await api(poster, "PUT", `/posts/${post.hash}/previews`, previews)), { read: 60, written: 10 }, "a post's previews from its app");
    within(await cost(await api(owner, "GET", "/feed")), { read: 180, written: 6 }, "the feed, with that post's previews");
    within(await cost(await send(liker, (await makeLike(liker.fid, { fid: poster.fid, hash: post.hash }, liker.membership.networkKey)).bytes)),
      { read: 55, written: 12 }, "a like, on a post with ten mentions");
    within(await cost(await send(poster, (await makeRemoval(poster.fid, post.hash, poster.membership.networkKey)).bytes)),
      { read: 115, written: 35 }, "a delete");
    within(await cost(await api(members[2]!, "PATCH", "/me", JSON.stringify({ bio: "Hello" }))), { read: 15, written: 5 }, "a profile change");
    within(await cost(await api(members[2]!, "PUT", `/mutes/${members[3]!.fid}`)), { read: 10, written: 5 }, "a mute");
    within(await cost(await api(members[2]!, "POST", "/media", TEST_PNG as RequestInit["body"], "image/png")), { read: 10, written: 10 }, "an upload");

    // Ten pictures: one read checks them all, and the feed reads their sizes together.
    const pictureTaker = members[4]!;
    const uploads: string[] = [];
    for (let index = 0; index < 10; index++) {
      uploads.push(((await (await api(pictureTaker, "POST", "/media", TEST_PNG as RequestInit["body"], "image/png")).json()) as { url: string }).url);
    }
    const pictured = await makePost(pictureTaker.fid, { text: "Ten pictures", embeds: uploads.map((url) => ({ url })) }, pictureTaker.membership.networkKey);
    within(await cost(await send(pictureTaker, pictured.bytes)), { read: 110, written: 45 }, "a post with ten pictures");
    within(await cost(await api(owner, "GET", "/feed")), { read: 180, written: 6 }, "the feed, with ten pictures in it");
    within(await cost(await send(pictureTaker, (await makeRemoval(pictureTaker.fid, pictured.hash, pictureTaker.membership.networkKey)).bytes)),
      { read: 135, written: 50 }, "deleting a post with ten pictures");
  });

  test("browsers", async () => {
    const member = members[4]!;
    const browser = Ed25519Key.random();
    const asking = () => network.fetch("/api/v1/link", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(signLink(network.host, browser)) });
    assert.equal((await cost(await asking())).status, 404);
    await member.approveBrowser(browser.publicKey, "Chrome on Mac");
    within(await cost(await asking()), { read: 6, written: 0 }, "a browser asking who approved it");
    within(await cost(await api(member, "GET", "/me/keys")), { read: 12, written: 0 }, "a member's own keys");
    // 9 since a device's last key ending is checked for, one row more.
    within(await cost(await api(member, "DELETE", `/me/keys/${toHex(browser.publicKey)}`)), { read: 9, written: 4 }, "ending a browser's key");
  });

  test("the admin's lists", async () => {
    within(await cost(await api(owner, "GET", "/admin/log")), { read: 520 }, "the log");
  });

  test("a device's checks while others post and like", async () => {
    // Each device checks the feed, Activity, and stories once a minute, all against its member's daily
    // reads. On a busy network others post and like between checks, none of it about this viewer: the
    // feed changes each time, but Activity and stories shouldn't cost more than a cached answer.
    // The owner, whose Activity is long: the thread of 250 replies, liked by everyone.
    const [viewer, poster, liker] = [owner, members[8]!, members[9]!];
    const told = [await poster.story({ text: "A story" }), await liker.story({ text: "Another" })];
    const paths = ["/feed?threads=2", "/activity?likes=1&quotes=1&joins=1&stories=1", "/stories"];
    const check = async () => Promise.all(paths.map(async (path) => (await cost(await api(viewer, "GET", path))).read));
    await check();
    const totals = paths.map(() => 0);
    for (let round = 0; round < 10; round++) {
      const hash = await poster.post({ text: `Busy ${round}` });
      await liker.like({ fid: poster.fid, hash });
      (await check()).forEach((read, index) => (totals[index]! += read));
    }
    // The stories test counts live stories of its own.
    await poster.remove(told[0]!);
    await liker.remove(told[1]!);
    if (process.env.COST_DEBUG) console.log("ten checks, by path", paths, totals);
    const [feed, activity, stories] = totals as [number, number, number];
    assert.ok(feed <= GUARD.feed, `ten checks' feeds read ${feed} rows, over ${GUARD.feed}`);
    assert.ok(activity <= GUARD.activity, `ten checks' Activity read ${activity} rows, over ${GUARD.activity}`);
    assert.ok(stories <= GUARD.stories, `ten checks' stories read ${stories} rows, over ${GUARD.stories}`);
  });

  test("a member's day of reads", async () => {
    const reader = await network.open(newPerson("reader"), (await owner.createInvite()).code);
    await reader.signIn();
    // A new cursor each time misses the cache, so each read reads a page of the feed, past FREE_READ.
    const page = (index: number) =>
      api(reader, "GET", `/feed?cursor=${Buffer.from(`${Math.floor(Date.now() / 1000) + 3600 - index}:0x${"f".repeat(40)}`).toString("base64url")}`);
    const spent = await network.fetch(`/__test/daily?fid=${reader.fid}&kind=reads&left=1`, { method: "POST" });
    assert.equal(spent.status, 204);
    for (let index = 0; index < 3; index++) assert.equal((await cost(await api(reader, "GET", "/network"))).status, 200, "a read of a few rows doesn't count");
    const last = await cost(await page(0));
    assert.equal(last.status, 200, "the day's last read");
    assert.ok(last.read > 100, `a page of the feed read only ${last.read} rows`);
    const refused = await page(1);
    assert.equal(refused.status, 429);
    assert.match(await refused.text(), /lot of reading for one day/);
    assert.equal((await cost(await api(reader, "GET", "/network"))).status, 429, "every read waits for tomorrow");
    assert.ok(await reader.post({ text: "Changes still work" }));
    assert.equal((await cost(await api(owner, "GET", "/feed"))).status, 200, "it's per member");
  });

  test("the hourly job", async () => {
    const now = Math.floor(Date.now() / 1000);
    // The first run also clears the 13 expired passkey-open challenges in `used_signatures` from `before()`.
    within(await cost(await network.fetch(`/__test/hourly?at=${now + 3600}`, { method: "POST" })), { read: 150, written: 30 }, "the hourly job");
    within(await cost(await network.fetch(`/__test/hourly?at=${now + 7200}`, { method: "POST" })), { read: 150, written: 20 }, "the hourly job again");
  });

  // Read every few seconds while it's open, so a read must stay small, and presence writes at most every 20 seconds.
  test("the lobby", async () => {
    const [one, two] = [members[3]!, members[4]!];
    for (let index = 0; index < 20; index++) await (index % 2 ? one : two).say(`Line ${index}`);
    // The session and key checks, the insert, and the speaker's face for the answer. Six written: the row,
    // its three indexes (time for the hourly delete, fid for a removal, lobby_talk for who's talking), and
    // AUTOINCREMENT's counter, which keeps ids growing after the newest line expires, so a poll's `after`
    // never skips one. Behind the answer, Lobby alerts read who spoke in the last five minutes, these 21
    // lines, and with two speakers, who's due one (push.ts, notifyLobbyTalk): two trips more, one waited for.
    within(await cost(await api(one, "POST", "/lobby", JSON.stringify({ text: "One more" }))), { read: 40, written: 7, trips: 5, waits: 4 }, "a line");
    within(await cost(await api(two, "GET", "/lobby?here=1")), { read: 60, written: 3, trips: 3, waits: 3 }, "the room, opening it");
    within(await cost(await api(two, "GET", "/lobby?here=1&after=21")), { read: 15, written: 0, trips: 2, waits: 2 }, "the room again, nothing new, within 20 seconds");
    // With who's talking: the last five minutes' 22 lines, from lobby_talk, and the newest one's words.
    // Under FREE_READ (daily.ts), so it doesn't count for the day.
    within(await cost(await api(one, "GET", "/lobby")), { read: 100, written: 0, trips: 3, waits: 3 }, "Home's bar");
    // Typing, said every few seconds while someone types: their presence row, as they're here, which the
    // upsert counts twice (the seen index doesn't move).
    within(await cost(await api(two, "POST", "/lobby/typing")), { read: 10, written: 2 }, "typing");
    // A reply: the line it answers, read for the insert and the answer, and the speaker's typing cleared.
    within(await cost(await api(two, "POST", "/lobby", JSON.stringify({ text: "Me too", reply: 21 }))), { read: 45, written: 8, trips: 5, waits: 4 }, "a reply");
  });

  // Last: its hourly run is a day ahead, which ends everyone's sessions.
  test("stories", async () => {
    const [teller, watcher] = [members[5]!, members[6]!];
    const upload = ((await (await api(teller, "POST", "/media", TEST_PNG as RequestInit["body"], "image/png")).json()) as { url: string }).url;
    const story = await makeStory(teller.fid, { text: "A story", image: upload }, teller.membership.networkKey);
    within(await cost(await send(teller, story.bytes)), { read: 75, written: 30 }, "a story with a picture");
    for (let index = 0; index < 11; index++) await members[index]!.story({ text: `Story ${index}` });
    within(await cost(await api(watcher, "GET", "/stories")), { read: 130, written: 8 }, "the stories");
    within(await cost(await api(watcher, "GET", "/stories")), { read: 25, written: 0 }, "the stories again, from the cache");
    within(await cost(await api(watcher, "POST", `/stories/${story.hash}/seen`)), { read: 10, written: 5 }, "watching a story");
    within(await cost(await send(watcher, (await makeLike(watcher.fid, { fid: teller.fid, hash: story.hash }, watcher.membership.networkKey)).bytes)),
      { read: 30, written: 12 }, "liking a story");
    within(await cost(await api(teller, "GET", `/stories/${story.hash}/views`)), { read: 20, written: 0, trips: 2, waits: 2 }, "who watched a story");
    within(await cost(await api(teller, "GET", "/activity?likes=1&stories=1")), { read: 120, written: 4 }, "activity with likes on stories");
    const now = Math.floor(Date.now() / 1000);
    const day = 24 * 60 * 60;
    // A day and an hour on, so the stories have ended, but never past tomorrow (UTC): from 23:00 a plain
    // 25 hours crosses two midnights, so the job would also delete today's counts (oldCounts), 23 rows over.
    const at = Math.min(now + day + 60 * 60, (Math.floor(now / day) + 2) * day - 1);
    // 90: it also deletes the lobby test's 22 lines, an hour past theirs, and their presence.
    within(await cost(await network.fetch(`/__test/hourly?at=${at}`, { method: "POST" })), { read: 600, written: 90 },
      "the hourly job, ending 12 stories, a day ahead");
  });

  // A member with a post of their own sent to feedback
  // has a feed built for them alone, and everyone else's check for one is a probe that finds nothing.
  test("feeds, for a member with a post sent to feedback", async () => {
    const [plain, author] = [members[8]!, members[9]!];
    await owner.updateSettings({ feedback: true });
    await author.post({ text: "@feedback The feed jumps." });
    // Each a first read since the post, so neither is answered from a cache of its own.
    const feed = { plain: await cost(await api(plain, "GET", "/feed")), author: await cost(await api(author, "GET", "/feed")) };
    const threads = { plain: await cost(await api(plain, "GET", "/feed?threads=2")), author: await cost(await api(author, "GET", "/feed?threads=2")) };
    within(feed.plain, { read: 180, written: 8 }, "the feed, with someone else's post to feedback left out");
    within(feed.author, { read: 190, written: 8 }, "the feed, with the member's own post to feedback in it");
    within(threads.plain, { read: 600, written: 6, trips: 5, waits: 4 }, "the feed with `threads=2`, with one left out");
    within(threads.author, { read: 610, written: 6, trips: 5, waits: 4 }, "the feed with `threads=2`, with the member's own in it");
    // The feed with replies also leaves out what's under one: the posts sent to feedback, read once as a list.
    within(await cost(await api(plain, "GET", "/feed?replies=1")), { read: 230, written: 6 }, "the feed with replies, with one left out");
    await owner.updateSettings({ feedback: false });
  });
});

/**
 * Statements allowed to read a whole table, each with why. Anything else that scans a table fails.
 * Matched against the statement with its whitespace collapsed.
 */
const ALLOWED_SCANS: { table: string; statement: RegExp; why: string }[] = [
  { table: "settings", statement: /^SELECT key, value FROM settings$/, why: "a handful of rows" },
  { table: "members", statement: /^SELECT \* FROM members ORDER BY joined, fid$/, why: "GET /members lists every member by design" },
  { table: "members", statement: /^SELECT fid, username FROM members$/, why: "every name, for mentions; one row a member" },
  { table: "admin_log", statement: /^SELECT id, time, admin, action, detail FROM admin_log ORDER BY id DESC LIMIT/, why: "newest first, stopped by LIMIT" },
  { table: "p", statement: /^SELECT p\.hash, .* FROM posts p WHERE \(p\.parent_fid IS NULL OR .* ORDER BY p\.time DESC, p\.hash DESC LIMIT 51$/,
    why: "the feed with replies: posts_newest in order, stopped by LIMIT" },
  { table: "p", statement: /^SELECT p\.hash, .* FROM posts p INDEXED BY posts_by_active WHERE p\.parent IS NULL .* ORDER BY p\.active DESC, p\.hash DESC LIMIT 51$/,
    why: "the feed one conversation an item: posts_by_active in order, stopped by LIMIT" },
  { table: "h", statement: /\(SELECT h\.hash FROM posts h INDEXED BY posts_to_feedback WHERE h\.to_feedback = 1 AND h\.fid != \?1\)/,
    why: "the feed with replies: posts_to_feedback holds only the posts sent to feedback, read once as a list" },
  { table: "posts", statement: /^DELETE FROM posts WHERE deleted IS NOT NULL AND reply_count = 0$/,
    why: "posts_empty_placeholders, empty except in the middle of a delete" },
  { table: "used_signatures", statement: /^DELETE FROM used_signatures WHERE expires/, why: "hourly; only five minutes of sign-ins" },
  { table: "admin_links", statement: /^DELETE FROM admin_links WHERE expires/, why: "hourly; a few at most" },
  { table: "admin_sessions", statement: /^DELETE FROM admin_sessions WHERE expires/, why: "hourly; a few at most" },
  { table: "daily_counts", statement: /^DELETE FROM daily_counts WHERE day/, why: "hourly; 30 days of reads, which an index on day would walk too" },
  { table: "removed", statement: /^DELETE FROM removed WHERE removed/, why: "hourly; two days of deletes" },
  { table: "lobby_alerts", statement: /^DELETE FROM lobby_alerts WHERE sent/, why: "hourly; a row a member told of the Lobby in the last hour or so" },
  { table: "chat_keys", statement: /^DELETE FROM chat_keys WHERE NOT EXISTS/, why: "hourly; a row a device, ten a member at most" },
  { table: "posts", statement: /^SELECT 1 FROM posts WHERE story = 1 AND deleted IS NULL LIMIT 1$/,
    why: "hourly; posts_live_stories, stopped at its first entry" },
];

describe("every statement's query plan", () => {
  test("reads a whole table only where it's allowed", () => {
    assert.ok(statements.size > 30, `only ${statements.size} statements were seen`);
    const db = new DatabaseSync(":memory:");
    for (const sql of [...SCHEMA, ...MIGRATIONS.flat()]) db.exec(sql);
    const unexpected: string[] = [];
    const used = new Set<(typeof ALLOWED_SCANS)[number]>();
    // And every statement in a trigger, with the row it was fired for as parameters.
    const triggers = db.prepare("SELECT sql FROM sqlite_master WHERE type = 'trigger'").all() as { sql: string }[];
    const bodies = triggers.flatMap(({ sql }) => /\bBEGIN\b([\s\S]*)\bEND$/.exec(sql.trim())![1]!.split(";"))
      .map((body) => body.trim().replace(/\b(NEW|OLD)\.\w+/g, "?")).filter(Boolean);
    assert.ok(bodies.length > 20, `only ${bodies.length} trigger statements were seen`);
    for (const sql of [...statements, ...bodies]) {
      const plan = (db.prepare(`EXPLAIN QUERY PLAN ${sql}`).all() as { detail: string }[]).map((row) => row.detail);
      const flat = sql.replace(/\s+/g, " ").trim();
      const index = /INDEXED BY (member_posts|member_replies)/.exec(flat)?.[1];
      if (index) {
        assert.ok(plan.some(step => step.includes(`SEARCH p USING INDEX ${index}`)), plan.join("\n"));
        assert.ok(!plan.some(step => step.includes("TEMP B-TREE FOR ORDER BY")), plan.join("\n"));
      }
      for (const step of plan) {
        const table = /^SCAN (\w+)/.exec(step)?.[1];
        // json_each, a CTE, a subquery's own rows, or a constant row aren't a table.
        // gone is the muted-branch CTE in posts.ts, and g its recursive step.
        if (!table || ["json_each", "CONSTANT", "j", "e", "gone", "g", "ancestors"].includes(table) || step.includes("VIRTUAL TABLE")) continue;
        const allowed = ALLOWED_SCANS.find((entry) => entry.table === table && entry.statement.test(flat));
        if (allowed) used.add(allowed);
        else unexpected.push(`${step}\n    ${flat}`);
      }
    }
    assert.deepEqual(unexpected, [], `Full scans not on the list:\n${unexpected.join("\n")}`);
    // The list stays short: a scan that no longer happens comes off it.
    const stale = ALLOWED_SCANS.filter((entry) => !used.has(entry)).map((entry) => `${entry.table}: ${entry.statement}`);
    assert.deepEqual(stale, [], "Allowed scans that no longer happen");
  });
});
