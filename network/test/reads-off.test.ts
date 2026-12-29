import assert from "node:assert/strict";
import { test } from "node:test";
import { bob, carol, rejects, useCabin } from "./fixtures.ts";

/**
 * DAILY_READS=off, for a network on Workers Paid: a member past the day's reads still reads, and changes
 * still count. Reads are counted all the same, and `daily_counts` keeps them 30 days. cost.test.ts has
 * the limit on. COST_HEADERS for the hook that spends a member's day, and for what a read cost.
 */

const fixture = useCabin({ COST_HEADERS: "1", DAILY_READS: "off" });
const { as } = fixture;

const spend = (kind: string) => fixture.network.fetch(`/__test/daily?fid=${bob.fid}&kind=${kind}&left=0`, { method: "POST" });

test("past the day's reads, a member still reads; past its changes, still refused", async () => {
  assert.equal((await spend("reads")).status, 204);
  assert.ok(Array.isArray((await as(bob).feed()).posts), "the feed still answers");
  assert.ok(await as(bob).post({ text: "Changes still count" }));
  assert.equal((await spend("writes")).status, 204);
  await rejects(as(bob).post({ text: "One too many" }), 429, /lot of changes/);
});

/** What each member read, by their number: rows of the database, and how many reads. */
async function usage() {
  const rows = await fixture.network.sql<{ fid: number; kind: string; n: number }>("SELECT fid, kind, SUM(count) AS n FROM daily_counts WHERE kind IN ('reads', 'read_requests') GROUP BY fid, kind");
  return (fid: number, kind: "reads" | "read_requests") => rows.find((row) => row.fid === fid && row.kind === kind)?.n;
}

test("reads are still counted", async () => {
  for (let index = 0; index < 70; index++) await as(carol).post({ text: `Post ${index}` });
  // A new cursor misses the cache, and a full page of conversations takes more than FREE_READ rows, so it
  // counts: about two a post since a page's posts are read once (posts.ts, threadedFeed).
  const cursor = Buffer.from(`${Math.floor(Date.now() / 1000) + 3600}:0x${"f".repeat(40)}`).toString("base64url");
  const read = await fixture.network.fetch(`/api/v1/feed?threads=1&cursor=${cursor}`, { headers: { authorization: `Bearer ${as(carol).membership.token}` } });
  assert.equal(read.status, 200);
  const counted = await usage();
  assert.equal(counted(bob.fid, "reads"), 1_000_000, "bob's day, which the first test spent");
  assert.equal(counted(carol.fid, "read_requests"), 1);
  assert.ok(counted(carol.fid, "reads")! > 100, `carol's one read, of ${counted(carol.fid, "reads")} rows`);
});

test("reads are kept 30 days, and other counts one", async () => {
  const hourly = (days: number) => fixture.network.fetch(`/__test/hourly?at=${Math.floor(Date.now() / 1000) + days * 86400}`, { method: "POST" });
  assert.equal((await hourly(2)).status, 204);
  assert.equal((await usage())(bob.fid, "reads"), 1_000_000, "two days on, the reads are still there");
  await as(bob).signIn();
  assert.ok(await as(bob).post({ text: "A new day of changes" }), "and the day's changes are forgotten");
  assert.equal((await hourly(32)).status, 204);
  assert.equal((await usage())(bob.fid, "reads"), undefined);
});
