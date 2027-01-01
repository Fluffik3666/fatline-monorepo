import { readdirSync, readFileSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import { SoftPasskey, type Bend } from "../../network/client/passkey.ts";
import { fromBase64url } from "../../network/src/protocol/base64url.ts";
import { route } from "../src/app.ts";
import type { Env } from "../src/env.ts";
import { Networks } from "../src/index.ts";

export const LOUNGE = "lounge.example.com";
export const CLUB = "club.example.com";
export const APP = "https://fatline.tech";
export const RP = "fatline.tech";
export const KEY = "ab".repeat(32);
export const OTHER_KEY = "cd".repeat(32);

const MIGRATIONS = new URL("../migrations/", import.meta.url);

/** D1 on Node's SQLite, with every migration applied (push/test/helpers.ts). */
class Statement {
  constructor(private db: DatabaseSync, private sql: string, private parameters: unknown[] = []) {}

  bind(...parameters: unknown[]) {
    return new Statement(this.db, this.sql, parameters);
  }

  result() {
    const results = this.db.prepare(this.sql).all(...this.parameters);
    const changes = Number(this.db.prepare("SELECT changes() AS changes").all()[0]!.changes);
    return { results, success: true, meta: { changes } };
  }

  async first(column?: string) {
    const row = this.result().results[0];
    return row ? (column ? row[column] : row) : null;
  }

  async all() {
    return this.result();
  }

  async run() {
    return this.result();
  }
}

function fakeD1() {
  const sqlite = new DatabaseSync(":memory:");
  for (const file of readdirSync(MIGRATIONS).filter((name) => name.endsWith(".sql")).sort()) {
    sqlite.exec(readFileSync(new URL(file, MIGRATIONS), "utf8"));
  }
  const db = {
    prepare: (sql: string) => new Statement(sqlite, sql),
    /** One transaction, in order, as D1 runs a batch. */
    async batch(statements: Statement[]) {
      sqlite.exec("BEGIN");
      try {
        const results = statements.map((statement) => statement.result());
        sqlite.exec("COMMIT");
        return results;
      } catch (error) {
        sqlite.exec("ROLLBACK");
        throw error;
      }
    },
  };
  return { db: db as unknown as D1Database, sqlite };
}

function fakeLimiter(limit: number) {
  const counts = new Map<string, number>();
  const limiter = {
    async limit({ key }: { key: string }) {
      counts.set(key, (counts.get(key) ?? 0) + 1);
      return { success: counts.get(key)! <= limit };
    },
  };
  return { limiter: limiter as unknown as RateLimit, counts };
}

export function service(options: { unsigned?: number; session?: number; passes?: number; creates?: number; clear?: string; signal?: string; secret?: string } = {}) {
  const { db, sqlite } = fakeD1();
  const unsigned = fakeLimiter(options.unsigned ?? 1000);
  const session = fakeLimiter(options.session ?? 1000);
  const env: Env = {
    DB: db,
    CHALLENGE_SECRET: options.secret ?? "a test secret, thirty-two characters or more",
    SIGNAL_UNKNOWN: options.signal ?? "on",
    ...(options.clear === undefined ? {} : { CLEAR_UNUSED: options.clear }),
    UNSIGNED: unsigned.limiter,
    SESSION: session.limiter,
    PASSES: fakeLimiter(options.passes ?? 1000).limiter,
    CREATES: fakeLimiter(options.creates ?? 1000).limiter,
  };
  return {
    env, sqlite, unsigned: unsigned.counts, session: session.counts,
    rows: (table: string) => sqlite.prepare(`SELECT * FROM ${table}`).all(),
    /** The entrypoint as the network at `host` reaches it. */
    network: (host?: string) => new Networks({ props: { host } } as never, env),
  };
}
export type Service = ReturnType<typeof service>;

const bytes = (text: string) => fromBase64url(text)!;

/** Someone on a network's page makes a Fatline passkey. */
export async function makeOn(s: Service, host: string, name = "ada", bend: Bend = {}, deviceKey = KEY) {
  const options = await s.network(host).createOptions(deviceKey, name);
  const { passkey, response } = SoftPasskey.make(
    { rpId: options.rp.id, origin: `https://${host}`, challenge: bytes(options.challenge), userId: bytes(options.user.id) }, bend);
  const send = () => s.network(host).create(deviceKey, options.account, name, response);
  return { options, passkey, response, send };
}

/** Someone uses it on a network's page. */
export async function useOn(s: Service, host: string, passkey: SoftPasskey, purpose = "signin", bend: Bend = {}, deviceKey = KEY) {
  const options = await s.network(host).getOptions(deviceKey, purpose);
  const answer = passkey.use({ origin: `https://${host}`, challenge: bytes(options.challenge) }, bend);
  return { options, answer, send: () => s.network(host).use(deviceKey, purpose, answer) };
}

export const seconds = () => Math.floor(Date.now() / 1000);

/** A request from the app, and what came back. */
export async function app(s: Service, path: string, body: unknown = {}, extra: { token?: string; ip?: string; now?: number } = {}) {
  const response = await route(new Request(`https://account.fatline.tech${path}`, {
    method: "POST",
    headers: {
      "content-type": "application/json", "cf-connecting-ip": extra.ip ?? "192.0.2.1",
      ...(extra.token ? { authorization: `Bearer ${extra.token}` } : {}),
    },
    body: typeof body === "string" ? body : JSON.stringify(body),
  }), s.env, () => extra.now ?? seconds());
  return { status: response.status, headers: response.headers, body: await response.json() as any };
}

/** The app signs in with the passkey: one Face ID. */
export async function appSignIn(s: Service, passkey: SoftPasskey, bend: Bend = {}, now?: number) {
  const options = (await app(s, "/app/options", {}, { now })).body;
  return app(s, "/app/signin", { passkey: passkey.use({ origin: APP, challenge: bytes(options.challenge) }, bend) }, { now });
}

/** The app makes a passkey for an existing member. */
export async function appMake(s: Service, name = "tamsin", bend: Bend = {}) {
  const options = (await app(s, "/app/create/options", { name })).body;
  const { passkey, response } = SoftPasskey.make({ rpId: RP, origin: APP, challenge: bytes(options.challenge), userId: bytes(options.user.id) }, bend);
  const send = () => app(s, "/app/create", { account: options.account, name, passkey: response });
  return { options, passkey, response, send };
}
