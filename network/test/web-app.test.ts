import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import { before, describe, test } from "node:test";
import { fileURLToPath } from "node:url";
import { ADMIN_CODE, newPerson, TEST_PNG } from "../client/local.ts";
import { alice, now, useCabin, useNetwork } from "./fixtures.ts";

/**
 * The web app as the Worker serves it (docs/NETWORK.md, Browsers): its pages on a computer, a pointer
 * to the iPhone app on a phone, and its files. Against the
 * real Worker with the app as `npm run build:web` leaves it, which `npm test` runs first.
 */

const MAC = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36";
const IPHONE = "Mozilla/5.0 (iPhone; CPU iPhone OS 27_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.0 Mobile/15E148 Safari/604.1";
const HASH = "0x" + "ab".repeat(20);

/** The app's content policy, spelled out here so a change to it is a change to this test. It opens no socket. */
const webCSP = "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' blob:; media-src 'self' blob:; font-src 'self'; " +
  "connect-src 'self' https://publish.x.com; worker-src 'self'; manifest-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'";

const fixture = useCabin();
const APP = "https://testflight.apple.com/join/example";
const namedSite = useCabin({ PUBLIC_WELCOME: "name", IPHONE_DOWNLOAD_URL: APP });
const publicSite = useCabin({ PUBLIC_WELCOME: "on" });
const get = (path: string, agent = MAC, network = fixture.network) => network.fetch(path, { headers: { "user-agent": agent }, redirect: "manual" });

before(() => {
  assert.ok(existsSync(fileURLToPath(new URL("../web/dist/index.html", import.meta.url))), "Build the web app first: npm run build:web");
});

test("only an opted-in network shows its name and picture before sign-in and serves the phone handoff", async () => {
  const plain = await (await get("/api/v1/")).json() as Record<string, unknown>;
  for (const field of ["name", "retention", "icon", "iconDark"]) assert.ok(!(field in plain));
  const named = await (await get("/api/v1/", MAC, namedSite.network)).json();
  assert.deepEqual(named, { ...plain, name: "Cabin" });
  assert.doesNotMatch(await (await get("/", IPHONE, namedSite.network)).text(), /src="\/app\//);
  const info = await (await get("/api/v1/", IPHONE, publicSite.network)).json() as Record<string, unknown>;
  assert.equal(info.name, "Cabin");
  assert.equal(info.icon, null);
  assert.equal(info.iconDark, null);
  assert.ok(info.retention);
  assert.match(await (await get("/", IPHONE, publicSite.network)).text(), /src="\/app\//);
});

describe("the web app, on a computer", () => {
  test("is one document at each of its addresses, which loads only its own files", async () => {
    for (const path of ["/", "/saved", "/search", `/saved/p/${HASH}`, `/search/p/${HASH}`, "/activity", `/activity/p/${HASH}`, "/members", "/members/1002", "/settings", "/settings/browsers", "/settings/passkeys", "/settings/profile", "/settings/sign-out", "/settings/leave", `/p/${HASH}`, "/i/some-code"]) {
      const response = await get(path);
      assert.equal(response.status, 200, path);
      assert.equal(response.headers.get("content-type"), "text/html; charset=utf-8", path);
      assert.equal(response.headers.get("content-security-policy"), webCSP, path);
      assert.equal(response.headers.get("cache-control"), "no-cache", path);
      assert.equal(response.headers.get("x-content-type-options"), "nosniff", path);
      assert.match(await response.text(), /<script type="module" crossorigin src="\/app\/index-[A-Za-z0-9_-]+\.js"><\/script>/, path);
    }
    assert.ok(!webCSP.includes("unsafe"), "nothing inline, nothing evaluated");
  });

  test("serves its files as never changing, and its service worker as always asked for", async () => {
    const page = await (await get("/")).text();
    const files = [...page.matchAll(/"(\/app\/[A-Za-z0-9._-]+)"/g)].map((match) => match[1]!);
    assert.ok(files.some((file) => file.endsWith(".js")) && files.some((file) => file.endsWith(".css")), page);
    for (const file of files) {
      const response = await get(file);
      assert.equal(response.status, 200, file);
      assert.equal(response.headers.get("cache-control"), "public, max-age=31536000, immutable", file);
      assert.match(response.headers.get("content-type") ?? "", file.endsWith(".js") ? /javascript/ : /css/, file);
      await response.arrayBuffer();
    }
    const worker = await get("/sw.js");
    assert.equal(worker.status, 200);
    assert.equal(worker.headers.get("cache-control"), "no-cache");
    assert.match(worker.headers.get("content-type") ?? "", /javascript/);
    await worker.arrayBuffer();
  });

  test("answers 404 to anything else, and to other methods", async () => {
    for (const path of ["/app/nope.js", "/app/../wrangler.jsonc", "/index.html", "/members/x", "/settings/other", "/nope"]) {
      assert.equal((await get(path)).status, 404, path);
    }
    assert.equal((await fixture.network.fetch("/", { method: "POST", headers: { "user-agent": MAC } })).status, 404);
  });
});

describe("the web app's address, on a phone", () => {
  test("points to the network's iPhone app, where it has one to offer", async () => {
    const response = await get("/", IPHONE, namedSite.network);
    assert.equal(response.status, 200);
    assert.match(response.headers.get("content-security-policy") ?? "", /^default-src 'none'; style-src 'unsafe-inline'; script-src 'sha256-/);
    const page = await response.text();
    assert.ok(page.includes(`href="fatline://open?network=${encodeURIComponent(namedSite.network.host)}"`), page);
    assert.ok(page.includes(`href="${APP}"`), page);
    assert.ok(!page.includes("/app/"));
    assert.match(await (await get(`/p/${HASH}`, IPHONE, namedSite.network)).text(), /Open in Fatline/);
  });

  test("says to use a computer where it has none, and never mentions an app", async () => {
    for (const path of ["/", `/p/${HASH}`, "/b"]) {
      const response = await get(path, IPHONE);
      assert.equal(response.status, 200, path);
      assert.equal(response.headers.get("content-security-policy"), "default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'", path);
      const page = await response.text();
      assert.match(page, /computer's browser/, path);
      assert.doesNotMatch(page, /fatline:\/\/|testflight|<script/, path);
    }
  });

  test("has a service worker that changes with the app's address, so a kept page is fetched again", async () => {
    const [without, withApp] = await Promise.all([fixture, namedSite].map(async (site) => (await get("/sw.js", MAC, site.network)).text()));
    assert.equal(withApp, `${without}\n// iphone-app: ${APP}\n`);
  });

  test("names the app in its own pages, on a computer and on an invite, only where there is one", async () => {
    for (const [site, app] of [[fixture, null], [namedSite, APP]] as const) {
      const { code } = await site.as(alice).createInvite();
      for (const [path, agent] of [["/", MAC], [`/i/${code}`, MAC], [`/i/${code}`, IPHONE], ["/welcome-back", IPHONE]] as const) {
        const page = await (await get(path, agent, site.network)).text();
        assert.equal(/<meta name="iphone-app" content="([^"]*)">.*<\/head>/s.exec(page)?.[1] ?? null, app, path);
      }
    }
  });

  test("serves the web join on invite links and /app-signin, and keeps post links as they were", async () => {
    assert.match(await (await get(`/p/${HASH}`, IPHONE)).text(), /This post is in a private Fatline network/);
    const invite = await get("/i/some-code", IPHONE);
    const mangled = await get("/i/some-code)%20");
    assert.equal(mangled.status, 200, "a mangled code gets the page, which says it doesn't work");
    assert.equal(invite.status, 200);
    assert.match(await invite.text(), /<script type="module" crossorigin src="\/app\/index-[A-Za-z0-9_-]+\.js"><\/script>/);
    const appSignIn = await get("/app-signin", IPHONE);
    assert.equal(appSignIn.status, 200);
    assert.match(await appSignIn.text(), /<script type="module" crossorigin src="\/app\/index-[A-Za-z0-9_-]+\.js"><\/script>/);
  });
});

describe("an invite's link, as a link preview sees it", () => {
  // Telegram's, which fetches the page to show it under the link.
  const TELEGRAM = "TelegramBot (like TwitterBot)";
  const tagsIn = (html: string) => html.match(/<meta property="og:[^>]*>/g) ?? [];
  const inHead = (html: string, tag: string) => html.indexOf(tag) >= 0 && html.indexOf(tag) < html.indexOf("</head>");
  const TITLE = `<meta property="og:title" content="You’re invited to join Cabin">`;
  const cardIn = (html: string) => { const url = new URL(/og:image" content="([^"]+)"/.exec(html)![1]!); return url.pathname + url.search; };
  const sizeOf = async (response: Response) => {
    const bytes = new DataView(await response.arrayBuffer());
    assert.equal(bytes.getUint32(0), 0x89504e47, "a PNG");
    return [bytes.getUint32(16), bytes.getUint32(20)];
  };
  /** The headers that say how the page is served, which a preview's tags change nothing of. */
  const served = (response: Response) =>
    ["status", "content-type", "content-security-policy", "cache-control", "referrer-policy", "cross-origin-opener-policy", "x-content-type-options"]
      .map((name) => (name === "status" ? String(response.status) : response.headers.get(name)));

  /** Signs in to the admin pages as alice, for what only they can change. */
  async function adminPages() {
    const link = new URL(await fixture.as(alice).adminLink());
    const cookie = (await fixture.network.fetch(link.pathname + link.search, { redirect: "manual" })).headers.get("set-cookie")!.split(";")[0]!;
    const csrf = /name="csrf" value="([^"]+)"/.exec(await (await fixture.network.fetch("/admin/settings", { headers: { cookie } })).text())![1]!;
    const post = (path: string, body: FormData) =>
      fixture.network.fetch(path, { method: "POST", redirect: "manual", headers: { cookie, origin: `http://${fixture.network.host}` }, body });
    return { csrf, post };
  }

  test("names the network for a live code, with its picture once it has one, and serves the page as ever", async () => {
    const made = await fixture.as(alice).createInvite({ uses: 25, expires: now() + 365 * 86400, note: "Telegram group" });
    const plain = await get("/i/some-code");
    const plainHTML = await plain.text();
    for (const agent of [TELEGRAM, MAC, IPHONE]) {
      const response = await get(`/i/${made.code}`, agent);
      assert.deepEqual(served(response), served(plain), agent);
      const html = await response.text();
      assert.deepEqual(tagsIn(html).slice(0, 1), [TITLE], agent);
      assert.match(cardIn(html), new RegExp(`^/i/${made.code}/card\\.png\\?v=\\w+$`));
      assert.ok(inHead(html, "og:title"), "in the head");
      assert.equal(html.replace(/<meta (?:property="og:|name="twitter:)[^>]*>\n/g, ""), plainHTML, "and nothing else changes");
    }
    assert.ok(!tagsIn(plainHTML).length);

    const before = cardIn(await (await get(`/i/${made.code}`, TELEGRAM)).text());
    const first = await get(before, TELEGRAM);
    assert.equal(first.status, 200);
    assert.deepEqual(await sizeOf(first), [1200, 630]);
    assert.equal((await fixture.as(alice).invites()).find((invite) => invite.code === made.code)?.usesLeft ?? 25, 25, "loading either spends nothing");

    const { csrf, post } = await adminPages();
    const icon = new FormData();
    icon.set("csrf", csrf);
    icon.set("icon", new File([TEST_PNG], "icon", { type: "image/png" }));
    assert.equal((await post("/admin/icon", icon)).headers.get("location"), "/admin/settings?message=picture-saved");
    const picture = (await fixture.as(alice).network()).icon!;
    assert.match(picture, new RegExp(`^http://${fixture.network.host}/icon\\?v=\\w+$`));
    const letter = cardIn(await (await get(`/i/${made.code}`, TELEGRAM)).text());
    assert.notEqual(letter, before, "a new picture's card has a new address");
    const drawn = await get(letter, TELEGRAM);
    assert.equal(drawn.headers.get("content-type"), "image/png");
    assert.deepEqual(await sizeOf(drawn), [1200, 630]);

    const remove = new FormData();
    remove.set("csrf", csrf);
    assert.equal((await post("/admin/icon/remove", remove)).status, 303);
    assert.equal(cardIn(await (await get(`/i/${made.code}`, TELEGRAM)).text()), before, "its letter again");
    // A HEAD has no head to add to, and reads nothing for one.
    assert.equal((await fixture.network.fetch(`/i/${made.code}`, { method: "HEAD", headers: { "user-agent": TELEGRAM } })).status, 200);
  });

  test("escapes the network's name", async () => {
    const made = await fixture.as(alice).createInvite();
    await fixture.as(alice).updateSettings({ name: `Ann's "<Cabin>" & A$$AP` });
    try {
      assert.deepEqual(tagsIn(await (await get(`/i/${made.code}`, TELEGRAM)).text()).slice(0, 1),
        [`<meta property="og:title" content="You’re invited to join Ann&#39;s &quot;&lt;Cabin&gt;&quot; &amp; A$$AP">`]);
    } finally {
      await fixture.as(alice).updateSettings({ name: "Cabin" });
    }
  });

  test("a name the server has no letters for gets no picture of it", async () => {
    const made = await fixture.as(alice).createInvite();
    await fixture.as(alice).updateSettings({ name: "Кухня 🏠" });
    try {
      const tags = tagsIn(await (await get(`/i/${made.code}`, TELEGRAM)).text());
      assert.equal(tags[0], `<meta property="og:title" content="You’re invited to join Кухня 🏠">`);
      assert.ok(!tags.some((tag) => tag.includes("card.png")), tags.join());
    } finally {
      await fixture.as(alice).updateSettings({ name: "Cabin" });
    }
  });

  test("adds nothing for a code that can't let anyone in: revoked, used up, or never made", async () => {
    const revoked = await fixture.as(alice).createInvite({ uses: 25 });
    await fixture.as(alice).revokeInvite(revoked.code);
    const used = await fixture.as(alice).createInvite({ uses: 1 });
    assert.equal(await fixture.joined(newPerson("previewer"), used.code), "approved");
    const plain = await get("/i/some-code");
    const plainHTML = await plain.text();
    for (const code of [revoked.code, used.code, "NOPE-NOPE-1", "some-code"]) {
      const response = await get(`/i/${code}`, TELEGRAM);
      assert.deepEqual(served(response), served(plain), code);
      const html = await response.text();
      assert.deepEqual(tagsIn(html), [], code);
      assert.equal(html, plainHTML, `${code}: the page as it is`);
      assert.doesNotMatch(html, /Cabin/, code);
      const picture = await get(`/i/${code}/card.png`, TELEGRAM);
      assert.equal(picture.status, 404, `${code}: no picture, which would say the network's name`);
    }
  });
});

describe("the admin code's link, as a link preview sees it", () => {
  const fresh = useNetwork();

  test("names the network until someone uses the code, then nothing", async () => {
    const before = await (await get(`/i/${ADMIN_CODE}`, MAC, fresh.network)).text();
    assert.ok(before.includes(`<meta property="og:title" content="You’re invited to join ${fresh.network.host}">`), "a network with no name yet goes by its address");
    assert.equal(await fresh.joined(newPerson("founder")), "approved");
    assert.doesNotMatch(await (await get(`/i/${ADMIN_CODE}`, MAC, fresh.network)).text(), /og:/);
  });
});

describe("the recovery phrase", () => {
  test("has no route here: a browser signs in by a phone's approval alone", async () => {
    // POST /fid would tell a phrase sign-in its account.
    const asked = await fixture.network.fetch("/api/v1/fid", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ custody: "0x" + "ab".repeat(20) }) });
    assert.equal(asked.status, 404);
    const script = (await (await get("/")).text()).match(/\/app\/index-[A-Za-z0-9_-]+\.js/)![0];
    const code = await (await get(script)).text();
    assert.ok(!/phrase-[A-Za-z0-9_-]+\.js/.test(code), "the app has no phrase step to load");
  });
});
