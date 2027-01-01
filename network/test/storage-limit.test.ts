import assert from "node:assert/strict";
import { describe, test } from "node:test";
import { plainPNG } from "../client/local.ts";
import { storageLimit } from "../src/protocol/storage-limit.ts";
import { alice, bob, now, rejects, useCabin } from "./fixtures.ts";

/** STORAGE_LIMIT_GB (storage.ts), here 100 kB. */
const fixture = useCabin({ STORAGE_LIMIT_GB: "0.0001" });
const { as } = fixture;
const bytes = (size: number) => crypto.getRandomValues(new Uint8Array(size));
const file = (size: number) => { const all = new Uint8Array(size); for (let at = 0; at < size; at += 65536) all.set(bytes(Math.min(65536, size - at)), at); return all; };

describe("a limit on storage", () => {
  test("is read as GB, and anything else is none", () => {
    assert.equal(storageLimit("10"), 10_000_000_000);
    assert.equal(storageLimit("9.8"), 9_800_000_000);
    for (const text of [undefined, "", "none", "-1", "1e9", "10GB"]) assert.equal(storageLimit(text), null);
  });

  test("holds when uploads come together, and not a byte past it", async () => {
    const results = await Promise.allSettled(Array.from({ length: 8 }, () => as(bob).putChatFile(file(30_000), 3600)));
    assert.equal(results.filter((result) => result.status === "fulfilled").length, 3, "three of 30 kB fit in 100");
    await rejects(as(alice).putChatFile(file(10_001), 3600), 507, /full/);
    assert.ok(await as(alice).putChatFile(file(10_000), 3600), "exactly the rest fits");
    await rejects(as(alice).putChatFile(file(29), 3600), 507);
  });

  test("covers pictures and backups too", async () => {
    await rejects(as(alice).uploadImage(plainPNG(64, 64, [1, 2, 3]), "image/png"), 507, /full/);
    await rejects(as(alice).putChatBackup(file(500)), 507);
  });

  test("gives room back as files go", async () => {
    await fixture.network.runHourly(now() + 3700);
    await as(bob).signIn();
    await as(alice).signIn();
    assert.ok(await as(bob).putChatFile(file(90_000)));
    await rejects(as(bob).putChatFile(file(20_000)), 507);
  });

  test("counts a backup that takes another's place once", async () => {
    await as(alice).putChatBackup(file(4_000));
    await rejects(as(alice).putChatBackup(file(7_000)), 507);
    assert.equal((await as(alice).chatBytes()).length, 4_000, "the one there stays whole");
  });
});
