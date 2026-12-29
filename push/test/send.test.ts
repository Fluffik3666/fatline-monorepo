import { beforeEach, describe, expect, it } from "vitest";
import { forgetProviderToken } from "../src/apns";
import { route, sender, type Env } from "../src/index";
import { APP, DEV_APP, environment, fakeApple, KEY, KEY_ID, makeKey, ORIGIN, OTHER_TOKEN, post, SEALED, TEAM_ID, TOKEN } from "./helpers";

const NOW = Date.UTC(2026, 10, 19, 12, 30);
const HOUR = 3600 * 1000;

beforeEach(() => forgetProviderToken());

async function register(env: Env, token = TOKEN, name = "sandbox", app = DEV_APP) {
  const response = await route(post("/handles", { token, env: name, app }), env, { nowMs: NOW });
  return (await response.json() as { handle: string; secret: string }).handle;
}

const send = (env: Env, notes: unknown, apple = fakeApple(), nowMs = NOW, headers: Record<string, string> = {}) =>
  route(post("/send", { notes }, headers), env, { apple: apple.fetcher, nowMs });

async function gone(response: Response) {
  expect(response.status).toBe(200);
  return (await response.json() as { gone: string[] }).gone;
}

describe("POST /send", () => {
  it("sends Apple the handle and sealed note, with the fallback text, as the plan says", async () => {
    const { env } = environment();
    const handle = await register(env);
    const apple = fakeApple();
    expect(await gone(await send(env, [{ handle, sealed: SEALED }], apple))).toEqual([]);
    expect(apple.calls).toHaveLength(1);
    const [call] = apple.calls;
    expect(call!.url).toBe(`https://api.sandbox.push.apple.com/3/device/${TOKEN}`);
    expect(call!.headers).toMatchObject({
      "apns-topic": DEV_APP,
      "apns-push-type": "alert",
      "apns-priority": "10",
      "content-type": "application/json",
    });
    expect(call!.headers).not.toHaveProperty("apns-collapse-id");
    expect(call!.body).toEqual({
      aps: { alert: { title: "Fatline", body: "Something new in a network." }, "mutable-content": 1 },
      h: handle,
      s: SEALED,
    });
  });

  it("signs an ES256 provider token Apple can check, with the key ID and team ID", async () => {
    const { env } = environment();
    const handle = await register(env);
    const apple = fakeApple();
    await send(env, [{ handle, sealed: SEALED }], apple);
    expect(apple.calls[0]!.claims).toEqual({
      header: { alg: "ES256", kid: KEY_ID },
      payload: { iss: TEAM_ID, iat: NOW / 1000 },
    });
  });

  it("goes to Apple's production host for a production handle", async () => {
    const { env } = environment();
    const handle = await register(env, OTHER_TOKEN, "production", APP);
    const apple = fakeApple();
    await send(env, [{ handle, sealed: SEALED }], apple);
    expect(apple.calls[0]!.url).toBe(`https://api.push.apple.com/3/device/${OTHER_TOKEN}`);
    expect(apple.calls[0]!.headers["apns-topic"]).toBe(APP);
  });

  it("sends the device's newest token", async () => {
    const { env } = environment();
    const response = await route(post("/handles", { token: TOKEN, env: "sandbox", app: DEV_APP }), env, { nowMs: NOW });
    const { handle, secret } = await response.json() as { handle: string; secret: string };
    await route(new Request(`${ORIGIN}/handles/${handle}`, {
      method: "PUT",
      headers: { "content-type": "application/json", authorization: `Bearer ${secret}` },
      body: JSON.stringify({ token: OTHER_TOKEN }),
    }), env);
    const apple = fakeApple();
    await send(env, [{ handle, sealed: SEALED }], apple);
    expect(apple.calls[0]!.url).toBe(`https://api.sandbox.push.apple.com/3/device/${OTHER_TOKEN}`);
  });

  it("counts as use", async () => {
    const { env, rows } = environment();
    const handle = await register(env);
    await send(env, [{ handle, sealed: SEALED }], fakeApple(), NOW + 9000);
    expect(rows()[0]!.used).toBe(NOW / 1000 + 9);
  });

  it("answers an empty list for no notes, and calls nobody", async () => {
    const { env } = environment();
    const apple = fakeApple();
    expect(await gone(await send(env, [], apple))).toEqual([]);
    expect(apple.calls).toEqual([]);
  });

  it("keeps working when Apple can't be reached, without dropping the handle", async () => {
    const { env, rows } = environment();
    const handle = await register(env);
    const unreachable = { fetcher: async () => { throw new TypeError("Network connection lost."); }, calls: [] };
    expect(await gone(await send(env, [{ handle, sealed: SEALED }], unreachable))).toEqual([]);
    expect(rows()).toHaveLength(1);
  });
});

describe("POST /quiet", () => {
  const quiet = (env: Env, notes: unknown, apple = fakeApple(), nowMs = NOW) =>
    route(post("/quiet", { notes }), env, { apple: apple.fetcher, nowMs });

  it("sends Apple a background push: no alert, content-available, priority 5, the same handle and sealed note", async () => {
    const { env } = environment();
    const handle = await register(env);
    const apple = fakeApple();
    expect(await gone(await quiet(env, [{ handle, sealed: SEALED }], apple))).toEqual([]);
    expect(apple.calls).toHaveLength(1);
    const [call] = apple.calls;
    expect(call!.url).toBe(`https://api.sandbox.push.apple.com/3/device/${TOKEN}`);
    expect(call!.headers).toMatchObject({ "apns-topic": DEV_APP, "apns-push-type": "background", "apns-priority": "5" });
    expect(call!.body).toEqual({ aps: { "content-available": 1 }, h: handle, s: SEALED });
  });

  it("checks notes as /send does, and refuses any other method", async () => {
    const { env } = environment();
    const apple = fakeApple();
    expect((await quiet(env, [{ handle: "short", sealed: SEALED }], apple)).status).toBe(400);
    expect((await route(new Request(`${ORIGIN}/quiet`), env, { apple: apple.fetcher, nowMs: NOW })).status).toBe(405);
    expect(apple.calls).toHaveLength(0);
  });

  it("counts against the handle's hourly limit, as shown notes do", async () => {
    const { env } = environment();
    const handle = await register(env);
    const apple = fakeApple();
    for (let index = 0; index < 60; index++) await send(env, [{ handle, sealed: SEALED }], apple);
    const response = await quiet(env, [{ handle, sealed: SEALED }], apple);
    expect(await response.json()).toEqual({ gone: [], failed: [{ handle, reason: "hourly-limit" }] });
    expect(apple.calls).toHaveLength(60);
  });
});

describe("collapse", () => {
  it("goes to Apple untouched as apns-collapse-id", async () => {
    const { env } = environment();
    const handle = await register(env);
    const apple = fakeApple();
    const values = ["a", "x7Kq-2_f.9~Z", "p".repeat(64)];
    await send(env, values.map((collapse) => ({ handle, sealed: SEALED, collapse })), apple);
    expect(apple.calls.map((call) => call.headers["apns-collapse-id"])).toEqual(values);
    // The payload stays the same: the relay doesn't add the value anywhere else.
    for (const call of apple.calls) expect(Object.keys(call.body)).toEqual(["aps", "h", "s"]);
  });

  it("is per note: one with it and one without", async () => {
    const { env } = environment();
    const handle = await register(env);
    const apple = fakeApple();
    await send(env, [{ handle, sealed: SEALED, collapse: "hour-1" }, { handle, sealed: SEALED }], apple);
    expect(apple.calls.map((call) => call.headers["apns-collapse-id"])).toEqual(["hour-1", undefined]);
  });

  it("refuses the whole call for a value that's too long, empty, not URL-safe, or not a string", async () => {
    const { env, rows } = environment();
    const handle = await register(env);
    const apple = fakeApple();
    const bad = ["p".repeat(65), "", "has space", "a/b", "a+b", "a=b", "a:b", "é", "a\nb", 7, null, true, ["a"], { a: 1 }];
    for (const collapse of bad) {
      const response = await send(env, [{ handle, sealed: SEALED }, { handle, sealed: SEALED, collapse }], apple);
      expect(response.status).toBe(400);
      expect(await response.json()).toEqual({ message: "Invalid collapse." });
    }
    expect(apple.calls).toEqual([]);
    expect(rows()[0]!.sent).toBe(0);
  });
});

describe("the 40-note cap", () => {
  it("takes 40 notes in a call", async () => {
    const { env } = environment();
    const handles = await Promise.all(Array.from({ length: 40 }, () => register(env)));
    const apple = fakeApple();
    expect(await gone(await send(env, handles.map((handle) => ({ handle, sealed: SEALED })), apple))).toEqual([]);
    expect(apple.calls).toHaveLength(40);
  });

  it("refuses 41, and sends none of them", async () => {
    const { env, rows } = environment();
    const handles = await Promise.all(Array.from({ length: 41 }, () => register(env)));
    const apple = fakeApple();
    const response = await send(env, handles.map((handle) => ({ handle, sealed: SEALED })), apple);
    expect(response.status).toBe(400);
    expect(await response.json()).toEqual({ message: "At most 40 notes." });
    expect(apple.calls).toEqual([]);
    expect(rows().every((row) => row.sent === 0)).toBe(true);
  });
});

describe("notes", () => {
  it("need a handle's shape and a base64url sealed note under 3 KB", async () => {
    const { env } = environment();
    const handle = await register(env);
    const apple = fakeApple();
    const cases: [unknown, string][] = [
      [{ handle: "short", sealed: SEALED }, "Invalid handle."],
      [{ handle: 7, sealed: SEALED }, "Invalid handle."],
      [{ sealed: SEALED }, "Invalid handle."],
      [{ handle }, "Invalid sealed note."],
      [{ handle, sealed: "" }, "Invalid sealed note."],
      [{ handle, sealed: "a".repeat(3073) }, "Invalid sealed note."],
      [{ handle, sealed: "abc=" }, "Invalid sealed note."],
      [{ handle, sealed: "ab+/" }, "Invalid sealed note."],
      [{ handle, sealed: { v: 1 } }, "Invalid sealed note."],
      ["note", "Invalid note."],
      [null, "Invalid note."],
    ];
    for (const [note, message] of cases) {
      const response = await send(env, [note], apple);
      expect(response.status).toBe(400);
      expect(await response.json()).toEqual({ message });
    }
    expect(apple.calls).toEqual([]);
    expect(await gone(await send(env, [{ handle, sealed: "a".repeat(3072) }], apple))).toEqual([]);
    expect(apple.calls).toHaveLength(1);
  });

  it("come as a notes list in JSON", async () => {
    const { env } = environment();
    for (const body of [{}, { notes: "x" }, { notes: {} }, [], null]) {
      expect((await route(post("/send", body), env, { apple: fakeApple().fetcher })).status).toBe(400);
    }
    expect((await route(post("/send", "{nope"), env)).status).toBe(400);
    const text = new Request(`${ORIGIN}/send`, { method: "POST", headers: { "content-type": "text/plain" }, body: '{"notes":[]}' });
    expect((await route(text, env)).status).toBe(415);
    const charset = post("/send", { notes: [] }, { "content-type": "application/json; charset=utf-8" });
    expect((await route(charset, env)).status).toBe(200);
  });

  it("refuse a body past 40 of the largest notes", async () => {
    const { env } = environment();
    const response = await route(post("/send", { notes: [], padding: "x".repeat(40 * 3400) }), env);
    expect(response.status).toBe(413);
  });

  it("go only by POST", async () => {
    const { env } = environment();
    const response = await route(new Request(`${ORIGIN}/send`), env);
    expect(response.status).toBe(405);
    expect(response.headers.get("allow")).toBe("POST");
  });
});

describe("gone", () => {
  it("lists and deletes a handle Apple says is Unregistered or a BadDeviceToken", async () => {
    for (const answer of [{ status: 410, reason: "Unregistered" }, { status: 400, reason: "BadDeviceToken" }, { status: 400, reason: "DeviceTokenNotForTopic" }]) {
      const { env, rows } = environment();
      const dead = await register(env, TOKEN);
      const alive = await register(env, OTHER_TOKEN);
      const apple = fakeApple({ [TOKEN]: answer });
      const response = await send(env, [{ handle: dead, sealed: SEALED }, { handle: alive, sealed: SEALED }], apple);
      expect(await gone(response)).toEqual([dead]);
      expect(rows().map((row) => row.handle)).toEqual([alive]);
      expect(apple.calls).toHaveLength(2);
    }
  });

  it("lists a handle the relay doesn't have, without asking Apple", async () => {
    const { env } = environment();
    const handle = await register(env);
    const unknown = "Z".repeat(22);
    const apple = fakeApple();
    const response = await send(env, [{ handle: unknown, sealed: SEALED }, { handle, sealed: SEALED }, { handle: unknown, sealed: SEALED }], apple);
    expect(await gone(response)).toEqual([unknown]);
    expect(apple.calls).toHaveLength(1);
  });

  it("lists a handle once, however many of its notes Apple refused", async () => {
    const { env } = environment();
    const handle = await register(env);
    const apple = fakeApple({ [TOKEN]: { status: 410, reason: "Unregistered" } });
    expect(await gone(await send(env, [{ handle, sealed: SEALED }, { handle, sealed: SEALED }], apple))).toEqual([handle]);
  });

  it("keeps the handle for Apple's other failures", async () => {
    for (const answer of [
      { status: 500, reason: "InternalServerError" }, { status: 503, reason: "ServiceUnavailable" },
      { status: 429, reason: "TooManyRequests" }, { status: 400, reason: "PayloadTooLarge" }, { status: 413, reason: "PayloadTooLarge" },
    ]) {
      const { env, rows } = environment();
      const handle = await register(env);
      expect(await gone(await send(env, [{ handle, sealed: SEALED }], fakeApple({ [TOKEN]: answer })))).toEqual([]);
      expect(rows()).toHaveLength(1);
    }
  });

  it("follows a deleted handle", async () => {
    const { env } = environment();
    const response = await route(post("/handles", { token: TOKEN, env: "sandbox", app: DEV_APP }), env);
    const { handle, secret } = await response.json() as { handle: string; secret: string };
    await route(new Request(`${ORIGIN}/handles/${handle}`, { method: "DELETE", headers: { authorization: `Bearer ${secret}` } }), env);
    const apple = fakeApple();
    expect(await gone(await send(env, [{ handle, sealed: SEALED }], apple))).toEqual([handle]);
    expect(apple.calls).toEqual([]);
  });

  it("doesn't send for an app taken out of APPS since, and doesn't call it gone", async () => {
    const { env, rows } = environment();
    const handle = await register(env, TOKEN, "production", APP);
    env.APPS = DEV_APP;
    const apple = fakeApple();
    expect(await gone(await send(env, [{ handle, sealed: SEALED }], apple))).toEqual([]);
    expect(apple.calls).toEqual([]);
    expect(rows()).toHaveLength(1);
  });
});

describe("failed", () => {
  const failed = async (response: Response) => {
    expect(response.status).toBe(200);
    return (await response.json() as { failed: { handle: string; reason: string }[] }).failed;
  };

  it("is empty when every note reached Apple", async () => {
    const { env } = environment();
    const handle = await register(env);
    expect(await failed(await send(env, [{ handle, sealed: SEALED }]))).toEqual([]);
  });

  it("says why, once per handle: Apple's reason, its status, a handle it never had, the hourly limit, an app taken out", async () => {
    const { env } = environment();
    const bad = await register(env, TOKEN);
    const quiet = await register(env, OTHER_TOKEN);
    const apple = fakeApple({ [TOKEN]: { status: 400, reason: "BadDeviceToken" }, [OTHER_TOKEN]: { status: 500, reason: "" } });
    const unknown = "Z".repeat(22);
    expect(await failed(await send(env, [{ handle: bad, sealed: SEALED }, { handle: bad, sealed: SEALED }, { handle: quiet, sealed: SEALED },
      { handle: unknown, sealed: SEALED }], apple))).toEqual([
      { handle: bad, reason: "BadDeviceToken" }, { handle: quiet, reason: "status-500" }, { handle: unknown, reason: "unknown-handle" },
    ]);

    const limited = await register(env, TOKEN, "sandbox");
    const notes = Array.from({ length: 40 }, () => ({ handle: limited, sealed: SEALED }));
    await send(env, notes, fakeApple());
    expect(await failed(await send(env, notes, fakeApple()))).toEqual([{ handle: limited, reason: "hourly-limit" }]);

    const removed = await register(env, TOKEN, "production", APP);
    env.APPS = DEV_APP;
    expect(await failed(await send(env, [{ handle: removed, sealed: SEALED }], fakeApple()))).toEqual([{ handle: removed, reason: "unknown-app" }]);
  });

  it("says unreachable when Apple doesn't answer", async () => {
    const { env } = environment();
    const handle = await register(env);
    const unreachable = { fetcher: async () => { throw new TypeError("Network connection lost."); }, calls: [] };
    expect(await failed(await send(env, [{ handle, sealed: SEALED }], unreachable))).toEqual([{ handle, reason: "unreachable" }]);
  });
});

describe("the hourly limit", () => {
  it("sends 60 notes an hour to a handle, then drops the rest without calling it gone", async () => {
    const { env } = environment();
    const handle = await register(env);
    const other = await register(env, OTHER_TOKEN);
    const apple = fakeApple();
    const notes = (count: number, to = handle) => Array.from({ length: count }, () => ({ handle: to, sealed: SEALED }));
    expect(await gone(await send(env, notes(40), apple))).toEqual([]);
    expect(await gone(await send(env, notes(25), apple, NOW + 60_000))).toEqual([]);
    expect(apple.calls).toHaveLength(60);
    // Another handle has its own hour.
    expect(await gone(await send(env, [...notes(1), ...notes(1, other)], apple))).toEqual([]);
    expect(apple.calls).toHaveLength(61);
    expect(apple.calls.at(-1)!.url).toContain(OTHER_TOKEN);
  });

  it("starts again with the next hour", async () => {
    const { env, rows } = environment();
    const handle = await register(env);
    const apple = fakeApple();
    const notes = Array.from({ length: 40 }, () => ({ handle, sealed: SEALED }));
    await send(env, notes, apple);
    await send(env, notes, apple);
    expect(apple.calls).toHaveLength(60);
    const nextHour = Math.ceil(NOW / HOUR) * HOUR;
    await send(env, notes.slice(0, 5), apple, nextHour);
    expect(apple.calls).toHaveLength(65);
    expect(rows()[0]).toMatchObject({ hour: nextHour / HOUR, sent: 5 });
  });

  it("counts notes Apple refused for other reasons", async () => {
    const { env, rows } = environment();
    const handle = await register(env);
    await send(env, [{ handle, sealed: SEALED }], fakeApple({ [TOKEN]: { status: 500, reason: "InternalServerError" } }));
    expect(rows()[0]!.sent).toBe(1);
  });
});

describe("the sending domain's limit", () => {
  it("is per Worker zone, from CF-Worker", async () => {
    const { env, senderKeys } = environment({ senders: 2 });
    const from = (zone: string) => send(env, [], fakeApple(), NOW, { "cf-worker": zone, "cf-connecting-ip": "2a06:98c0:3600::103" });
    expect((await from("pine.example.com")).status).toBe(200);
    expect((await from("Pine.Example.com")).status).toBe(200);
    const limited = await from("pine.example.com");
    expect(limited.status).toBe(429);
    expect(limited.headers.get("retry-after")).toBe("60");
    expect((await from("cabin.example.com")).status).toBe(200);
    expect(senderKeys).toEqual(["worker:pine.example.com", "worker:pine.example.com", "worker:pine.example.com", "worker:cabin.example.com"]);
  });

  it("is per address for a server that isn't a Worker", () => {
    const request = (headers: Record<string, string>) => new Request(`${ORIGIN}/send`, { headers });
    expect(sender(request({ "cf-connecting-ip": "203.0.113.9" }))).toBe("ip:203.0.113.9");
    expect(sender(request({ "cf-connecting-ip": "2001:db8:a:b:1:2:3:4" }))).toBe("ip:2001:db8:a:b");
    expect(sender(request({}))).toBe("ip:unknown");
  });

  it("sends nothing once reached", async () => {
    const { env, rows } = environment({ senders: 0 });
    const handle = await register(env);
    const apple = fakeApple();
    expect((await send(env, [{ handle, sealed: SEALED }], apple)).status).toBe(429);
    expect(apple.calls).toEqual([]);
    expect(rows()[0]!.sent).toBe(0);
  });
});

describe("the provider token", () => {
  it("is reused for 40 minutes, then signed again", async () => {
    const { env } = environment();
    const handle = await register(env);
    const apple = fakeApple();
    await send(env, [{ handle, sealed: SEALED }], apple);
    await send(env, [{ handle, sealed: SEALED }], apple, NOW + 39 * 60_000);
    await send(env, [{ handle, sealed: SEALED }], apple, NOW + 40 * 60_000);
    const tokens = apple.calls.map((call) => call.headers.authorization);
    expect(tokens[0]).toBe(tokens[1]);
    expect(tokens[2]).not.toBe(tokens[1]);
    expect(apple.calls[2]!.claims.payload.iat).toBe(NOW / 1000 + 40 * 60);
  });

  it("is signed again after Apple calls it expired or invalid", async () => {
    const { env, rows } = environment();
    const handle = await register(env);
    const old = await makeKey();
    env.APNS_KEY = old.pem;
    // Apple checks with the new key's public half, so the old key's token is refused.
    await send(env, [{ handle, sealed: SEALED }], fakeApple());
    expect(rows()).toHaveLength(1);
    env.APNS_KEY = KEY.pem;
    const apple = fakeApple();
    await send(env, [{ handle, sealed: SEALED }], apple, NOW + 60_000);
    expect(apple.calls[0]!.claims.header).toEqual({ alg: "ES256", kid: KEY_ID });
  });

  it("can come as the bare base64 or with escaped line breaks", async () => {
    for (const form of [KEY.body, KEY.pem.replace(/\n/g, "\\n")]) {
      forgetProviderToken();
      const { env } = environment();
      env.APNS_KEY = form;
      const handle = await register(env);
      const apple = fakeApple();
      await send(env, [{ handle, sealed: SEALED }], apple);
      expect(apple.calls[0]!.claims.payload).toEqual({ iss: TEAM_ID, iat: NOW / 1000 });
    }
  });

  it("drops the notes, keeps the handles, and still answers gone, if the key can't be read", async () => {
    const { env, rows } = environment();
    env.APNS_KEY = "not a key";
    const handle = await register(env);
    const unknown = "Z".repeat(22);
    const apple = fakeApple();
    expect(await gone(await send(env, [{ handle, sealed: SEALED }, { handle: unknown, sealed: SEALED }], apple))).toEqual([unknown]);
    expect(apple.calls).toEqual([]);
    expect(rows()).toHaveLength(1);
    // A good key works at once: a failed signing isn't kept.
    env.APNS_KEY = KEY.pem;
    await send(env, [{ handle, sealed: SEALED }], apple);
    expect(apple.calls).toHaveLength(1);
  });
});
