import assert from "node:assert/strict";
import { test } from "node:test";
import type { Context } from "../src/server/env.ts";
import { linkSecret } from "../src/server/media.ts";
import { LATEST_VERSION } from "../src/server/migrations.ts";
import { ensureSchema, ensureSchemaWith, resetSchemaForTests } from "../src/server/schema.ts";

type Database = Parameters<typeof ensureSchema>[0];

/**
 * What an isolate remembers between requests is what's finished, never work in flight: a request an app
 * drops may never settle, and every later one that waited on it would fail (schema.ts).
 */

/** A database whose reads never answer, as one started by a request that's gone. */
const stalled = { prepare: () => ({ bind: () => stalled.prepare(), first: () => new Promise(() => {}), run: () => new Promise(() => {}) }) };

const within = <T>(work: Promise<T>) =>
  Promise.race([work, new Promise<never>((_, reject) => setTimeout(() => reject(new Error("waited on another request's work")), 500))]);

test("a schema check that never finishes doesn't hold up the next request", async () => {
  void ensureSchema(stalled as unknown as Database);
  const current = { prepare: () => ({ first: async () => ({ version: LATEST_VERSION }) }) };
  await within(ensureSchema(current as unknown as Database));
  // Once one finished, the isolate doesn't ask again.
  await within(ensureSchema(stalled as unknown as Database));
});

test("a secret read that never finishes doesn't hold up the next request", async () => {
  const context = (db: unknown) => ({ host: "cabin.example", env: {}, db }) as unknown as Context;
  void linkSecret(context(stalled));
  const kept = { prepare: () => ({ first: async () => ({ value: "kept-secret" }) }) };
  assert.deepEqual(await within(linkSecret(context(kept))), new TextEncoder().encode("kept-secret"));
  assert.deepEqual(await within(linkSecret(context(stalled))), new TextEncoder().encode("kept-secret"));
});

test("a new isolate checks its schema and reads the admin in one round trip", async () => {
  resetSchemaForTests();
  let batches = 0;
  const statementFor = (sql: string) => ({ sql, bind: () => statementFor(sql), first: async () => ({ version: LATEST_VERSION }) });
  const current = {
    prepare: (sql: string) => statementFor(sql),
    batch: async (statements: { sql: string }[]) => {
      batches += 1;
      return statements.map((each) => ({ results: each.sql.includes("schema_version") ? [{ version: LATEST_VERSION }] : [{ value: "7" }] }));
    },
  };
  const db = current as unknown as Database;
  assert.deepEqual(await ensureSchemaWith(db, db.prepare("SELECT value FROM settings WHERE key = 'admin_fid'")), [{ value: "7" }]);
  assert.equal(batches, 1);
  // Checked now: nothing more is read, and the caller reads its row itself if it needs it.
  assert.equal(await ensureSchemaWith(db, db.prepare("SELECT 1")), null);
  assert.equal(batches, 1);
});

test("a database a migration hasn't reached takes the usual way", async () => {
  resetSchemaForTests();
  const failing = {
    prepare: (sql: string) => ({ sql, bind: () => failing.prepare(sql), first: async () => ({ version: LATEST_VERSION }) }),
    batch: async () => {
      throw new Error("no such table: settings");
    },
  };
  const db = failing as unknown as Database;
  assert.equal(await within(ensureSchemaWith(db, db.prepare("SELECT 1"))), null);
  // ensureSchema finished it, so the isolate doesn't ask again.
  assert.equal(await ensureSchemaWith(stalled as unknown as Database, db.prepare("SELECT 1")), null);
});
