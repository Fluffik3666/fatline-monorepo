import { describe, expect, it } from "vitest";
import worker, { route } from "../src/index";
import { insecure, secured } from "../src/http";
import { DEV_APP, environment, ORIGIN, post, TOKEN } from "./helpers";

const DAY = 86_400 * 1000;
const NOW = Date.UTC(2026, 10, 19, 5, 23);

const scheduled = (env: ReturnType<typeof environment>["env"], scheduledTime: number) =>
  worker.scheduled({ scheduledTime, cron: "23 5 * * *", noRetry() {} } as ScheduledController, env);

describe("the daily cleanup", () => {
  it("deletes handles unused for 60 days and keeps the rest", async () => {
    const { env, rows } = environment();
    const register = async (nowMs: number) => {
      const response = await route(post("/handles", { token: TOKEN, env: "sandbox", app: DEV_APP }), env, { nowMs });
      return (await response.json() as { handle: string }).handle;
    };
    await register(NOW - 61 * DAY);
    const edge = await register(NOW - 60 * DAY);
    const recent = await register(NOW - 59 * DAY);
    await scheduled(env, NOW);
    expect(rows().map((row) => row.handle).sort()).toEqual([edge, recent].sort());
  });

  it("counts a send as use", async () => {
    const { env, rows } = environment();
    const response = await route(post("/handles", { token: TOKEN, env: "sandbox", app: DEV_APP }), env, { nowMs: NOW - 90 * DAY });
    const { handle } = await response.json() as { handle: string };
    const apple = async () => new Response(null, { status: 200 });
    await route(post("/send", { notes: [{ handle, sealed: "c2VhbGVk" }] }), env, { apple, nowMs: NOW - 10 * DAY });
    await scheduled(env, NOW);
    expect(rows()).toHaveLength(1);
  });
});

describe("HTTPS", () => {
  it("refuses plain HTTP before anything else, except on this computer", async () => {
    const { env } = environment();
    const response = await worker.fetch(new Request("http://push.example.com/send", { method: "POST" }), env);
    expect(response.status).toBe(403);
    expect(insecure(new Request("http://localhost:8787/send"))).toBeNull();
    expect(insecure(new Request("http://127.0.0.1:8787/send"))).toBeNull();
  });

  it("tells browsers to stay on HTTPS", async () => {
    const answer = secured(new Request(`${ORIGIN}/send`), new Response(null, { status: 204 }));
    expect(answer.headers.get("strict-transport-security")).toBe("max-age=31536000");
  });
});

describe("the Worker", () => {
  it("answers 404 off its routes", async () => {
    const { env } = environment();
    for (const path of ["/", "/send/", "/handles/a/b", "/v1/send"]) {
      expect((await worker.fetch(new Request(ORIGIN + path, { method: "POST" }), env)).status).toBe(404);
    }
  });

  it("answers 500 without details when something breaks", async () => {
    const { env } = environment();
    env.DB = { prepare() { throw new Error("D1 is down"); } } as unknown as D1Database;
    const response = await worker.fetch(post("/handles", { token: TOKEN, env: "sandbox", app: DEV_APP }), env);
    expect(response.status).toBe(500);
    expect(await response.json()).toEqual({ message: "Something went wrong." });
  });

  it("doesn't let pages read its answers", async () => {
    const { env } = environment();
    const response = await worker.fetch(post("/send", { notes: [] }, { origin: "https://evil.example.com" }), env);
    expect(response.headers.get("access-control-allow-origin")).toBeNull();
    expect(response.headers.get("cache-control")).toBe("no-store");
  });
});
