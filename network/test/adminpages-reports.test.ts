import assert from "node:assert/strict";
import { before, describe, test } from "node:test";
import { alice, bob, carol, erin, useCabin } from "./fixtures.ts";

/**
 * Reports on the admin pages' Members tab: "Needs you" lists the ones nobody has answered, each with Keep post,
 * Delete post and Remove, and isn't there when nothing waits. Feedback and errors from the apps never show.
 * Against the real Worker on a local D1, with a network of this file's own.
 */

const fixture = useCabin({ DIAGNOSTICS: "on" });
const { as } = fixture;

describe("reports, on Members", () => {
  let cookie = "";
  let csrf = "";

  async function page(path: string) {
    const response = await fixture.network.fetch(path, { headers: { cookie }, redirect: "manual" });
    const html = await response.text();
    csrf = /name="csrf" value="([^"]+)"/.exec(html)?.[1] ?? csrf;
    return html;
  }

  async function submit(path: string) {
    const response = await fixture.network.fetch(path, {
      method: "POST",
      redirect: "manual",
      headers: { cookie, "content-type": "application/x-www-form-urlencoded", origin: `http://${fixture.network.host}` },
      body: new URLSearchParams({ csrf }).toString(),
    });
    return response.headers.get("location") ?? "";
  }

  const listed = (html: string) => [...html.matchAll(/<div class="item" id="r(\d+)">/g)].map((match) => Number(match[1]));
  const idOf = async (note: string) => (await as(alice).reports()).find((each) => each.note === note)!.id;

  before(async () => {
    const link = new URL(await as(alice).adminLink());
    cookie = ((await fixture.network.fetch(link.pathname + link.search, { redirect: "manual" })).headers.get("set-cookie") ?? "").split(";")[0]!;
  });

  test("nothing waits: no section and no count, whatever feedback and errors there are", async () => {
    await as(alice).updateSettings({ feedback: true });
    await as(erin).post({ text: "@feedback The feed jumps after a thread" });
    await as(bob).reportError({ message: "Couldn’t load the feed.", request: "GET /feed", status: 503 });
    for (const path of ["/admin/members", "/admin/settings"]) {
      const html = await page(path);
      assert.doesNotMatch(html, /Needs you|class="count"|The feed jumps|load the feed/, path);
    }
  });

  test("a report shows who wrote it, who reported it and why, with a count on the tab", async () => {
    const post = await as(bob).post({ text: "Selling tickets </p><script>alert(1)</script>" });
    await as(carol).report(post, "Spam, the third time today");
    const id = await idOf("Spam, the third time today");
    const html = await page("/admin/members");
    assert.deepEqual(listed(html), [id]);
    assert.match(html, /<a class="b" href="\/admin\/members" aria-current="page">Members<span class="count">1<\/span><\/a>/);
    assert.match(html, /@carol reported @bob · <time/);
    assert.match(html, /“Spam, the third time today”/);
    assert.ok(!html.includes("<script>alert(1)"), "a member's words stay words");
    for (const action of [`/admin/reports/${id}/resolve`, `/admin/posts/${post}/delete`, `/admin/members/${bob.fid}/remove`]) assert.ok(html.includes(`action="${action}"`), action);
    assert.match(await page("/admin/settings"), /<span class="count">1<\/span>/, "and on the other tab");

    // Keep post, then Undo from the notice.
    assert.equal(await submit(`/admin/reports/${id}/resolve`), `/admin/members?message=kept&report=${id}`);
    const kept = await page(`/admin/members?message=kept&report=${id}`);
    assert.deepEqual(listed(kept), []);
    assert.match(kept, new RegExp(`role="status"><span>Done\\.</span><form method="post" action="/admin/reports/${id}/reopen">`));
    assert.doesNotMatch(await page('/admin/members?message=kept&report=1"><b>'), /reopen/, "only a number makes an Undo");
    assert.equal(await submit(`/admin/reports/${id}/reopen`), "/admin/members?message=reopened");
    assert.deepEqual(listed(await page("/admin/members")), [id]);
    assert.equal(await submit(`/admin/reports/${id}/reopen`), "/admin/members?error=no-report", "already waiting");
    assert.ok((await as(bob).thread(post)).post, "the post isn't touched");
  });

  test("Delete post takes the post and answers every report of it", async () => {
    const [post] = (await as(alice).reports()).map((each) => each.post);
    await as(erin).report(post!, "Again");
    assert.equal(listed(await page("/admin/members")).length, 2);
    assert.equal(await submit(`/admin/posts/${post}/delete`), "/admin/members?message=post-deleted");
    assert.deepEqual(listed(await page("/admin/members")), []);
    assert.ok((await as(alice).reports()).every((each) => each.resolved !== null));
  });

  test("a post its author deleted has only Done", async () => {
    const post = await as(bob).post({ text: "Never mind" });
    await as(carol).report(post, "Rude");
    await as(bob).remove(post);
    const html = await page("/admin/members");
    assert.match(html, /<p>The post is gone\.<\/p>/);
    assert.doesNotMatch(html, /Never mind|Keep post|\/admin\/posts\//);
    assert.equal(await submit(`/admin/reports/${await idOf("Rude")}/resolve`), `/admin/members?message=kept&report=${await idOf("Rude")}`);
  });

  test("Remove takes the author and answers every report of them; the admin's own posts have no Remove", async () => {
    const mine = await as(alice).post({ text: "House rules" });
    await as(carol).report(mine, "Bossy");
    const before = await page("/admin/members");
    assert.doesNotMatch(before.slice(before.indexOf('id="reports"'), before.indexOf('id="members"')), /\/remove"/);
    for (const text of ["One", "Two"]) await as(carol).report(await as(bob).post({ text }), text);
    assert.equal(listed(await page("/admin/members")).length, 3);
    assert.equal(await submit(`/admin/members/${bob.fid}/remove`), "/admin/members?message=removed");
    const html = await page("/admin/members");
    assert.deepEqual(listed(html), [await idOf("Bossy")]);
    assert.match(html, /<h2>Blocked <span class="n">1<\/span><\/h2>[\s\S]*@bob/);
    assert.equal(await submit(`/admin/blocks/${bob.fid}/unblock`), "/admin/members?message=unblocked");
    assert.doesNotMatch(await page("/admin/members"), /<h2>Blocked/);
  });
});
