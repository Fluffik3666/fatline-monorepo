import { describe, expect, it } from "vitest";
import { hashSecret } from "../src/handles";
import { route } from "../src/index";
import { APP, del, DEV_APP, environment, ORIGIN, OTHER_TOKEN, post, put, TOKEN } from "./helpers";

const NOW = Date.UTC(2026, 10, 19, 12);

async function register(env: ReturnType<typeof environment>["env"], body: object = { token: TOKEN, env: "sandbox", app: DEV_APP }) {
  const response = await route(post("/handles", body), env, { nowMs: NOW });
  expect(response.status).toBe(201);
  return await response.json() as { handle: string; secret: string };
}

describe("POST /handles", () => {
  it("answers a random handle and secret, and keeps only the secret's hash", async () => {
    const { env, rows } = environment();
    const { handle, secret } = await register(env, { token: TOKEN.toUpperCase(), env: "production", app: APP });
    expect(handle).toMatch(/^[A-Za-z0-9_-]{22}$/);
    expect(secret).toMatch(/^[A-Za-z0-9_-]{43}$/);
    expect(rows()).toEqual([{
      handle, secret: await hashSecret(secret), token: TOKEN, env: "production", app: APP,
      used: NOW / 1000, hour: 0, sent: 0,
    }]);
    expect(JSON.stringify(rows())).not.toContain(secret);
  });

  it("makes a new handle each time, even for the same device", async () => {
    const { env, rows } = environment();
    const first = await register(env);
    const second = await register(env);
    expect(first.handle).not.toBe(second.handle);
    expect(first.secret).not.toBe(second.secret);
    expect(rows()).toHaveLength(2);
  });

  it("takes both apps in APPS, in both environments", async () => {
    const { env, rows } = environment();
    for (const app of [APP, DEV_APP]) for (const name of ["sandbox", "production"]) await register(env, { token: TOKEN, env: name, app });
    expect(rows()).toHaveLength(4);
  });

  it("refuses any other bundle ID", async () => {
    const { env, rows } = environment();
    for (const app of ["com.example.other", APP.toUpperCase(), `${APP} `, "", 7, null, `${APP},${DEV_APP}`]) {
      const response = await route(post("/handles", { token: TOKEN, env: "sandbox", app }), env);
      expect(response.status).toBe(400);
      expect(await response.json()).toEqual({ message: "Invalid registration." });
    }
    expect(rows()).toEqual([]);
  });

  it("refuses every app when APPS is empty", async () => {
    const { env } = environment({ apps: "" });
    expect((await route(post("/handles", { token: TOKEN, env: "sandbox", app: APP }), env)).status).toBe(400);
  });

  it("reads APPS as a list, ignoring spaces", async () => {
    const { env } = environment({ apps: ` ${APP} , ${DEV_APP} ` });
    await register(env, { token: TOKEN, env: "sandbox", app: APP });
  });

  it("refuses a bad device token or environment", async () => {
    const { env, rows } = environment();
    const bodies = [
      { token: "zz".repeat(32), env: "sandbox", app: APP },
      { token: "ab".repeat(31), env: "sandbox", app: APP },
      { token: `${TOKEN}a`, env: "sandbox", app: APP },
      { token: "ab".repeat(101), env: "sandbox", app: APP },
      { token: 42, env: "sandbox", app: APP },
      { env: "sandbox", app: APP },
      { token: TOKEN, env: "development", app: APP },
      { token: TOKEN, app: APP },
      [TOKEN],
      null,
    ];
    for (const body of bodies) expect((await route(post("/handles", body), env)).status).toBe(400);
    expect(rows()).toEqual([]);
  });

  it("takes a longer device token, should Apple grow them", async () => {
    const { env } = environment();
    await register(env, { token: "ab".repeat(100), env: "sandbox", app: APP });
  });

  it("wants JSON, small", async () => {
    const { env } = environment();
    const text = new Request(`${ORIGIN}/handles`, { method: "POST", headers: { "content-type": "text/plain" }, body: "{}" });
    expect((await route(text, env)).status).toBe(415);
    expect((await route(post("/handles", "{nope"), env)).status).toBe(400);
    const big = { token: TOKEN, env: "sandbox", app: APP, padding: "x".repeat(2000) };
    expect((await route(post("/handles", big), env)).status).toBe(413);
  });

  it("answers only POST", async () => {
    const { env } = environment();
    const response = await route(new Request(`${ORIGIN}/handles`), env);
    expect(response.status).toBe(405);
    expect(response.headers.get("allow")).toBe("POST");
  });

  it("are limited per address, an IPv6 address by its /64", async () => {
    const { env, handleKeys } = environment({ handles: 2 });
    const from = (ip: string) => post("/handles", { token: TOKEN, env: "sandbox", app: APP }, { "cf-connecting-ip": ip });
    expect((await route(from("2001:db8:1:2::1"), env)).status).toBe(201);
    expect((await route(from("2001:db8:1:2:ffff::9"), env)).status).toBe(201);
    const limited = await route(from("2001:db8:1:2::3"), env);
    expect(limited.status).toBe(429);
    expect(limited.headers.get("retry-after")).toBe("60");
    expect((await route(from("2001:db8:1:3::1"), env)).status).toBe(201);
    expect(handleKeys).toEqual(["2001:db8:1:2", "2001:db8:1:2", "2001:db8:1:2", "2001:db8:1:3"]);
  });
});

describe("new handles a day", () => {
  const from = (ip: string) => post("/handles", { token: TOKEN, env: "sandbox", app: APP }, { "cf-connecting-ip": ip });

  it("stop at 100 per address until midnight UTC, an IPv6 address by its /64", async () => {
    const { env, rows } = environment();
    for (let index = 0; index < 100; index++) {
      expect((await route(from(`2001:db8:1:2::${index.toString(16)}`), env, { nowMs: NOW })).status).toBe(201);
    }
    const capped = await route(from("2001:db8:1:2::ffff"), env, { nowMs: NOW });
    expect(capped.status).toBe(429);
    // NOW is noon UTC: 12 hours to go.
    expect(capped.headers.get("retry-after")).toBe(String(12 * 3600));
    expect(rows()).toHaveLength(100);
    expect((await route(from("2001:db8:1:3::1"), env, { nowMs: NOW })).status).toBe(201);
    expect((await route(from("2001:db8:1:2::1"), env, { nowMs: NOW + 12 * 3600 * 1000 })).status).toBe(201);
  });

  it("are counted without keeping addresses, and the daily cleanup drops past days", async () => {
    const { env, sqlite } = environment();
    await route(from("203.0.113.9"), env, { nowMs: NOW });
    const stored = sqlite.prepare("SELECT address, day, count FROM registrations").all();
    expect(stored).toEqual([{ address: expect.stringMatching(/^[0-9a-f]{64}$/), day: Math.floor(NOW / 86_400_000), count: 1 }]);
    expect(JSON.stringify(stored)).not.toContain("203.0.113");
    const { default: worker } = await import("../src/index");
    await worker.scheduled({ scheduledTime: NOW + 86_400_000, cron: "23 5 * * *", noRetry() {} } as ScheduledController, env);
    expect(sqlite.prepare("SELECT * FROM registrations").all()).toEqual([]);
  });

  it("aren't counted for a refused registration", async () => {
    const { env, sqlite } = environment();
    await route(post("/handles", { token: "nope", env: "sandbox", app: APP }, { "cf-connecting-ip": "203.0.113.9" }), env, { nowMs: NOW });
    expect(sqlite.prepare("SELECT * FROM registrations").all()).toEqual([]);
  });
});

describe("PUT /handles/{handle}", () => {
  it("changes the device token with the secret, and counts as use", async () => {
    const { env, rows } = environment();
    const { handle, secret } = await register(env);
    const response = await route(put(handle, { token: OTHER_TOKEN.toUpperCase() }, secret), env, { nowMs: NOW + 5000 });
    expect(response.status).toBe(204);
    expect(await response.text()).toBe("");
    expect(rows()[0]).toMatchObject({ token: OTHER_TOKEN, used: NOW / 1000 + 5, env: "sandbox", app: DEV_APP });
  });

  it("refuses a missing or wrong secret, and another handle's", async () => {
    const { env, rows } = environment();
    const mine = await register(env);
    const theirs = await register(env);
    const wrong = "A".repeat(43);
    for (const request of [
      put(mine.handle, { token: OTHER_TOKEN }),
      put(mine.handle, { token: OTHER_TOKEN }, wrong),
      put(mine.handle, { token: OTHER_TOKEN }, theirs.secret),
      put(mine.handle, { token: OTHER_TOKEN }, undefined, { authorization: mine.secret }),
      put(mine.handle, { token: OTHER_TOKEN }, undefined, { authorization: `Basic ${mine.secret}` }),
      put(mine.handle, { token: OTHER_TOKEN }, "short"),
    ]) {
      expect((await route(request, env)).status).toBe(401);
    }
    expect(rows().every((row) => row.token === TOKEN)).toBe(true);
  });

  it("answers 404 for a handle that's gone, so the phone makes a new one", async () => {
    const { env } = environment();
    const { secret } = await register(env);
    expect((await route(put("B".repeat(22), { token: OTHER_TOKEN }, secret), env)).status).toBe(404);
  });

  it("refuses a bad device token", async () => {
    const { env, rows } = environment();
    const { handle, secret } = await register(env);
    for (const token of ["nope", "ab", null]) expect((await route(put(handle, { token }, secret), env)).status).toBe(400);
    expect(rows()[0]!.token).toBe(TOKEN);
  });

  it("can't change the app or environment", async () => {
    const { env, rows } = environment();
    const { handle, secret } = await register(env);
    await route(put(handle, { token: OTHER_TOKEN, env: "production", app: APP }, secret), env);
    expect(rows()[0]).toMatchObject({ env: "sandbox", app: DEV_APP });
  });
});

describe("DELETE /handles/{handle}", () => {
  it("deletes the handle with its secret", async () => {
    const { env, rows } = environment();
    const { handle, secret } = await register(env);
    const other = await register(env);
    expect((await route(del(handle, secret), env)).status).toBe(204);
    expect(rows().map((row) => row.handle)).toEqual([other.handle]);
  });

  it("keeps it for a missing or wrong secret", async () => {
    const { env, rows } = environment();
    const { handle } = await register(env);
    const other = await register(env);
    expect((await route(del(handle), env)).status).toBe(401);
    expect((await route(del(handle, other.secret), env)).status).toBe(401);
    expect(rows()).toHaveLength(2);
  });

  it("answers 204 for a handle that's already gone", async () => {
    const { env } = environment();
    const { handle, secret } = await register(env);
    await route(del(handle, secret), env);
    expect((await route(del(handle, secret), env)).status).toBe(204);
  });
});

describe("handle paths", () => {
  it("only take a handle's shape", async () => {
    const { env } = environment();
    const { secret } = await register(env);
    for (const path of ["/handles/", "/handles/short", `/handles/${"a".repeat(22)}/more`, `/handles/${"a".repeat(21)}=`]) {
      const request = new Request(ORIGIN + path, { method: "DELETE", headers: { authorization: `Bearer ${secret}` } });
      expect((await route(request, env)).status).toBe(404);
    }
  });

  it("answer only PUT and DELETE", async () => {
    const { env } = environment();
    const response = await route(new Request(`${ORIGIN}/handles/${"a".repeat(22)}`, { method: "POST" }), env);
    expect(response.status).toBe(405);
    expect(response.headers.get("allow")).toBe("PUT, DELETE");
  });
});
