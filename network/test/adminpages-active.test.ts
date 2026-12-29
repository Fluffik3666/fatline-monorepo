import assert from "node:assert/strict";
import { test } from "node:test";
import { newPerson } from "../client/local.ts";
import { alice, bob, carol, erin, useCabin } from "./fixtures.ts";

/**
 * The admin's Members page: one list, who was active latest first, each with when, folded once it's long.
 * A file of its own, since it moves the network's clock two months on.
 */

const fixture = useCabin();
const { as, joined } = fixture;

async function members() {
  const link = new URL(await as(alice).adminLink());
  const login = await fixture.network.fetch(link.pathname + link.search, { redirect: "manual" });
  const cookie = (login.headers.get("set-cookie") ?? "").split(";")[0]!;
  const html = await (await fixture.network.fetch("/admin/members", { headers: { cookie } })).text();
  const rows = [...html.matchAll(/<details class="manage" id="m\d+">[\s\S]*?<strong>([^<]+)<\/strong>[\s\S]*?<span class="meta">([\s\S]*?)<\/span>/g)];
  return { html, names: rows.map((row) => row[1]!), line: (username: string) => rows.find((row) => row[1] === `@${username}`)?.[2]?.replace(/<[^>]+>/g, "") };
}

test("the latest active first, with when, and No passkey only for who has none", async () => {
  await fixture.network.advanceClock(60); // Everyone here joined moments ago: a post now is later than that.
  const erins = await as(erin).post({ text: "Back in the spring" });
  await as(bob).like({ fid: erin.fid, hash: erins });
  await fixture.network.sql(`DELETE FROM passkeys WHERE fid = ${erin.fid}`);
  const now = await members();
  assert.equal(now.line(erin.username), "Active just now · No passkey");
  assert.equal(now.line(bob.username), "Active just now", "a like counts, and a passkey, which every account opens with, goes without saying");
  assert.match(now.line(carol.username)!, /^Joined .*, not active yet$/);
  assert.match(now.line(alice.username)!, /^Admin · Joined /);

  await fixture.network.advanceClock(61 * 86400);
  for (const person of [alice, bob]) await as(person).signIn();
  await as(bob).post({ text: "Still here" });
  const later = await members();
  assert.equal(later.names[0], "@bob");
  assert.ok(later.names.indexOf("@erin") < later.names.indexOf("@carol"), "61 days ago, then never");
  assert.match(later.line(erin.username)!, /^Active 61 days ago/);
});

test("on a network that keeps posts 30 days, it says no more than that", async () => {
  await as(alice).updateSettings({ retention: "30 days" });
  assert.match((await members()).line(carol.username)!, /^Not active in 30 days/);
});

test("a long list shows the first 8, and the rest under Show all", async () => {
  assert.doesNotMatch((await members()).html, /Show all/);
  const code = (await as(alice).createInvite({ uses: null })).code;
  for (let index = 0; index < 9; index++) await joined(newPerson(`guest${index}`), code);
  const { html, names } = await members();
  assert.equal(names.length, 13);
  assert.equal(html.slice(0, html.indexOf(">Show all 13</summary>")).match(/<details class="manage"/g)?.length, 8);
});
