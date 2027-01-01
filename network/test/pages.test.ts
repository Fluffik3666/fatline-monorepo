import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { describe, test } from "node:test";
import { OPEN_SCRIPT } from "../src/server/links.ts";
import { useCabin } from "./fixtures.ts";

/** Pages outside the API, and old builds. Against the real Worker on a local D1, with a network of this file's own. */

const fixture = useCabin({ IPHONE_DOWNLOAD_URL: "https://testflight.apple.com/join/example" });

describe("older iPhone builds, and the older Mac app", () => {
  const ask = (path: string, headers: Record<string, string>, method = "GET") =>
    fixture.network.fetch(`/api/v1${path}`, { method, headers: { ...headers, ...(method === "POST" ? { "content-type": "application/json" } : {}) }, body: method === "POST" ? "{}" : undefined });

  test("are asked to update on every network", async () => {
    const old = await ask("/network", { "fatline-app": "iphone/0.4.0", "fatline-features": "feedback-replies" });
    assert.equal(old.status, 426);
    const { message, code } = (await old.json()) as { message: string; code: string };
    assert.deepEqual([message, code], ["Update Fatline to keep using Cabin.", "update-required"]);
    assert.equal((await ask("/", { "fatline-app": "iphone/0.4.0" })).status, 426);
    assert.equal((await ask("/join", { "fatline-app": "iphone/0.4.0" }, "POST")).status, 426);
    const mac = await ask("/network", { "fatline-app": "mac/0.4.1" });
    assert.equal(mac.status, 426);
    assert.match(((await mac.json()) as { message: string }).message, /^This Fatline for Mac has ended\. Use Cabin on the web at /);
    // A Mac build from before the `Fatline-App` header only says Fatline in its user agent.
    assert.equal((await ask("/", { "user-agent": "Fatline/6 CFNetwork/3826.400.110 Darwin/27.0.0" })).status, 426);
    assert.equal((await ask("/", { "user-agent": "Fatline/6 CFNetwork/3826.400.110 Darwin/27.0.0", "fatline-app": "iphone/0.1.1", "fatline-features": "left-farcaster" })).status, 200);
  });

  test("and nobody else: builds that say `left-farcaster`, the web app and scripts", async () => {
    assert.equal((await ask("/", { "fatline-app": "iphone/0.4.0", "fatline-features": "feedback-replies, left-farcaster" })).status, 200);
    assert.equal((await ask("/", { "fatline-app": "mac/1.0", "fatline-features": "feedback-replies,left-farcaster,lobby-6h,lobby-24h" })).status, 200);
    assert.equal((await ask("/", {})).status, 200);
  });
});

describe("links that open the app", () => {
  test("tries the app once as it loads, with a script its CSP allows by hash", async () => {
    const scriptOf = async (key: string) => {
      const response = await fixture.network.fetch(`/w/${key}`);
      const scripts = [...(await response.text()).matchAll(/<script>([\s\S]*?)<\/script>/g)].map((found) => found[1]!);
      assert.equal(scripts.length, 1);
      return { script: scripts[0]!, csp: response.headers.get("content-security-policy") ?? "" };
    };
    const { script, csp } = await scriptOf("0x" + "ab".repeat(32));
    assert.equal(script, OPEN_SCRIPT);
    // The hash of the text as the browser reads it, between the tags.
    const hash = createHash("sha256").update(script).digest("base64");
    assert.equal(csp, `default-src 'none'; style-src 'unsafe-inline'; script-src 'sha256-${hash}'; frame-ancestors 'none'`);
    // Nothing from the address is in the script, so one hash covers every link's page.
    assert.deepEqual(await scriptOf("0x" + "cd".repeat(32)), { script, csp });
  });

  test("Apple's association file is missing without APPLE_APP_ID", async () => {
    const response = await fixture.network.fetch("/.well-known/apple-app-site-association", { redirect: "manual" });
    assert.equal(response.status, 404);
  });
});
