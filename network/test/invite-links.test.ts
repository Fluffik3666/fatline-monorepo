import assert from "node:assert/strict";
import { describe, test } from "node:test";
import { newPerson } from "../client/local.ts";
import { alice, bob, rejects, useCabin } from "./fixtures.ts";

/**
 * Invites: made with a name only the admin sees, who used one, and what a dead one says. The page at
 * `/i/<code>` is the web app's (web-app.test.ts).
 */

const fixture = useCabin();
const { as } = fixture;

const jordan = newPerson("jordan");
const IPHONE = "Mozilla/5.0 (iPhone; CPU iPhone OS 27_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.0 Mobile/15E148 Safari/604.1";

const page = async (code: string, agent = IPHONE) => {
  const response = await fixture.network.fetch(`/i/${code}`, { headers: { "user-agent": agent } });
  return { response, html: await response.text() };
};
const invite = async (code: string) => (await as(alice).invites()).find((row) => row.code === code)!;

describe("making an invite", () => {
  test("never for one account: an invite is for whoever has it, and `for` is ignored", async () => {
    const response = await fixture.network.fetch("/api/v1/admin/invites", {
      method: "POST", headers: { "content-type": "application/json", authorization: `Bearer ${as(alice).membership.token}` }, body: JSON.stringify({ for: "@sam" }),
    });
    assert.equal(response.status, 201);
    const made = (await response.json()) as Record<string, unknown>;
    assert.deepEqual([made.note, "forUsername" in made], [null, false]);
    const { html } = await page(made.code as string);
    assert.doesNotMatch(html, /@sam/);
  });

  test("for a name, which only the admin sees, and anyone can use", async () => {
    const made = await as(alice).createInvite({ note: "  Jordan  " });
    assert.equal(made.note, "Jordan");
    assert.ok(!("forFid" in made), "nothing locks it to an account");
    await rejects(as(alice).createInvite({ note: "x".repeat(41) }), 400, /at most 40/);
  });

  test("only by the admin", async () => {
    await rejects(as(bob).createInvite({ note: "A friend" }), 403);
  });
});

describe("the web join's fonts", () => {
  test("are served beside invite links", async () => {
    const font = await fixture.network.fetch("/i/fonts/Inter-SemiBold.woff2");
    assert.equal(font.status, 200);
    assert.equal(font.headers.get("content-type"), "font/woff2");
    assert.equal((await fixture.network.fetch("/i/fonts/nothing.woff2")).status, 404);
  });

});

describe("who used an invite", () => {
  test("a name-only invite lets anyone in, and says who used it", async () => {
    const made = await as(alice).createInvite({ note: "Jordan" });
    assert.equal(await fixture.joined(jordan, made.code), "approved");
    const used = await invite(made.code);
    assert.deepEqual([used.used, used.usesLeft, used.usedBy, used.usedByUsername], [1, 0, jordan.fid, "jordan"]);

    const answer = await fixture.network.fetch(`/api/v1/invites/${made.code}`);
    assert.deepEqual([answer.status, ((await answer.json()) as { code: string }).code], [404, "invite-used"]);
  });
});

describe("a dead code", () => {
  const why = async (code: string) => {
    const answer = await fixture.network.fetch(`/api/v1/invites/${code}`);
    const body = (await answer.json()) as { code?: string; message: string };
    return [answer.status, body.code ?? null, body.message];
  };

  test("says why, and its link's page names nothing of the network", async () => {
    const revoked = await as(alice).createInvite({ uses: 25 });
    await as(alice).revokeInvite(revoked.code);
    const full = await as(alice).createInvite({ uses: 2, note: "Two friends" });
    for (const person of [newPerson("kim"), newPerson("lee")]) assert.equal(await fixture.joined(person, full.code), "approved");
    const once = await as(alice).createInvite();
    assert.equal(await fixture.joined(newPerson("max"), once.code), "approved");
    const expiring = await as(alice).createInvite({ uses: 25, expires: fixture.network.now() + 60 });
    await fixture.network.advanceClock(120);

    const cases: [string, (string | number | null)[]][] = [
      [revoked.code, [404, "not-found", "That invite code isn't valid."]],
      ["NOPE-NOPE-1", [404, "not-found", "That invite code isn't valid."]],
      [full.code, [404, "invite-full", "This invite is full."]],
      [once.code, [404, "invite-used", "This invite was already used."]],
      [expiring.code, [404, "invite-expired", "This invite expired."]],
    ];
    for (const [code, answer] of cases) {
      assert.deepEqual(await why(code), answer, code);
      const { html } = await page(code);
      assert.doesNotMatch(html, /Cabin|alice|Two friends|og:/, code);
    }
  });

  test("still opens the web join when it isn't shaped like a code", async () => {
    for (const code of ["%E0%A4", "a".repeat(129)]) assert.equal((await page(code)).response.status, 200, code);
  });

  test("loading a good link spends nothing", async () => {
    const made = await as(alice).createInvite({ note: "Sam" });
    const { html } = await page(made.code);
    assert.doesNotMatch(html, /Sam/, "the note is the admin's own");
    const after = await invite(made.code);
    assert.deepEqual([after.used, after.usesLeft], [0, 1]);
  });
});
