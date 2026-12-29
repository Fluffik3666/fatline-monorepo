import assert from "node:assert/strict";
import { before, describe, test } from "node:test";
import { alice, bob, carol, rejects, useCabin } from "./fixtures.ts";

/**
 * The admin pages' Settings for Stories and the Lobby: the admin turns each on or off there, which GET /network
 * and their routes follow.
 */

const fixture = useCabin();
const { as } = fixture;

describe("Settings, with Stories and the Lobby allowed", () => {
  let cookie = "";
  let csrf = "";

  async function page(path: string) {
    const response = await fixture.network.fetch(path, { headers: { cookie }, redirect: "manual" });
    const html = await response.text();
    csrf = /name="csrf" value="([^"]+)"/.exec(html)?.[1] ?? csrf;
    return html;
  }

  async function save(fields: Record<string, string | string[]>) {
    const response = await fixture.network.fetch("/admin/settings", {
      method: "POST",
      redirect: "manual",
      headers: { cookie, "content-type": "application/x-www-form-urlencoded", origin: `http://${fixture.network.host}` },
      body: new URLSearchParams(Object.entries({ csrf, name: "Cabin", retention: "forever", ...fields }).flatMap(([name, value]) => [value].flat().map((each): [string, string] => [name, each]))).toString(),
    });
    return response.headers.get("location");
  }

  /** A switch as the page draws it, with the hidden "off" an unchecked one sends. */
  const switched = (name: string, on: boolean) =>
    new RegExp(`<input type="hidden" name="${name}" value="off" form="network"><input type="checkbox" class="sw" role="switch" id="${name}" name="${name}" value="on"${on ? " checked" : ""} form="network">`);

  before(async () => {
    const link = new URL(await as(alice).adminLink());
    cookie = ((await fixture.network.fetch(link.pathname + link.search, { redirect: "manual" })).headers.get("set-cookie") ?? "").split(";")[0]!;
  });

  test("Stories and the Lobby are on until the admin turns one off here, which GET /network and their routes follow", async () => {
    let network = await as(bob).network();
    assert.deepEqual([network.stories, network.lobby], [true, true]);
    let html = await page("/admin/settings");
    for (const feature of ["stories", "lobby"]) assert.match(html, switched(feature, true));
    assert.doesNotMatch(html, /Off in this deploy’s settings/);
    const before = await as(carol).story({ text: "Before" });

    // Stories off: GET /network stops saying so, and their routes answer 404.
    assert.equal(await save({ stories: "off" }), "/admin/settings?message=saved");
    network = await as(bob).network();
    assert.deepEqual([network.stories, network.lobby], [undefined, true]);
    await rejects(as(bob).stories(), 404);
    await rejects(as(carol).story({ text: "While off" }), 400, /Unexpected field/);
    // A story still live from before takes no more hearts or replies.
    await rejects(as(bob).like({ fid: carol.fid, hash: before }), 400, /Stories are off/);
    await rejects(as(bob).post({ text: "Nice", embeds: [{ post: { fid: carol.fid, hash: before } }] }), 400, /Stories are off/);
    await as(bob).lobby(); // The Lobby is still open.
    html = await page("/admin/settings");
    assert.match(html, switched("stories", false));
    assert.deepEqual([(await as(alice).settings()).stories, (await as(alice).settings()).lobby], [false, true]);

    // The Lobby off too, from the JSON route the same way.
    assert.equal((await as(alice).updateSettings({ lobby: false })).lobby, false);
    network = await as(bob).network();
    assert.deepEqual([network.lobby, network.lobbyAlerts, network.lobbyLive], [undefined, undefined, undefined]);
    await rejects(as(bob).lobby(), 404);
    await rejects(as(bob).say("Hello"), 404);
    await rejects(as(bob).typing(), 404);
    assert.match(await page("/admin/settings"), switched("lobby", false));

    // A form without them, as one from before, leaves both as they are.
    assert.equal(await save({}), "/admin/settings?message=saved");
    assert.deepEqual([(await as(bob).network()).stories, (await as(bob).network()).lobby], [undefined, undefined]);

    // Back on, as a browser sends a checked switch: its hidden "off", then "on".
    assert.equal(await save({ stories: ["off", "on"], lobby: ["off", "on"] }), "/admin/settings?message=saved");
    network = await as(bob).network();
    assert.deepEqual([network.stories, network.lobby], [true, true]);
    assert.ok((await as(bob).stories()).people.length >= 1, "the story from before is still live");
    await as(bob).say("Back");
  });
});
