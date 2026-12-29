import { existsSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import type { AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { crc32, deflateSync } from "node:zlib";
import type { LeaseResponse, SerializedCabinClient } from "../test/pool.ts";
import { NetworkClient } from "./client.ts";

/**
 * Runs the real Worker under wrangler's local dev, with an in-memory D1, and stands in for the few
 * things on the internet it reads, so the tests and the demo need nothing outside this computer.
 * Members open their accounts with invites, as in the apps; the first, with the admin code, runs it.
 */

const folder = (path: string) => fileURLToPath(new URL(`../${path}`, import.meta.url));

/** A 64 by 48 green PNG with a text chunk in it, which uploads should take out. */
export const TEST_PNG = Uint8Array.from(atob("iVBORw0KGgoAAAANSUhEUgAAAEAAAAAwCAIAAAAuKetIAAAAFHRFWHRDb21tZW50AHNlY3JldCBwbGFjZWgPqY0AAABlSURBVHic7c9RCQAgFMDA18IYtrB/JEP4cQiDBbjNOvvrhgsa0IIGtKABLWhACxrQgga0oAEtaEALGtCCBrSgAS1oQAsa0IIGtKABLWhACxrQgga0oAEtaEALGtCCBrSgAS147AJ5nZBbjcxYyAAAAABJRU5ErkJggg=="), (character) => character.charCodeAt(0));

/** A PNG of one colour at any size, for a demo's link card that needs a wide picture or a square one. */
export function plainPNG(width: number, height: number, [red, green, blue]: [number, number, number]): Uint8Array {
  const row = Buffer.alloc(1 + width * 3);
  for (let x = 0; x < width; x++) row.set([red, green, blue], 1 + x * 3);
  const chunk = (type: string, data: Buffer) => {
    const length = Buffer.alloc(4);
    length.writeUInt32BE(data.length);
    const sum = Buffer.alloc(4);
    sum.writeUInt32BE(crc32(Buffer.concat([Buffer.from(type, "ascii"), data])));
    return Buffer.concat([length, Buffer.from(type, "ascii"), data, sum]);
  };
  const header = Buffer.alloc(13);
  header.writeUInt32BE(width, 0);
  header.writeUInt32BE(height, 4);
  header.set([8, 2], 8); // 8 bits a channel, RGB
  const pixels = deflateSync(Buffer.concat(Array.from({ length: height }, () => row)));
  return new Uint8Array(Buffer.concat([Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]), chunk("IHDR", header), chunk("IDAT", pixels), chunk("IEND", Buffer.alloc(0))]));
}

/** The admin code local networks start with: whoever opens an account with it first runs the network. */
export const ADMIN_CODE = "local-admin-code-0123456789";

/** Someone with an account to open. `fid` is their member number, set once they open it. */
export interface Person {
  fid: number;
  username: string;
}

/** Someone who hasn't opened their account yet, by the username they'll ask for. */
export function newPerson(username: string): Person {
  return { fid: 0, username };
}

/**
 * Stands in for the internet in tests: a picture, and a web page, which a network must never read
 * itself, and counts the times it's read.
 */
export class StandIn {
  /** How many times the network has read the test page, so tests can check it reads nothing for an app that does. */
  pageLoads = 0;
  private server = createServer((request, response) => this.answer(request, response));
  port = 0;

  async start() {
    await new Promise<void>((resolve) => this.server.listen(0, "127.0.0.1", resolve));
    this.port = (this.server.address() as AddressInfo).port;
  }

  stop() {
    this.server.closeAllConnections();
    return new Promise<void>((resolve) => this.server.close(() => resolve()));
  }

  private answer(request: import("node:http").IncomingMessage, response: import("node:http").ServerResponse) {
    const url = new URL(request.url ?? "/", "http://stand-in");
    const send = (status: number, body: unknown) => {
      response.writeHead(status, { "content-type": "application/json" });
      response.end(JSON.stringify(body));
    };
    if (request.method === "GET" && url.pathname === "/test/preview.png") {
      response.writeHead(200, { "content-type": "image/png", "content-length": String(TEST_PNG.length) });
      response.end(TEST_PNG);
      return;
    }
    if (request.method === "GET" && url.pathname === "/test/page.html") {
      this.pageLoads++;
      response.writeHead(200, { "content-type": "text/html; charset=utf-8" });
      response.end(`<!doctype html><html><head><title>Ignored title</title>
<meta property="og:title" content="The Cabin Kitchen menu">
<meta property="og:description" content="Breakfast from 7, dinner on Saturdays &amp; Sundays.">
<meta property="og:image" content="/test/preview.png"></head><body>Menu</body></html>`);
      return;
    }
    if (request.method === "GET" && url.pathname === "/test/big.html") {
      this.pageLoads++;
      response.writeHead(200, { "content-type": "text/html; charset=utf-8" });
      response.end(`<!doctype html><html><head><meta property="og:title" content="Big Page"></head><body>${"x".repeat(600 * 1024)}</body></html>`);
      return;
    }
    send(404, { error: "not found" });
  }

  /** Where this stand-in serves its test picture and page. */
  get origin() {
    return `http://127.0.0.1:${this.port}`;
  }
}

/** `wanted` if nothing is listening there, otherwise any free port. */
async function freePort(wanted = 0): Promise<number> {
  const server = createServer();
  const listening = await new Promise<boolean>((resolve) => {
    server.once("error", () => resolve(false));
    server.listen(wanted, "127.0.0.1", () => resolve(true));
  });
  if (!listening) return freePort(0);
  const { port } = server.address() as AddressInfo;
  await new Promise<void>((resolve) => server.close(() => resolve()));
  return port;
}

/** A Worker running locally. */
export interface LocalNetwork {
  host: string;
  /** Current network clock in Unix seconds (real clock plus any `advanceClock` offset). */
  now(): number;
  /** Current network clock as a Date (real clock plus any `advanceClock` offset). */
  nowDate(): Date;
  /** Advances both the Worker's test clock and this network's client clock by `seconds`. */
  advanceClock(seconds: number): Promise<void>;
  /** Runs one statement on the database, as an agent with the Cloudflare account does (client/feedback.ts). Under the tests' own Worker only. */
  sql<Row>(statement: string): Promise<Row[]>;
  /**
   * Opens `person`'s account with `invite`, or with the admin code, on a new device, as the apps do, and
   * sets their member number. The device is joined, not signed in.
   */
  open(person: Person, invite?: string): Promise<NetworkClient>;
  /** Runs the hourly job as if it were `at` (Unix seconds). */
  runHourly(at: number): Promise<void>;
  fetch(path: string, init?: RequestInit): Promise<Response>;
  stop(): Promise<void>;
}

/** A local Worker, with what stands in for the internet. */
export interface TestNetwork extends LocalNetwork {
  outside: StandIn;
}

/**
 * The real wrangler.jsonc with its rate limits raised, because every test request comes from one
 * address, except those named in `limits`, a minute. With `bucket: false`, no R2 bucket, as a network
 * deployed before its account has R2. Written to a temporary folder so the real config stays as it is.
 */
export function testConfig(limits: Record<string, number> = {}, options: { bucket?: boolean } = {}) {
  const text = readFileSync(folder("wrangler.jsonc"), "utf8").replace(/^\s*\/\/.*$/gm, "");
  const config = JSON.parse(text);
  config.main = folder(config.main);
  // Tests never build: the web app is served only where it's already built (npm test builds it first).
  delete config.build;
  if (config.assets && existsSync(folder(config.assets.directory))) config.assets.directory = folder(config.assets.directory);
  else delete config.assets;
  for (const limit of config.ratelimits) limit.simple.limit = limits[limit.name] ?? 100_000;
  if (options.bucket === false) delete config.r2_buckets;
  const path = join(mkdtempSync(join(tmpdir(), "fatline-network-")), "wrangler.json");
  writeFileSync(path, JSON.stringify(config));
  return path;
}

function wrapHost(host: string, stop: () => Promise<void>, pq = false): LocalNetwork {
  let clockOffsetMs = 0;
  const nowDate = () => new Date(Date.now() + clockOffsetMs);
  return {
    host,
    now: () => Math.floor((Date.now() + clockOffsetMs) / 1000),
    nowDate,
    async advanceClock(seconds) {
      const response = await fetch(`http://${host}/__test/clock`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ advance: seconds }),
      });
      if (!response.ok) throw new Error(`Advancing test clock answered ${response.status}: ${await response.text()}`);
      clockOffsetMs += Math.round(seconds * 1000);
    },
    async sql<Row>(statement: string) {
      const response = await fetch(`http://${host}/__test/sql`, { method: "POST", body: statement });
      if (!response.ok) throw new Error(`The database answered ${response.status}: ${await response.text()}`);
      return (await response.json()) as Row[];
    },
    async open(person, invite) {
      const client = await NetworkClient.openAccount(host, { invite: invite ?? ADMIN_CODE, username: person.username, pq }, { now: nowDate });
      person.fid = client.fid;
      return client;
    },
    async runHourly(at) {
      const response = await fetch(`http://${host}/cdn-cgi/local/scheduled?cron=${encodeURIComponent("0 * * * *")}&time=${at * 1000}`);
      if (!response.ok) throw new Error(`The hourly job answered ${response.status}: ${await response.text()}`);
    },
    fetch: (path, init) => fetch(`http://${host}${path}`, init),
    stop,
  };
}

async function launch(port: number, vars: Record<string, string>, stopAlso: () => Promise<void>, persistTo?: string, pq = false): Promise<LocalNetwork> {
  const { unstable_dev } = await import("wrangler");
  const host = `localhost:${port}`;
  const worker = await unstable_dev(folder("src/server/index.ts"), {
    config: testConfig(),
    ip: "127.0.0.1",
    port,
    ...(persistTo ? { persistTo } : { persist: false }),
    logLevel: "error",
    vars: { ADMIN_CODE, NETWORK_HOST: host, ...vars },
    experimental: { disableExperimentalWarning: true, testScheduled: true },
  });
  return wrapHost(host, async () => {
    await worker.stop();
    await stopAlso();
  }, pq);
}

async function leaseFromPool(
  poolUrl: string,
  vars: Record<string, string>,
  cabin: boolean,
  stopAlso: () => Promise<void>,
  pq = false,
): Promise<{ network: LocalNetwork; cabinClients?: SerializedCabinClient[] }> {
  const response = await fetch(`${poolUrl}/lease`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ pid: process.pid, vars, cabin }),
  });
  if (!response.ok) {
    await stopAlso();
    throw new Error(`Test pool lease failed (${response.status}): ${await response.text()}`);
  }
  const lease = (await response.json()) as LeaseResponse;
  const network = wrapHost(lease.host, async () => {
    try {
      await fetch(`${poolUrl}/release`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ slotId: lease.slotId }),
      });
    } finally {
      await stopAlso();
    }
  }, pq);
  return { network, cabinClients: lease.cabinClients };
}

/**
 * A local network nobody has joined yet: open an account with the admin code to run it. With
 * `persistTo`, its database is kept in that folder, so a test can lay rows there first.
 * When neither `persistTo` nor `port` is set, leases from `FATLINE_TEST_POOL` if running under
 * `test/run.ts`, or starts a single pre-bundled Miniflare instance otherwise.
 */
export async function startNetwork(options: { port?: number; vars?: Record<string, string>; persistTo?: string; pq?: boolean } = {}): Promise<TestNetwork> {
  const outside = new StandIn();
  await outside.start();
  const vars = { TEST_FETCH_ORIGIN: outside.origin, ...options.vars };
  const pq = Boolean(options.pq);
  if (options.persistTo || options.port !== undefined) {
    const network = await launch(await freePort(options.port), vars, () => outside.stop(), options.persistTo, pq);
    return { ...network, outside };
  }
  const poolUrl = process.env.FATLINE_TEST_POOL;
  if (poolUrl) {
    const { network } = await leaseFromPool(poolUrl, vars, false, () => outside.stop(), pq);
    return { ...network, outside };
  }
  const [{ ensureBundle }, { startStandaloneMiniflare }] = await Promise.all([
    import("../test/bundle.ts"),
    import("../test/pool.ts"),
  ]);
  const bundleEntry = process.env.FATLINE_TEST_BUNDLE || ensureBundle();
  const standalone = await startStandaloneMiniflare(bundleEntry, vars);
  const network = wrapHost(standalone.host, async () => {
    await standalone.stop();
    await outside.stop();
  }, pq);
  return { ...network, outside };
}

/**
 * Leases a pre-baked Cabin slot from `FATLINE_TEST_POOL`, returning both the network and the
 * serialized Cabin clients for that slot's host. Returns null if no pool is active.
 */
export async function leaseCabin(vars: Record<string, string> = {}): Promise<{ network: TestNetwork; cabinClients: SerializedCabinClient[] } | null> {
  const poolUrl = process.env.FATLINE_TEST_POOL;
  if (!poolUrl) return null;
  const outside = new StandIn();
  await outside.start();
  const { network, cabinClients } = await leaseFromPool(
    poolUrl,
    { TEST_FETCH_ORIGIN: outside.origin, ...vars },
    true,
    () => outside.stop(),
  );
  return { network: { ...network, outside }, cabinClients: cabinClients ?? [] };
}
