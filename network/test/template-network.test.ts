import assert from "node:assert/strict";
import { describe, test } from "node:test";
import { alice, useNetwork } from "./fixtures.ts";

/** What `./deploy.sh` makes for someone running their own network (network/SETUP.md), with nothing else set. */

const IPHONE = "Mozilla/5.0 (iPhone; CPU iPhone OS 27_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.0 Mobile/15E148 Safari/604.1";
const APP_SCRIPT = /<script type="module" crossorigin src="\/app\/index-[A-Za-z0-9_-]+\.js"><\/script>/;

const fixture = useNetwork();

describe("a new network", () => {
  test("serves the web join the iPhone app opens, at an invite's link and at /app-signin", async () => {
    for (const path of ["/i/some-code?in=app", "/i/some-code", "/app-signin"]) {
      const response = await fixture.network.fetch(path, { headers: { "user-agent": IPHONE }, redirect: "manual" });
      assert.equal(response.status, 200, path);
      assert.match(await response.text(), APP_SCRIPT, path);
    }
  });

  test("has Stories and the Lobby", async () => {
    const owner = await fixture.network.open(alice);
    await owner.signIn();
    const about = await owner.network();
    assert.equal(about.stories, true);
    assert.ok(about.lobby, "the Lobby is named");
    await owner.stories();
    await owner.lobby();
  });
});
