import { readdirSync, readFileSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import type { Fetcher } from "../src/apns";
import type { Env } from "../src/index";

export const ORIGIN = "https://push.example.com";
/** Placeholders, never Fatline's own. */
export const APP = "com.example.fatline";
export const DEV_APP = "com.example.fatline.dev";
export const KEY_ID = "ABCDE12345";
export const TEAM_ID = "ZYXWV98765";
export const TOKEN = "ab".repeat(32);
export const OTHER_TOKEN = "cd".repeat(32);
export const SEALED = "c2VhbGVkIG5vdGU";

const MIGRATIONS = new URL("../migrations/", import.meta.url);

/** D1 on Node's SQLite, with every migration applied: the same engine D1 runs, minus the network. */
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

export function fakeD1() {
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
  const rows = () => sqlite.prepare("SELECT * FROM handles ORDER BY handle").all();
  return { db: db as unknown as D1Database, sqlite, rows };
}

/** A Workers rate limiter that counts per key, and remembers the keys it saw. */
export function fakeLimiter(limit: number) {
  const counts = new Map<string, number>();
  const keys: string[] = [];
  const limiter = {
    async limit({ key }: { key: string }) {
      keys.push(key);
      counts.set(key, (counts.get(key) ?? 0) + 1);
      return { success: counts.get(key)! <= limit };
    },
  };
  return { limiter: limiter as unknown as RateLimit, keys };
}

const b64 = (bytes: ArrayBuffer) => btoa(String.fromCharCode(...new Uint8Array(bytes)));

const decode = (part: string) =>
  JSON.parse(new TextDecoder().decode(Uint8Array.from(atob(part.replace(/-/g, "+").replace(/_/g, "/")), (c) => c.charCodeAt(0))));

const bytesOf = (part: string) => Uint8Array.from(atob(part.replace(/-/g, "+").replace(/_/g, "/")), (c) => c.charCodeAt(0));

/** A made-up APNs key, as a `.p8` file would hold it, and the public half Apple would check with. */
export async function makeKey() {
  const pair = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]) as CryptoKeyPair;
  const body = b64(await crypto.subtle.exportKey("pkcs8", pair.privateKey) as ArrayBuffer);
  const pem = `-----BEGIN PRIVATE KEY-----\n${body.match(/.{1,64}/g)!.join("\n")}\n-----END PRIVATE KEY-----\n`;
  return { pem, body, publicKey: pair.publicKey };
}

export const KEY = await makeKey();

export interface AppleCall {
  url: string;
  headers: Record<string, string>;
  body: { aps: unknown; h: string; s: string };
  claims: { header: Record<string, unknown>; payload: Record<string, unknown> };
}

/**
 * Apple's push service: checks the provider token's ES256 signature against the key's public half,
 * then answers per device token from `answers` (200 by default), with Apple's error shape.
 */
export function fakeApple(answers: Record<string, { status: number; reason?: string }> = {}, publicKey = KEY.publicKey) {
  const calls: AppleCall[] = [];
  const fetcher: Fetcher = async (input, init) => {
    const url = String(input);
    const headers = Object.fromEntries(new Headers(init?.headers).entries());
    // Recorded before the first await, so calls stay in the order they were made.
    const call: AppleCall = { url, headers, body: JSON.parse(String(init?.body)), claims: { header: {}, payload: {} } };
    calls.push(call);
    const [header = "", payload = "", signature = ""] = (headers.authorization ?? "").replace(/^bearer /, "").split(".");
    const valid = await crypto.subtle.verify(
      { name: "ECDSA", hash: "SHA-256" }, publicKey, bytesOf(signature), new TextEncoder().encode(`${header}.${payload}`),
    ).catch(() => false);
    if (!valid) return Response.json({ reason: "InvalidProviderToken" }, { status: 403 });
    call.claims = { header: decode(header), payload: decode(payload) };
    const answer = answers[url.split("/").pop()!] ?? { status: 200 };
    if (answer.status === 200) return new Response(null, { status: 200, headers: { "apns-id": crypto.randomUUID() } });
    return Response.json({ reason: answer.reason }, { status: answer.status });
  };
  return { fetcher, calls };
}

export function environment(options: { handles?: number; senders?: number; apps?: string; approval?: string; approved?: string } = {}) {
  const { db, sqlite, rows } = fakeD1();
  const handles = fakeLimiter(options.handles ?? 1000);
  const senders = fakeLimiter(options.senders ?? 1000);
  const env = {
    DB: db,
    APPS: options.apps ?? `${APP},${DEV_APP}`,
    ...(options.approval === undefined ? {} : { APPROVAL: options.approval }),
    ...(options.approved === undefined ? {} : { APPROVED_NETWORKS: options.approved }),
    HANDLES: handles.limiter,
    SENDERS: senders.limiter,
    APNS_KEY: KEY.pem,
    APNS_KEY_ID: KEY_ID,
    APNS_TEAM_ID: TEAM_ID,
  } satisfies Env;
  return { env, sqlite, rows, handleKeys: handles.keys, senderKeys: senders.keys };
}

export function post(path: string, body: unknown, headers: Record<string, string> = {}) {
  return new Request(ORIGIN + path, {
    method: "POST",
    headers: { "content-type": "application/json", ...headers },
    body: typeof body === "string" ? body : JSON.stringify(body),
  });
}

export function put(handle: string, body: unknown, secret?: string, headers: Record<string, string> = {}) {
  return new Request(`${ORIGIN}/handles/${handle}`, {
    method: "PUT",
    headers: { "content-type": "application/json", ...(secret ? { authorization: `Bearer ${secret}` } : {}), ...headers },
    body: JSON.stringify(body),
  });
}

export function del(handle: string, secret?: string) {
  return new Request(`${ORIGIN}/handles/${handle}`, {
    method: "DELETE",
    headers: secret ? { authorization: `Bearer ${secret}` } : {},
  });
}
