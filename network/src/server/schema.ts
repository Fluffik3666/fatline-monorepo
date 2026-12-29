import { LATEST_VERSION, MIGRATIONS, SCHEMA, SCHEMA_VERSION } from "./migrations.ts";

/**
 * Whether this isolate has seen the database at the latest version. Nothing clears it but a new isolate.
 * It keeps the answer, never the work in flight: a promise one request starts dies with that request if
 * its app gives up, and never settles, so every later request that waited on it would fail. Requests at
 * once on a new isolate each check; `migrate` copes with two migrating together. Keep it this way for
 * anything else isolates remember: share what's finished, not what's running.
 */
let migrated = false;

/** Test-only reset for the warm Miniflare pool; never imported by index.ts (tree-shaken in production). */
export function resetSchemaForTests() {
  migrated = false;
}

/** Makes a new database's tables, or brings an older one up to date (migrations.ts), once per isolate. */
export async function ensureSchema(db: D1Database): Promise<void> {
  if (migrated) return;
  await migrate(db);
  migrated = true;
}

/**
 * `ensureSchema`, and on a new isolate `also` read in the same round trip, as long as the database is at
 * the latest version (all but the first request after a deploy that changes it). `also`'s rows, or null
 * when they weren't read and the caller reads them itself.
 */
export async function ensureSchemaWith<Row>(db: D1Database, also: D1PreparedStatement): Promise<Row[] | null> {
  if (migrated) return null;
  try {
    const [version, rows] = await db.batch([db.prepare("SELECT version FROM schema_version"), also]);
    if (((version!.results[0] as { version?: number } | undefined)?.version ?? 0) >= LATEST_VERSION) {
      migrated = true;
      return rows!.results as Row[];
    }
  } catch {
    // A new database, or one a migration hasn't reached yet: the way below makes it ready.
  }
  await ensureSchema(db);
  return null;
}

/** The database's version, 0 for a new one. */
async function currentVersion(db: D1Database) {
  try {
    const row = await db.prepare("SELECT version FROM schema_version").first<{ version: number }>();
    return row?.version ?? 0;
  } catch {
    await db.prepare("CREATE TABLE IF NOT EXISTS schema_version (version INTEGER NOT NULL)").run();
    const row = await db.prepare("SELECT version FROM schema_version").first<{ version: number }>();
    return row?.version ?? 0;
  }
}

async function migrate(db: D1Database) {
  const version = await currentVersion(db);
  if (version >= LATEST_VERSION) return;
  if (version > 0 && version < SCHEMA_VERSION) {
    throw new Error(`This database is at version ${version}, too old for this server to update: it needs version ${SCHEMA_VERSION} or later, or a new, empty database. Nothing in it was changed.`);
  }
  const missing = version === 0 ? [...SCHEMA, ...MIGRATIONS.flat()] : MIGRATIONS.slice(version - SCHEMA_VERSION).flat();
  const statements = missing.map((sql) => db.prepare(sql));
  statements.push(db.prepare("DELETE FROM schema_version"), db.prepare("INSERT INTO schema_version (version) VALUES (?)").bind(LATEST_VERSION));
  try {
    await db.batch(statements);
  } catch (error) {
    // Another isolate may have migrated at the same moment.
    if ((await currentVersion(db)) < LATEST_VERSION) throw error;
  }
}
