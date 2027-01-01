import { beforeEach, describe, expect, it, vi } from "vitest";
import { approvedNetworks, zoneApproved } from "../src/approved";
import { forgetProviderToken } from "../src/apns";
import worker, { route, type Env } from "../src/index";
import { DEV_APP, environment, fakeApple, ORIGIN, post, SEALED, TOKEN } from "./helpers";

const NOW = Date.UTC(2026, 11, 31, 12);
const DAY = Math.floor(NOW / 86_400_000);
const LIST = "*.fatline.tech, book.example.com";

beforeEach(() => forgetProviderToken());

async function register(env: Env) {
  const response = await route(post("/handles", { token: TOKEN, env: "sandbox", app: DEV_APP }), env, { nowMs: NOW });
  return (await response.json() as { handle: string }).handle;
}

/** One note to a new handle from `zone`: the answer, what reached Apple, and what was counted. */
async function from(zone: string | null, options: Parameters<typeof environment>[0], path = "/send") {
  const { env, sqlite, rows } = environment(options);
  const handle = await register(env);
  const apple = fakeApple();
  const headers = { "cf-connecting-ip": "2a06:98c0:3600::103", ...(zone === null ? {} : { "cf-worker": zone }) };
  const response = await route(post(path, { notes: [{ handle, sealed: SEALED }] }, headers), env, { apple: apple.fetcher, nowMs: NOW });
  return { status: response.status, body: await response.json(), calls: apple.calls.length, handles: rows(), senders: sqlite.prepare("SELECT * FROM senders").all() };
}

const list = async (approved?: string, method = "GET") => {
  const { env } = environment(approved === undefined ? {} : { approved });
  return worker.fetch(new Request(`${ORIGIN}/networks`, { method }), env);
};

describe("who may send", () => {
  it("is anyone, uncounted, unless the relay says otherwise", async () => {
    for (const options of [{}, { approval: "off", approved: LIST }]) {
      expect(await from("stranger.example.org", options)).toMatchObject({ status: 200, calls: 1, senders: [] });
    }
  });

  it("is still anyone while watching, and each is counted", async () => {
    const watch = { approval: "watch", approved: LIST };
    expect(await from("stranger.example.org", watch)).toMatchObject({ status: 200, calls: 1, senders: [{ sender: "stranger.example.org", day: DAY, approved: 0, calls: 1, notes: 1 }] });
    expect(await from("Fatline.tech", watch)).toMatchObject({ status: 200, calls: 1, senders: [{ sender: "fatline.tech", approved: 1 }] });
  });

  it("is only approved networks once on, on both routes", async () => {
    const on = { approval: "on", approved: LIST };
    for (const path of ["/send", "/quiet"]) {
      expect(await from("fatline.tech", on, path)).toMatchObject({ status: 200, calls: 1 });
      expect(await from("example.com", on, path)).toMatchObject({ status: 200, calls: 1 });
      const refused = await from("stranger.example.org", on, path);
      expect(refused).toMatchObject({ status: 403, calls: 0, body: { message: "This relay doesn't send for this network." }, senders: [{ approved: 0 }] });
      // The device is still there for when the network is approved, and nothing counted against it.
      expect(refused.handles).toMatchObject([{ sent: 0 }]);
    }
  });

  it("is nobody that isn't a Worker, and no address is kept", async () => {
    expect(await from(null, { approval: "on", approved: LIST })).toMatchObject({ status: 403, calls: 0, senders: [{ sender: "not-a-worker", approved: 0 }] });
  });

  it("doesn't wait on the count", async () => {
    const quiet = vi.spyOn(console, "error").mockImplementation(() => {});
    const { env, sqlite } = environment({ approval: "on", approved: LIST });
    const handle = await register(env);
    sqlite.exec("DROP TABLE senders");
    const apple = fakeApple();
    const response = await route(post("/send", { notes: [{ handle, sealed: SEALED }] }, { "cf-worker": "fatline.tech" }), env, { apple: apple.fetcher, nowMs: NOW });
    expect([response.status, apple.calls.length]).toEqual([200, 1]);
    quiet.mockRestore();
  });

  it("stops rather than guesses at a setting it can't read", async () => {
    await expect(from("fatline.tech", { approval: "yes", approved: LIST })).rejects.toThrow(/APPROVAL/);
    await expect(from("fatline.tech", { approval: "on", approved: "https://book.example.com" })).rejects.toThrow(/APPROVED_NETWORKS/);
  });

  it("goes on sending while watching with a list it can't read", async () => {
    const quiet = vi.spyOn(console, "error").mockImplementation(() => {});
    expect(await from("fatline.tech", { approval: "watch", approved: "*.workers.dev" })).toMatchObject({ status: 200, calls: 1, senders: [{ approved: 0 }] });
    quiet.mockRestore();
  });
});

describe("a sender's domain", () => {
  const networks = approvedNetworks(LIST);
  it("matches whole names only", () => {
    for (const zone of ["fatline.tech", "example.com", "book.example.com"]) expect(zoneApproved(zone, networks), zone).toBe(true);
    for (const zone of ["notfatline.tech", "fatline.tech.example.org", "tech", "com", "", "ample.com", "shelf.book.example.com", "example.org"]) expect(zoneApproved(zone, networks), zone).toBe(false);
  });

  it("may be a zone of its own under a whole domain, and not under one address", () => {
    expect(zoneApproved("eu.fatline.tech", networks)).toBe(true);
    expect(zoneApproved("eu.notfatline.tech", networks)).toBe(false);
    expect(zoneApproved("eu.book.example.com", networks)).toBe(false);
  });

  it("is never one that strangers share", () => {
    expect(zoneApproved("workers.dev", ["club.you.workers.dev"])).toBe(false);
    expect(() => approvedNetworks("*.workers.dev")).toThrow();
  });
});

describe("GET /networks", () => {
  it("answers each address hashed, and leaves out the app's own domain", async () => {
    const response = await list(`${LIST},Book.example.com`);
    expect(response.status).toBe(200);
    // The app's tests use the same address and hash.
    expect(await response.json()).toEqual({ networks: ["94c17d4ad30e7736909d7ef11a5096a4b584a76708e9aa80d4a502e35f0bca7a"] });
  });

  it("is empty with none, and an error rather than empty when it can't be read", async () => {
    expect(await (await list()).json()).toEqual({ networks: [] });
    const quiet = vi.spyOn(console, "error").mockImplementation(() => {});
    expect((await list("not an address")).status).toBe(500);
    quiet.mockRestore();
  });

  it("takes nothing but GET", async () => {
    expect((await list("", "POST")).status).toBe(405);
  });
});

it("senders' counts add up through a day and go after 30", async () => {
  const { env, sqlite } = environment({ approval: "watch", approved: LIST });
  const send = (nowMs: number) => route(post("/send", { notes: [] }, { "cf-worker": "fatline.tech" }), env, { nowMs });
  await send(NOW - 31 * 86_400_000);
  await send(NOW - 30 * 86_400_000);
  await send(NOW);
  await send(NOW);
  await worker.scheduled({ scheduledTime: NOW, cron: "", noRetry() {} } as ScheduledController, env);
  expect(sqlite.prepare("SELECT day, calls FROM senders ORDER BY day").all()).toEqual([{ day: DAY - 30, calls: 1 }, { day: DAY, calls: 2 }]);
});
