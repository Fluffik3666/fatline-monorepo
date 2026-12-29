import assert from "node:assert/strict";
import { test } from "node:test";
import { answered, meter, noTrips } from "../src/server/meter.ts";
import type { Usage } from "../src/server/meter.ts";

type Database = Parameters<typeof meter>[0];

/**
 * The round trips cost.test.ts holds the hot routes to (meter.ts, Trips): every call to D1 is one, a batch
 * one however many statements it has, and calls made before any comes back are waited for together.
 */

/** A database that answers each call a moment later, with no rows. */
const later = <T>(value: T) => new Promise<T>((resolve) => setTimeout(() => resolve(value), 2));
const answer = { results: [], success: true, meta: { rows_read: 1, rows_written: 0 } };
const statement = (): unknown => ({ bind: () => statement(), all: () => later(answer), run: () => later(answer), raw: () => later([]) });
const slow: unknown = {
  prepare: () => statement(),
  batch: (statements: unknown[]) => later(statements.map(() => answer)),
  exec: () => later({ count: 0, duration: 0 }),
};

test("each call is a trip, and a batch is one", async () => {
  const usage: Usage = { read: 0, written: 0, trips: noTrips() };
  const db = meter(slow as Database, usage);
  await db.prepare("SELECT 1").first();
  await db.prepare("SELECT 2").bind(1).all();
  await db.prepare("UPDATE x").run();
  await db.prepare("SELECT 3").raw();
  await db.batch([db.prepare("SELECT 4"), db.prepare("SELECT 5"), db.prepare("SELECT 6")]);
  assert.equal(usage.trips!.calls, 5);
  assert.equal(usage.trips!.waits, 5);
  // Rows are counted as before: one a statement, a batch's three.
  assert.equal(usage.read, 6);
});

test("calls made together are waited for once", async () => {
  const usage: Usage = { read: 0, written: 0, trips: noTrips() };
  const db = meter(slow as Database, usage);
  await db.prepare("SELECT 1").first();
  // Three at once, one of which waits for a fourth after it.
  await Promise.all([
    db.prepare("SELECT 2").all(),
    db.batch([db.prepare("SELECT 3"), db.prepare("SELECT 4")]),
    (async () => {
      await db.prepare("SELECT 5").all();
      await db.prepare("SELECT 6").all();
    })(),
  ]);
  await db.prepare("SELECT 7").first();
  assert.equal(usage.trips!.calls, 6);
  assert.equal(usage.trips!.waits, 4);
});

test("a meter without trips counts rows alone", async () => {
  const usage: Usage = { read: 0, written: 0 };
  await meter(slow as Database, usage).prepare("SELECT 1").all();
  assert.deepEqual(usage, { read: 1, written: 0 });
});

test("calls after the answer is ready are counted, not waited for", async () => {
  const usage: Usage = { read: 0, written: 0, trips: noTrips() };
  const db = meter(slow as Database, usage);
  await db.prepare("SELECT 1").first();
  await db.prepare("SELECT 2").first();
  // A read's daily count, which production sends after answering (index.ts).
  answered(db);
  await db.batch([db.prepare("INSERT 1"), db.prepare("INSERT 2")]);
  assert.equal(usage.trips!.calls, 3);
  assert.equal(usage.trips!.waits, 2);
  // D1 itself, unmetered, has nothing to mark.
  answered(slow as Database);
});
