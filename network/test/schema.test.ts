import assert from "node:assert/strict";
import { DatabaseSync } from "node:sqlite";
import { beforeEach, describe, test } from "node:test";
import { LATEST_VERSION, MIGRATIONS, SCHEMA, SCHEMA_VERSION } from "../src/server/migrations.ts";
import { ensureSchema, ensureSchemaWith, resetSchemaForTests } from "../src/server/schema.ts";

/** What the Worker does to a database on an isolate's first request (schema.ts), on SQLite in memory. */

type Database = Parameters<typeof ensureSchema>[0];
type Statement = { sql: string; values: (string | number)[]; bind(...values: (string | number)[]): Statement; first(): Promise<unknown>; run(): Promise<void> };

/** As much of D1 as schema.ts uses. A batch is a transaction, as D1's is. `ran` is every statement, in order. */
class FakeD1 {
  readonly sqlite = new DatabaseSync(":memory:");
  ran: string[] = [];
  batches = 0;
  /** Run once, just before the next batch: another isolate getting there first. */
  before: (() => void) | undefined;

  prepare(sql: string, values: (string | number)[] = []): Statement {
    return {
      sql, values,
      bind: (...bound) => this.prepare(sql, bound),
      first: async () => this.all(sql, values)[0] ?? null,
      run: async () => void this.all(sql, values),
    };
  }

  async batch(statements: Statement[]) {
    this.batches++;
    this.before?.();
    this.before = undefined;
    this.sqlite.exec("BEGIN");
    try {
      const results = statements.map(({ sql, values }) => ({ results: this.all(sql, values) }));
      this.sqlite.exec("COMMIT");
      return results;
    } catch (error) {
      this.sqlite.exec("ROLLBACK");
      throw error;
    }
  }

  all(sql: string, values: (string | number)[] = []) {
    this.ran.push(sql);
    return this.sqlite.prepare(sql).all(...values).map((row) => ({ ...row }));
  }
}

const d1 = (db: FakeD1) => db as unknown as Database;
/** Everything in a database: what made its tables, indexes and triggers, and every row. */
const contents = (db: FakeD1) => {
  const made = db.sqlite.prepare("SELECT type, name, sql FROM sqlite_master ORDER BY type, name").all().map((row) => ({ ...row }));
  const rows = made.filter((row) => row.type === "table").map((row) => db.sqlite.prepare(`SELECT * FROM "${row.name}"`).all().map((each) => ({ ...each })));
  return { made, rows };
};
/** A database at `version`, with the tables of today and a setting, whatever that version had. */
function at(version: number) {
  const db = new FakeD1();
  for (const sql of [...SCHEMA, "CREATE TABLE schema_version (version INTEGER NOT NULL)", `INSERT INTO schema_version VALUES (${version})`,
    "INSERT INTO settings (key, value) VALUES ('name', 'Cabin')"]) db.sqlite.exec(sql);
  return db;
}

beforeEach(resetSchemaForTests);

describe("a new database", () => {
  test("gets everything in one batch, at the latest version", async () => {
    const db = new FakeD1();
    await ensureSchema(d1(db));
    assert.equal(db.batches, 1);
    assert.deepEqual(db.all("SELECT version FROM schema_version"), [{ version: LATEST_VERSION }]);
    assert.deepEqual(db.all("SELECT key, value FROM settings ORDER BY key"), [
      { key: "inbox", value: "0" }, { key: "joins_after", value: "0" }, { key: "profiles", value: "0" },
    ], "every join shows, and the counters start");
    const made = new Set(db.all("SELECT name FROM sqlite_master").map((row) => row.name));
    const named = [...SCHEMA, ...MIGRATIONS.flat()].flatMap((sql) => /^CREATE (?:TABLE|(?:UNIQUE )?INDEX|TRIGGER) (\w+)/.exec(sql)?.[1] ?? []);
    const dropped = new Set(MIGRATIONS.flat().flatMap((sql) => /^DROP (?:TABLE|INDEX|TRIGGER) (\w+)/.exec(sql)?.[1] ?? []));
    assert.ok(named.length > 100);
    assert.deepEqual(named.filter((name) => !made.has(name) && !dropped.has(name)), []);

    db.ran = [];
    await ensureSchema(d1(db));
    assert.deepEqual(db.ran, [], "the isolate doesn't ask again");
  });

  test("is made once when two isolates get there together", async () => {
    const db = new FakeD1();
    db.before = () => {
      for (const sql of [...SCHEMA, ...MIGRATIONS.flat()]) db.sqlite.exec(sql);
      db.sqlite.exec(`INSERT INTO schema_version VALUES (${LATEST_VERSION})`);
    };
    await ensureSchema(d1(db));
    assert.deepEqual(db.all("SELECT version FROM schema_version"), [{ version: LATEST_VERSION }]);
  });
});

describe(`a database at version ${SCHEMA_VERSION}`, () => {
  test("gets only the migrations since", async () => {
    const db = at(SCHEMA_VERSION);
    const before = contents(db);
    await ensureSchema(d1(db));
    assert.deepEqual(db.ran.filter((sql) => !sql.includes("schema_version")), MIGRATIONS.flat());
    assert.deepEqual(db.all("SELECT version FROM schema_version"), [{ version: LATEST_VERSION }]);
    if (MIGRATIONS.length === 0) {
      assert.equal(db.batches, 0);
      assert.deepEqual(contents(db), before);
    }
  });
});

describe("a database from before the schema", () => {
  test("is refused, says why, and is left as it was", async () => {
    for (const version of [1, 45, SCHEMA_VERSION - 1]) {
      const db = at(version);
      const before = contents(db);
      const refused = new RegExp(`at version ${version}, too old for this server to update: it needs version ${SCHEMA_VERSION} or later`);
      await assert.rejects(ensureSchema(d1(db)), refused);
      assert.equal(db.batches, 0);
      // And again, the way a request asks: refusing isn't remembered as done.
      await assert.rejects(ensureSchemaWith(d1(db), d1(db).prepare("SELECT value FROM settings WHERE key = 'admin_fid'")), refused);
      assert.deepEqual(contents(db), before);
    }
  });
});
