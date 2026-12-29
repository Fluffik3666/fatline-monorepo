import worker, { LobbyHub as ProdLobbyHub } from "../src/server/index.ts";
import { resetClaimedForTests } from "../src/server/env.ts";
import type { Env } from "../src/server/env.ts";
import { resetLegacyIconsForTests } from "../src/server/icon.ts";
import { resetMediaSecretsForTests } from "../src/server/media.ts";
import { ensureSchema, resetSchemaForTests } from "../src/server/schema.ts";
import { resetRecentThreadsForTests } from "../src/server/posts.ts";
import { FakeAccount } from "./fake-account.ts";

/**
 * Test-only Worker entrypoint for the warm Miniflare pool.
 * Never bundled into production (wrangler.jsonc points at src/server/index.ts).
 *
 * Isolates leased tests on one long-lived workerd isolate by:
 * - bumping `epoch` on every POST /__test/reset,
 * - overriding string env vars via `activeVars`,
 * - wrapping `env.DB` in a fresh Proxy per epoch (invalidating what's cached by it),
 * - prefixing Durable Object names with `${epoch}:` and epoch-guarding DO callbacks,
 * - clearing the module-level caches, D1 tables, and R2 objects.
 */

const realDateNow = Date.now.bind(Date);
let clockOffsetMs = 0;
Date.now = () => realDateNow() + clockOffsetMs;

let activeVars: Record<string, string> = {};
let epoch = 0;
/** The account service's stand-in, for a network started with `FATLINE_ACCOUNT` set, on or off. */
let account = new FakeAccount();

let cachedDbProxy: D1Database | undefined;
let cachedDbRaw: D1Database | undefined;
let cachedDbEpoch = -1;

/** One fresh D1 Proxy per epoch so what's cached by it resets across tests without breaking per-test caching. */
function proxiedDB(raw: D1Database): D1Database {
  if (cachedDbProxy && cachedDbRaw === raw && cachedDbEpoch === epoch) return cachedDbProxy;
  cachedDbRaw = raw;
  cachedDbEpoch = epoch;
  cachedDbProxy = new Proxy(raw, {
    get(target, prop) {
      const value = Reflect.get(target, prop, target);
      return typeof value === "function" ? value.bind(target) : value;
    },
  });
  return cachedDbProxy;
}

/** Prefixes DO names with `${epoch}:` so each leased test gets brand-new empty DO instances in 0 ms. */
function wrapDO<T extends object>(namespace: T | undefined): T | undefined {
  if (!namespace) return namespace;
  return new Proxy(namespace, {
    get(target, prop) {
      if (prop === "idFromName") {
        const original = Reflect.get(target, prop, target) as (name: string) => DurableObjectId;
        return (name: string) => original.call(target, `${epoch}:${name}`);
      }
      const value = Reflect.get(target, prop, target);
      return typeof value === "function" ? value.bind(target) : value;
    },
  });
}

function makeProxiedEnv(rawEnv: Env): Env {
  return {
    ...rawEnv,
    ...activeVars,
    DB: proxiedDB(rawEnv.DB),
    LOBBY_HUB: wrapDO(rawEnv.LOBBY_HUB),
    ...(activeVars.FATLINE_ACCOUNT === undefined ? {} : { ACCOUNT: account }),
  };
}

export class LobbyHub extends ProdLobbyHub {
  private readonly doEpoch: number;

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, makeProxiedEnv(env));
    this.doEpoch = epoch;
  }

  override async webSocketClose(socket: WebSocket, code: number): Promise<void> {
    if (this.doEpoch !== epoch) return;
    return super.webSocketClose(socket, code);
  }

  override async webSocketError(socket: WebSocket): Promise<void> {
    if (this.doEpoch !== epoch) return;
    return super.webSocketError(socket);
  }
}

function quoteIdent(name: string): string {
  return `"${name.replaceAll('"', '""')}"`;
}

function sqlLiteral(value: unknown): string {
  if (value === null || value === undefined) return "NULL";
  if (typeof value === "number") return Number.isFinite(value) ? String(value) : "NULL";
  if (typeof value === "boolean") return value ? "1" : "0";
  if (typeof value === "string") return `'${value.replaceAll("'", "''")}'`;
  if (value instanceof Uint8Array || Array.isArray(value)) {
    const bytes = value instanceof Uint8Array ? value : Uint8Array.from(value as number[]);
    let hex = "";
    for (const byte of bytes) hex += byte.toString(16).padStart(2, "0");
    return `X'${hex}'`;
  }
  return `'${String(value).replaceAll("'", "''")}'`;
}

async function resetSlot(env: Env, body: { vars?: Record<string, string>; sql?: string[] }): Promise<void> {
  epoch += 1;
  clockOffsetMs = 0;
  activeVars = body.vars ?? {};
  account = new FakeAccount();
  resetClaimedForTests();
  resetSchemaForTests();
  resetMediaSecretsForTests();
  resetLegacyIconsForTests();
  resetRecentThreadsForTests();

  const proxied = makeProxiedEnv(env);

  const tables = await env.DB
    .prepare("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE '_cf_%'")
    .all<{ name: string }>();
  const hasSeq = await env.DB
    .prepare("SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'sqlite_sequence'")
    .first<{ name: string }>();

  const drops = tables.results.map((row) => env.DB.prepare(`DROP TABLE IF EXISTS ${quoteIdent(row.name)}`));
  if (hasSeq) drops.push(env.DB.prepare("DELETE FROM sqlite_sequence"));
  if (drops.length > 0) await env.DB.batch(drops);

  await ensureSchema(proxied.DB);

  if (body.sql && body.sql.length > 0) {
    await proxied.DB.batch(body.sql.map((statement) => proxied.DB.prepare(statement)));
  }

  if (env.MEDIA) {
    let cursor: string | undefined;
    do {
      const listed = await env.MEDIA.list(cursor ? { cursor } : undefined);
      if (listed.objects.length > 0) {
        await env.MEDIA.delete(listed.objects.map((object) => object.key));
      }
      cursor = listed.truncated ? listed.cursor : undefined;
    } while (cursor);
  }
}

async function dumpDatabase(db: D1Database): Promise<string[]> {
  const tables = await db
    .prepare("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE '_cf_%' AND name != 'schema_version' ORDER BY name")
    .all<{ name: string }>();

  const sql: string[] = [];
  for (const { name } of tables.results) {
    const { results } = await db.prepare(`SELECT * FROM ${quoteIdent(name)}`).all<Record<string, unknown>>();
    if (results.length === 0) continue;
    if (name === "settings") sql.push(`DELETE FROM ${quoteIdent(name)}`);
    const columns = Object.keys(results[0]!);
    const columnList = columns.map(quoteIdent).join(", ");
    for (const row of results) {
      const values = columns.map((column) => sqlLiteral(row[column])).join(", ");
      sql.push(`INSERT OR REPLACE INTO ${quoteIdent(name)} (${columnList}) VALUES (${values})`);
    }
  }

  const hasSeq = await db
    .prepare("SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'sqlite_sequence'")
    .first<{ name: string }>();
  if (hasSeq) {
    const seqRows = await db.prepare("SELECT name, seq FROM sqlite_sequence").all<{ name: string; seq: number }>();
    if (seqRows.results.length > 0) {
      sql.push("DELETE FROM sqlite_sequence");
      for (const row of seqRows.results) {
        sql.push(`INSERT INTO sqlite_sequence (name, seq) VALUES (${sqlLiteral(row.name)}, ${sqlLiteral(row.seq)})`);
      }
    }
  }
  return sql;
}

function trackWaitUntil(ctx: ExecutionContext, pending: Promise<unknown>[]): ExecutionContext {
  return new Proxy(ctx, {
    get(target, prop) {
      if (prop === "waitUntil") {
        return (promise: Promise<unknown>) => {
          pending.push(promise);
          target.waitUntil(promise);
        };
      }
      const value = Reflect.get(target, prop, target);
      return typeof value === "function" ? value.bind(target) : value;
    },
  });
}

async function flushWaitUntil(pending: Promise<unknown>[]): Promise<void> {
  while (pending.length > 0) {
    const batch = pending.splice(0);
    await Promise.allSettled(batch);
  }
}

export default {
  async fetch(request: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
    const url = new URL(request.url);
    if (url.pathname === "/__test/reset" && request.method === "POST") {
      const body = (await request.json().catch(() => ({}))) as { vars?: Record<string, string>; sql?: string[] };
      await resetSlot(env, body);
      return new Response(null, { status: 200 });
    }
    if (url.pathname === "/__test/clock" && request.method === "POST") {
      const body = (await request.json().catch(() => ({}))) as { advance?: number; reset?: boolean };
      if (body.reset) clockOffsetMs = 0;
      if (typeof body.advance === "number" && Number.isFinite(body.advance)) {
        clockOffsetMs += Math.round(body.advance * 1000);
      }
      return Response.json({ now: Math.floor(Date.now() / 1000), offsetSeconds: clockOffsetMs / 1000 });
    }
    if (url.pathname === "/__test/sql" && request.method === "POST") {
      const { results } = await env.DB.prepare(await request.text()).all();
      return Response.json(results);
    }
    // What the network told the account service, and what it should answer next.
    if (url.pathname === "/__test/account") {
      const body = (await request.json().catch(() => ({}))) as { failing?: string | null; pass?: [string, string, string | null, string?]; vars?: Record<string, string> };
      if (body.failing !== undefined) account.failing = body.failing;
      if (body.vars) activeVars = { ...activeVars, ...body.vars };
      const pass = body.pass ? account.givePass(...body.pass) : undefined;
      return Response.json({ calls: account.calls.splice(0), members: account.members, pass });
    }
    if (url.pathname === "/__test/dump" && request.method === "GET") {
      const sql = await dumpDatabase(env.DB);
      return Response.json({ sql });
    }
    if (url.pathname === "/cdn-cgi/local/scheduled") {
      const cron = url.searchParams.get("cron") ?? "0 * * * *";
      const scheduledTime = Number(url.searchParams.get("time")) || Date.now();
      const pending: Promise<unknown>[] = [];
      await worker.scheduled({ cron, scheduledTime, noRetry() {} }, makeProxiedEnv(env), trackWaitUntil(ctx, pending));
      await flushWaitUntil(pending);
      return new Response(null, { status: 200 });
    }
    const pending: Promise<unknown>[] = [];
    const response = await worker.fetch(request, makeProxiedEnv(env), trackWaitUntil(ctx, pending));
    if (response.status !== 101) {
      await flushWaitUntil(pending);
    }
    return response;
  },

  async scheduled(controller: ScheduledController, env: Env, ctx: ExecutionContext): Promise<void> {
    return worker.scheduled(controller, makeProxiedEnv(env), ctx);
  },
} satisfies ExportedHandler<Env>;
