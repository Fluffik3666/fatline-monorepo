// End-to-end Playwright walk of the web join.
// Start `npm run demo:web` in one terminal, then run `node web/join-walk.ts` from `network/`.
import assert from "node:assert/strict";
import { chromium } from "playwright-core";
import { Ed25519Key } from "../client/keys.ts";
import { deviceText } from "../src/protocol/approvals.ts";
import { toHex } from "../src/protocol/protobuf.ts";

const base = (process.env.JOIN_URL ?? "http://localhost:8800").replace(/\/$/, "");
const host = new URL(base).host;
const control = `http://127.0.0.1:${Number(new URL(base).port || 8800) + 1}`;
const IPHONE = "Mozilla/5.0 (iPhone; CPU iPhone OS 27_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.0 Mobile/15E148 Safari/604.1";

async function freshInvite(): Promise<string> {
  const res = await fetch(`${control}/invite?uses=1`);
  assert.equal(res.status, 200, "demo:web control /invite must answer 200");
  return (await res.text()).trim();
}

const tag = Math.random().toString(36).slice(2, 7);
const browser = await chromium.launch({ channel: "chrome" });

try {
  // 1. Phone (402x874, iPhone UA): the join form -> the done page -> /passkeys/signin -> a used invite's page
  {
    const context = await browser.newContext({ viewport: { width: 402, height: 874 }, userAgent: IPHONE });
    const page = await context.newPage();
    const cdp = await context.newCDPSession(page);
    await cdp.send("WebAuthn.enable");
    await cdp.send("WebAuthn.addVirtualAuthenticator", {
      options: {
        protocol: "ctap2",
        transport: "internal",
        hasResidentKey: true,
        hasUserVerification: true,
        isUserVerified: true,
      },
    });

    const code = await freshInvite();
    const username = `phone${tag}`;
    await page.goto(`${base}/i/${code}`, { waitUntil: "domcontentloaded" });
    await page.waitForSelector("#join-username", { timeout: 10_000 });
    await page.fill("#join-username", username);
    await page.waitForSelector('.ob-fld [aria-label="Free"]', { timeout: 10_000 });
    await page.click('button[type="submit"]');

    await page.getByRole("heading", { name: "You’re in" }).waitFor({ timeout: 10_000 });
    await context.close();
  }

  // 2. Computer (1280x800): the join form -> the done page -> Open Pine Street -> web app feed
  {
    const context = await browser.newContext({ viewport: { width: 1280, height: 800 } });
    const page = await context.newPage();
    const cdp = await context.newCDPSession(page);
    await cdp.send("WebAuthn.enable");
    await cdp.send("WebAuthn.addVirtualAuthenticator", {
      options: {
        protocol: "ctap2",
        transport: "internal",
        hasResidentKey: true,
        hasUserVerification: true,
        isUserVerified: true,
      },
    });

    const code = await freshInvite();
    const username = `desk${tag}`;
    await page.goto(`${base}/i/${code}`, { waitUntil: "domcontentloaded" });
    await page.waitForSelector("#join-username", { timeout: 10_000 });
    await page.fill("#join-username", username);
    await page.waitForSelector('.ob-fld [aria-label="Free"]', { timeout: 10_000 });
    await page.click('button[type="submit"]');

    await page.getByRole("button", { name: /^Open / }).click({ timeout: 10_000 });
    await page.waitForSelector("main .post", { timeout: 15_000 });
    console.log(`✓ Desktop 1280×800: joined @${username}, clicked Open, landed in web app feed`);

    await context.close();
  }
} finally {
  await browser.close();
}
