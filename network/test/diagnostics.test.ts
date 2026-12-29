import assert from "node:assert/strict";
import { describe, test } from "node:test";
import { bob, useCabin } from "./fixtures.ts";

/** Diagnostics (docs/NETWORK.md): kept only by a network deployed with DIAGNOSTICS=on. */

const plain = useCabin();
const keeps = useCabin({ DIAGNOSTICS: "on" });

const kept = async (fixture: typeof plain) =>
  (await fixture.network.sql<{ n: number }>("SELECT (SELECT COUNT(*) FROM app_perf) + (SELECT COUNT(*) FROM app_perf_stacks) + (SELECT COUNT(*) FROM app_errors) AS n"))[0]!.n;

async function send(fixture: typeof plain) {
  const headers = { authorization: `Bearer ${fixture.as(bob).membership.token}`, "content-type": "application/json" };
  const post = async (path: string, body: unknown) => (await fixture.network.fetch(`/api/v1${path}`, { method: "POST", headers, body: JSON.stringify(body) })).status;
  return [
    await post("/perf", { device: "iPhone18,1", samples: [{ metric: "thread_open", link: "wifi", ms: 120 }] }),
    await post("/errors", { message: "The network answered 500.", request: "GET /feed", status: 500 }),
  ];
}

describe("diagnostics", () => {
  test("are neither asked for nor kept by a network that doesn't say it keeps them", async () => {
    assert.equal((await plain.as(bob).network()).diagnostics, undefined);
    assert.deepEqual(await send(plain), [204, 204]);
    const stacks = await plain.network.fetch("/api/v1/perf/stacks", {
      method: "POST", headers: { authorization: `Bearer ${plain.as(bob).membership.token}`, "content-type": "application/json" }, body: "{}",
    });
    assert.equal(stacks.status, 204);
    assert.equal(await kept(plain), 0);
  });

  test("are kept by one that does, which says so", async () => {
    assert.equal((await keeps.as(bob).network()).diagnostics, true);
    assert.deepEqual(await send(keeps), [204, 204]);
    assert.equal(await kept(keeps), 2);
  });
});
