import { readFileSync } from "node:fs";
import { describe, expect, it, vi } from "vitest";
import worker, { cleanup } from "../src/index.ts";
import { fromBase64url } from "../../network/src/protocol/base64url.ts";
import { SoftPasskey } from "../../network/client/passkey.ts";
import { route } from "../src/app.ts";
import { app, appMake, appSignIn, CLUB, KEY, LOUNGE, makeOn, seconds, service, useOn } from "./helpers.ts";

const GATE = { host: LOUNGE, deviceKey: KEY, purpose: "signin" };

describe("signing in to the app", () => {
  it("lists the account's networks after one use of the passkey", async () => {
    const s = service();
    const { passkey, send } = await makeOn(s, LOUNGE);
    await s.network(LOUNGE).joined((await send()).networkId, "Lounge");
    const { status, body, headers } = await appSignIn(s, passkey);
    expect(status).toBe(200);
    expect(body).toEqual({ token: expect.stringMatching(/^[\w-]{43}$/), account: s.rows("accounts")[0]!.id, name: "ada", networks: [{ host: LOUNGE, name: "Lounge" }] });
    expect(headers.get("cache-control")).toBe("no-store");
    expect(s.rows("sessions")[0]!.token).not.toBe(body.token);
  });

  it("takes answers from the app only: no network's page, and not the reserved origin", async () => {
    const s = service();
    const { passkey, send } = await makeOn(s, LOUNGE);
    await send();
    for (const origin of [`https://${LOUNGE}`, "https://account.fatline.tech"]) {
      expect(await appSignIn(s, passkey, { origin })).toMatchObject({ status: 401, body: { code: "refused" } });
      expect(await (await appMake(s, "eve", { origin })).send()).toMatchObject({ status: 401, body: { code: "refused" } });
    }
    expect(s.rows("sessions")).toEqual([]);
  });

  it("won't take an answer made for a network's page", async () => {
    const s = service();
    const { passkey, send } = await makeOn(s, LOUNGE);
    await send();
    const { challenge } = await s.network(LOUNGE).getOptions(KEY, "signin");
    const { fromBase64url } = await import("../../network/src/protocol/base64url.ts");
    const answer = passkey.use({ origin: "https://fatline.tech", challenge: fromBase64url(challenge)! });
    expect(await app(s, "/app/signin", { passkey: answer })).toMatchObject({ status: 401, body: { code: "too-late" } });
  });

  it("takes no answer that was spent before, however slowly it's sent", async () => {
    const s = service();
    const { passkey, send } = await makeOn(s, LOUNGE);
    await send();
    const start = seconds();
    const { challenge } = (await app(s, "/app/options", {}, { now: start })).body;
    const { fromBase64url } = await import("../../network/src/protocol/base64url.ts");
    const body = JSON.stringify({ passkey: passkey.use({ origin: "https://fatline.tech", challenge: fromBase64url(challenge)! }) });
    expect((await app(s, "/app/signin", body, { now: start })).status).toBe(200);
    // The same body again: it starts while the challenge is good, and ends after the cron has been by.
    let now = start + 299;
    const slow = new ReadableStream({
      async pull(stream) {
        now = start + 400;
        await cleanup(s.env, now);
        stream.enqueue(new TextEncoder().encode(body));
        stream.close();
      },
    });
    const request = new Request("https://account.fatline.tech/app/signin", { method: "POST", headers: { "content-type": "application/json" }, body: slow, duplex: "half" } as RequestInit);
    const answer = await route(request, s.env, () => now);
    expect(answer.status).toBe(401);
    expect(await answer.json()).toMatchObject({ code: "too-late" });
    expect(s.rows("used")).toHaveLength(2);
  });

  it("says unknown for a passkey nobody has", async () => {
    const { passkey } = await makeOn(service(), LOUNGE);
    expect(await appSignIn(service(), passkey)).toMatchObject({ status: 401, body: { code: "unknown" } });
    expect(await appSignIn(service({ signal: "off" }), passkey)).toMatchObject({ status: 401, body: { code: "refused" } });
  });
});

describe("making a passkey in the app", () => {
  it("opens an account and a session, in no network yet", async () => {
    const s = service();
    const { options, passkey, send } = await appMake(s, " @Tamsin ");
    expect(options.user.name).toBe("tamsin");
    const { status, body } = await send();
    expect(status).toBe(200);
    expect(body).toMatchObject({ account: options.account, name: "tamsin", networks: [] });
    expect(s.rows("grants")).toEqual([]);
    expect((await appSignIn(s, passkey)).body.account).toBe(options.account);
  });

  it("starts one session, however often it's sent, and says the passkey is ready", async () => {
    const s = service();
    const { passkey, send } = await appMake(s, "cleo.eth");
    await send();
    expect(await send()).toMatchObject({ status: 409, body: { code: "made" } });
    expect(s.rows("accounts")).toHaveLength(1);
    expect(s.rows("sessions")).toHaveLength(1);
    expect((await appSignIn(s, passkey)).body.name).toBe("cleo.eth");
  });
});

describe("passes", () => {
  it("to sign in need a place in that network; to join or link don't", async () => {
    const s = service();
    const { token } = (await (await appMake(s)).send()).body;
    expect(await app(s, "/app/pass", GATE, { token })).toMatchObject({ status: 403, body: { code: "no-network" } });
    for (const purpose of ["join", "link"]) expect((await app(s, "/app/pass", { ...GATE, purpose }, { token })).body.pass).toMatch(/^[\w-]{22}$/);
    for (const bad of [{ host: "Club Example" }, { host: CLUB, deviceKey: "x" }, { purpose: "other" }]) {
      expect((await app(s, "/app/pass", { ...GATE, ...bad }, { token })).status).toBe(400);
    }
  });

  it("need a session, which lasts ten minutes", async () => {
    const s = service();
    const { token } = (await (await appMake(s)).send()).body;
    const link = { ...GATE, purpose: "link" };
    expect(await app(s, "/app/pass", link)).toMatchObject({ status: 401, body: { code: "signed-out" } });
    expect(await app(s, "/app/pass", link, { token: "A".repeat(43) })).toMatchObject({ status: 401, body: { code: "signed-out" } });
    expect((await app(s, "/app/pass", link, { token, now: seconds() + 590 })).status).toBe(200);
    expect(await app(s, "/app/pass", link, { token, now: seconds() + 605 })).toMatchObject({ status: 401, body: { code: "signed-out" } });
  });
});

describe("limits and shape", () => {
  it("counts by address without a live session, and by session with one", async () => {
    const s = service({ unsigned: 4, session: 2 });
    const { token } = (await (await appMake(s)).send()).body;
    const link = { ...GATE, purpose: "link" };
    expect((await app(s, "/app/pass", link, { token })).status).toBe(200);
    expect((await app(s, "/app/pass", link, { token })).status).toBe(200);
    expect((await app(s, "/app/pass", link, { token })).status).toBe(429);
    // Two so far, for making the passkey. Made-up sessions count too, so they can't get around the limit.
    expect((await app(s, "/app/pass", link, { token: "A".repeat(43) })).status).toBe(401);
    expect((await app(s, "/app/pass", link, { token: "B".repeat(43) })).status).toBe(401);
    expect((await app(s, "/app/options")).status).toBe(429);
    expect((await app(s, "/app/options", {}, { ip: "192.0.2.2" })).status).toBe(200);
  });

  /** With the limits that deploy, by address. */
  const deployed = () => {
    const config = readFileSync(new URL("../wrangler.jsonc", import.meta.url), "utf8");
    const limit = (name: string) => Number(config.match(new RegExp(`"name": "${name}".*?"limit": (\\d+)`))![1]);
    return service({ unsigned: limit("UNSIGNED"), session: limit("SESSION"), passes: limit("PASSES"), creates: limit("CREATES") });
  };

  it("has room for 20 people on one Wi-Fi joining in the app in the same minute", async () => {
    const s = deployed();
    const statuses = new Set<number>();
    for (let person = 0; person < 20; person++) {
      // No passkey yet, so the app asks once for nothing, and they make theirs on the network's web page.
      statuses.add((await app(s, "/app/options")).status);
      const { passkey, send } = await makeOn(s, LOUNGE, `person${person}`);
      await s.network(LOUNGE).joined((await send()).networkId, "Lounge");
      const { status, body } = await appSignIn(s, passkey);
      statuses.add(status).add((await app(s, "/app/pass", GATE, { token: body.token })).status);
    }
    expect([...statuses]).toEqual([200]);
    expect((await app(s, "/app/options")).status).toBe(429);
    expect((await app(s, "/app/options", {}, { ip: "192.0.2.2" })).status).toBe(200);
  });

  it("opens three accounts a minute for one address that asks for as many as it can", async () => {
    const s = deployed();
    for (let more = true; more;) {
      const { status, body: options } = await app(s, "/app/create/options", { name: "junk" });
      if (status !== 200) {
        more = (await app(s, "/app/options")).status === 200;
        continue;
      }
      const { response } = SoftPasskey.make({ rpId: options.rp.id, origin: "https://fatline.tech", challenge: fromBase64url(options.challenge)!, userId: fromBase64url(options.user.id)! });
      // Once more with the same challenge, which opens nothing new.
      for (let i = 0; i < 2; i++) await app(s, "/app/create", { account: options.account, name: "junk", passkey: response });
    }
    expect(s.rows("accounts")).toHaveLength(3);
  });

  it("counts passes by address too, however many sessions there are, before reading a token", async () => {
    const s = service({ passes: 2 });
    const { passkey, send } = await appMake(s);
    const link = { ...GATE, purpose: "link" };
    const first = (await send()).body.token;
    const second = (await appSignIn(s, passkey)).body.token;
    expect((await app(s, "/app/pass", link, { token: first })).status).toBe(200);
    expect((await app(s, "/app/pass", link, { token: second })).status).toBe(200);
    const reads = vi.spyOn(s.env.DB, "prepare");
    expect((await app(s, "/app/pass", link, { token: second })).status).toBe(429);
    expect((await app(s, "/app/pass", link, { token: "A".repeat(43) })).status).toBe(429);
    expect(reads).not.toHaveBeenCalled();
    expect((await app(s, "/app/pass", link, { token: second, ip: "192.0.2.2" })).status).toBe(200);
    expect(s.rows("passes")).toHaveLength(3);
  });

  it("opens only a few accounts a minute for one address, and still signs people in there", async () => {
    const s = service({ creates: 1 });
    const { passkey, send } = await appMake(s, "ada");
    expect((await send()).status).toBe(200);
    expect((await app(s, "/app/create/options", { name: "eve" })).status).toBe(429);
    expect(s.rows("accounts")).toHaveLength(1);
    expect((await appSignIn(s, passkey)).status).toBe(200);
  });

  it("starts 50 accounts a day for one address, which keeps no address, and joining on a network isn't counted", async () => {
    const s = service();
    const noon = Math.floor(seconds() / 86_400) * 86_400 + 43_200;
    const start = (now: number, ip = "2001:db8:0:1::1") => app(s, "/app/create/options", { name: "junk" }, { now, ip });
    for (let i = 0; i < 50; i++) expect((await start(noon)).status).toBe(200);
    const full = await start(noon, "2001:db8:0:1:ffff::2");
    expect([full.status, full.headers.get("retry-after")]).toEqual([429, "43200"]);
    expect((await app(s, "/app/options", {}, { now: noon, ip: "2001:db8:0:1::1" })).status).toBe(200);
    expect((await start(noon, "192.0.2.9")).status).toBe(200);
    expect(JSON.stringify(s.rows("creations"))).not.toMatch(/2001:db8|192\.0/);
    expect((await start(noon + 43_200)).status).toBe(200);
    await cleanup(s.env, noon + 43_200);
    expect(s.rows("creations")).toMatchObject([{ count: 1 }]);
    await (await makeOn(s, LOUNGE)).send();
    expect(s.rows("creations")).toMatchObject([{ count: 1 }]);
  });

  it("counts nothing for a page on another site, which can't say it sends JSON", async () => {
    const s = service({ unsigned: 1 });
    for (const path of ["/app/options", "/app/pass"]) {
      const request = new Request(`https://account.fatline.tech${path}`, { method: "POST", headers: { "cf-connecting-ip": "192.0.2.1", "content-type": "text/plain" }, body: "{}" });
      expect((await route(request, s.env, seconds)).status).toBe(415);
    }
    expect((await app(s, "/app/options")).status).toBe(200);
  });

  it("keeps no passkey ID longer than 256 bytes", async () => {
    const s = service();
    for (const [length, status] of [[256, 200], [257, 401]] as const) {
      const { body: options } = await app(s, "/app/create/options", { name: "ada" });
      const { response } = SoftPasskey.make({
        rpId: options.rp.id, origin: "https://fatline.tech", challenge: fromBase64url(options.challenge)!, userId: fromBase64url(options.user.id)!, id: new Uint8Array(length).fill(length & 0xff),
      });
      expect((await app(s, "/app/create", { account: options.account, name: "ada", passkey: response })).status).toBe(status);
    }
    expect(s.rows("accounts")).toHaveLength(1);
  });

  it("counts an IPv6 address by its /64", async () => {
    const s = service({ unsigned: 1 });
    expect((await app(s, "/app/options", {}, { ip: "2001:db8:0:1::1" })).status).toBe(200);
    expect((await app(s, "/app/options", {}, { ip: "2001:db8:0:1:ffff::2" })).status).toBe(429);
  });

  it("serves no pages, and answers only its own routes", async () => {
    const s = service();
    const ask = (path: string, init?: RequestInit) => worker.fetch(new Request(`https://account.fatline.tech${path}`, init), s.env);
    for (const path of ["/", "/app", "/app/options/", "/.well-known/webauthn"]) expect((await ask(path)).status).toBe(404);
    expect((await ask("/app/options")).status).toBe(405);
    expect((await ask("/app/options", { method: "OPTIONS" })).headers.get("access-control-allow-origin")).toBeNull();
    const headers = { "content-type": "application/json" };
    const good = await ask("/app/options", { method: "POST", headers });
    expect(good.status).toBe(200);
    expect(await good.json()).toMatchObject({ rpId: "fatline.tech" });
    expect(good.headers.get("strict-transport-security")).toBe("max-age=31536000");
    expect((await worker.fetch(new Request("http://account.fatline.tech/app/options", { method: "POST", headers }), s.env)).status).toBe(403);
  });

  it("turns down bodies it can't read", async () => {
    const s = service();
    expect((await app(s, "/app/signin", "{")).status).toBe(400);
    expect((await app(s, "/app/signin", "[]")).status).toBe(400);
    expect((await app(s, "/app/signin", {})).status).toBe(401);
    expect((await app(s, "/app/signin", { passkey: "x".repeat(70_000) })).status).toBe(413);
    const form = new Request("https://account.fatline.tech/app/signin", { method: "POST", body: "a=b" });
    expect((await route(form, s.env, seconds)).status).toBe(415);
  });

  it("says nothing about a failure of its own, and logs only its kind", async () => {
    const quiet = vi.spyOn(console, "error").mockImplementation(() => {});
    expect(await app(service({ secret: "short" }), "/app/options")).toMatchObject({ status: 500, body: { error: "Something went wrong." } });
    expect(quiet).toHaveBeenCalledWith("request_failed", "Error");
    quiet.mockRestore();
  });
});

describe("the hourly job", () => {
  it("takes out what has expired and nothing else", async () => {
    const s = service();
    const { passkey, send } = await makeOn(s, LOUNGE);
    await s.network(LOUNGE).joined((await send()).networkId, "Lounge");
    const { token } = (await appSignIn(s, passkey)).body;
    await app(s, "/app/pass", GATE, { token });
    const count = () => Object.fromEntries(["accounts", "credentials", "memberships", "grants", "sessions", "passes", "used"].map((table) => [table, s.rows(table).length]));
    const all = { accounts: 1, credentials: 1, memberships: 1, grants: 1, sessions: 1, passes: 1, used: 2 };
    await cleanup(s.env, seconds());
    expect(count()).toEqual(all);
    await cleanup(s.env, seconds() + 150);
    expect(count()).toEqual({ ...all, passes: 0 });
    await cleanup(s.env, seconds() + 3600);
    expect(count()).toEqual({ ...all, passes: 0, sessions: 0 });
    await cleanup(s.env, seconds() + 2 * 3600);
    expect(count()).toEqual({ ...all, passes: 0, sessions: 0, used: 0 });
    await cleanup(s.env, seconds() + 2 * 86_400);
    expect(count()).toEqual({ accounts: 1, credentials: 1, memberships: 1, grants: 0, sessions: 0, passes: 0, used: 0 });
  });

  const DAY = 86_400;
  const names = (s: ReturnType<typeof service>) => s.rows("accounts").map((row) => row.name).sort();

  it("keeps accounts nobody used unless it's told to clear them", async () => {
    for (const clear of [undefined, "off"]) {
      const s = service({ clear });
      await (await appMake(s, "junk")).send();
      await cleanup(s.env, seconds() + 400 * DAY);
      expect([names(s), s.rows("credentials").length]).toEqual([["junk"], 1]);
    }
  });

  it("clears only accounts made in the app that no network has ever seen, after 30 days", async () => {
    const s = service({ clear: "on" });
    await (await appMake(s, "junk")).send();
    // Made on a network's page.
    await (await makeOn(s, LOUNGE, "joined")).send();
    // Made in the app, its pass used on a network that never managed to say they joined.
    const linked = await appMake(s, "linked");
    const { token } = (await linked.send()).body;
    const { pass } = (await app(s, "/app/pass", { ...GATE, purpose: "link" }, { token })).body;
    await s.network(GATE.host).redeem(GATE.deviceKey, pass, "link");
    // Made in the app, its passkey used on a network's page.
    const used = await appMake(s, "used");
    await used.send();
    await (await useOn(s, LOUNGE, used.passkey, "join")).send();
    // Joined and left.
    const left = await makeOn(s, LOUNGE, "left");
    const { networkId } = await left.send();
    await s.network(LOUNGE).joined(networkId, "Lounge");
    await s.network(LOUNGE).left(networkId);
    // From before this was kept track of.
    s.sqlite.exec("INSERT INTO accounts (id, name, seed, created) VALUES ('old', 'old', 'seed', 0)");

    const all = ["joined", "junk", "left", "linked", "old", "used"];
    // Twice each, as the hourly job comes by: the first takes out what had expired.
    for (let i = 0; i < 2; i++) await cleanup(s.env, seconds() + 29 * DAY);
    expect(names(s)).toEqual(all);
    for (let i = 0; i < 2; i++) await cleanup(s.env, seconds() + 31 * DAY);
    expect(names(s)).toEqual(all.filter((name) => name !== "junk"));
    expect(s.rows("credentials")).toHaveLength(4);
  });

  it("keeps an account that joined while an older version, which marked nothing, was running", async () => {
    const s = service({ clear: "on" });
    const { networkId } = await (await makeOn(s, LOUNGE, "rollback")).send();
    s.sqlite.exec("UPDATE accounts SET kept = 0");
    await s.network(LOUNGE).joined(networkId, "Lounge");
    expect(s.rows("accounts")).toMatchObject([{ kept: 1 }]);
  });

  it("leaves an account alone while a session or a pass is out", async () => {
    const s = service({ clear: "on" });
    const { passkey, send } = await appMake(s, "late");
    await send();
    const later = seconds() + 31 * DAY;
    await cleanup(s.env, seconds() + 2 * DAY);
    const { token } = (await appSignIn(s, passkey, {}, later)).body;
    expect((await app(s, "/app/pass", { ...GATE, purpose: "link" }, { token, now: later })).status).toBe(200);
    await cleanup(s.env, later);
    expect(names(s)).toEqual(["late"]);
    // Nobody used the pass: it and the session go by, then the account.
    for (let i = 0; i < 2; i++) await cleanup(s.env, later + 2 * DAY);
    expect(names(s)).toEqual([]);
  });
});
