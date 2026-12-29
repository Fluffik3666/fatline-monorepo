import { existsSync, readdirSync, readFileSync } from "node:fs";
import { createServer } from "node:http";
import type { IncomingMessage, ServerResponse } from "node:http";
import type { AddressInfo } from "node:net";
import { availableParallelism } from "node:os";
import { basename, dirname, join } from "node:path";
import { convertV4MiniflareOptions, Log, LogLevel, Miniflare } from "miniflare";
import { unstable_getMiniflareWorkerOptions } from "wrangler";
import { NetworkClient } from "../client/client.ts";
import { toHex } from "../src/protocol/protobuf.ts";
import { NETWORK_DIR } from "./bundle.ts";

/**
 * Warm Miniflare (workerd) pool for `network/` tests.
 *
 * Keeps N = clamp(cpus, 4, 6) persistent workerd isolates warm, each with its own pre-baked
 * Cabin SQL snapshot bound to its own `localhost:<port>`, and spawns on-demand overflow slots
 * if a single test process (pid) needs multiple fixtures simultaneously (preventing deadlocks).
 */

const ADMIN_CODE = "local-admin-code-0123456789";

export interface SerializedCabinClient {
  username: string;
  fid: number;
  deviceSecret: string;
  networkKeySecret: string;
  approval: { issued: number; signature: string };
  token: string;
  expires: number;
}

export interface LeaseRequest {
  pid: number;
  vars?: Record<string, string>;
  cabin?: boolean;
}

export interface LeaseResponse {
  slotId: string;
  host: string;
  cabinClients?: SerializedCabinClient[];
}

interface Slot {
  id: string;
  mf: Miniflare;
  port: number;
  host: string;
  overflow: boolean;
  busy: boolean;
  ownerPid: number | null;
  cabinSql?: string[];
  cabinClients?: SerializedCabinClient[];
}

export interface PoolServer {
  url: string;
  size: number;
  close(): Promise<void>;
}

/** Builds Miniflare options from wrangler.jsonc pointing at the pre-built `.test-bundle/`. */
export function miniflareOptionsFor(bundleEntry: string) {
  const { workerOptions } = unstable_getMiniflareWorkerOptions(join(NETWORK_DIR, "wrangler.jsonc"));
  const worker = structuredClone(workerOptions) as Record<string, unknown>;
  for (const [key, value] of Object.entries(worker)) {
    if (value === undefined) delete worker[key];
  }
  delete worker.modulesRules;
  const ratelimits = worker.ratelimits as Record<string, { simple?: { limit: number } }> | undefined;
  if (ratelimits) {
    for (const limit of Object.values(ratelimits)) {
      if (limit.simple) limit.simple.limit = 100_000;
    }
  }
  const assets = worker.assets as { directory?: string } | undefined;
  if (assets?.directory && !existsSync(assets.directory)) {
    delete worker.assets;
  }
  const bundleDir = dirname(bundleEntry);
  const entryName = basename(bundleEntry);
  const modules = [
    { type: "ESModule" as const, path: entryName, contents: readFileSync(bundleEntry) },
    ...readdirSync(bundleDir)
      .filter((file) => file.endsWith(".woff2"))
      .map((file) => ({ type: "Data" as const, path: file, contents: readFileSync(join(bundleDir, file)) })),
  ];
  return convertV4MiniflareOptions({
    ...(worker as Record<string, unknown>),
    modules,
    host: "127.0.0.1",
    port: 0,
    log: new Log(LogLevel.ERROR),
  } as Parameters<typeof convertV4MiniflareOptions>[0]);
}

async function resetRemoteSlot(port: number, vars: Record<string, string>, sql?: string[]): Promise<void> {
  const response = await fetch(`http://127.0.0.1:${port}/__test/reset`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ vars, ...(sql ? { sql } : {}) }),
  });
  if (!response.ok) {
    throw new Error(`Slot reset failed (${response.status}): ${await response.text()}`);
  }
}

function serializeClient(username: string, client: NetworkClient): SerializedCabinClient {
  return {
    username,
    fid: client.fid,
    deviceSecret: toHex(client.identity.device.secret),
    networkKeySecret: toHex(client.membership.networkKey.secret),
    approval: client.membership.approval,
    token: client.membership.token!,
    expires: client.membership.expires!,
  };
}

/** Runs the 4-member Cabin setup once against `slot.host` and captures its D1 SQL snapshot. */
async function bakeCabin(slot: Slot): Promise<void> {
  await resetRemoteSlot(slot.port, { ADMIN_CODE, NETWORK_HOST: slot.host });
  await slot.mf.purgeCache();

  const alice = await NetworkClient.openAccount(slot.host, { invite: ADMIN_CODE, username: "alice" });
  await alice.signIn();
  await alice.updateSettings({ name: "Cabin" });
  const invite = await alice.createInvite({ uses: null });

  const clients: SerializedCabinClient[] = [serializeClient("alice", alice)];
  for (const username of ["bob", "carol", "erin"] as const) {
    const client = await NetworkClient.openAccount(slot.host, { invite: invite.code, username });
    await client.signIn();
    clients.push(serializeClient(username, client));
  }

  const dumpResponse = await fetch(`http://127.0.0.1:${slot.port}/__test/dump`);
  if (!dumpResponse.ok) {
    throw new Error(`Slot dump failed (${dumpResponse.status}): ${await dumpResponse.text()}`);
  }
  const { sql } = (await dumpResponse.json()) as { sql: string[] };
  slot.cabinSql = sql;
  slot.cabinClients = clients;
}

async function spawnSlot(id: string, bundleEntry: string, overflow: boolean): Promise<Slot> {
  const mf = new Miniflare(miniflareOptionsFor(bundleEntry) as ConstructorParameters<typeof Miniflare>[0]);
  const url = await mf.ready;
  const port = Number(url.port);
  return {
    id,
    mf,
    port,
    host: `localhost:${port}`,
    overflow,
    busy: false,
    ownerPid: null,
  };
}

async function readBody(request: IncomingMessage): Promise<string> {
  const chunks: Buffer[] = [];
  for await (const chunk of request) chunks.push(typeof chunk === "string" ? Buffer.from(chunk) : chunk);
  return Buffer.concat(chunks).toString("utf8");
}

function sendJSON(response: ServerResponse, status: number, body: unknown): void {
  response.writeHead(status, { "content-type": "application/json" });
  response.end(JSON.stringify(body));
}

export async function startPool(bundleEntry: string, requestedSize?: number): Promise<PoolServer> {
  const size = requestedSize ?? Math.max(4, Math.min(availableParallelism(), 6));
  const warmSlots = await Promise.all(
    Array.from({ length: size }, (_, index) => spawnSlot(`warm-${index}`, bundleEntry, false)),
  );
  await Promise.all(warmSlots.map((slot) => bakeCabin(slot)));

  const overflowSlots = new Map<string, Slot>();
  const allSlots = new Map<string, Slot>(warmSlots.map((slot) => [slot.id, slot]));
  const heldByPid = new Map<number, number>();
  const waiters: Array<{ pid: number; resolve: (slot: Slot) => void }> = [];
  let overflowSeq = 0;

  const incrementHeld = (pid: number) => heldByPid.set(pid, (heldByPid.get(pid) ?? 0) + 1);
  const decrementHeld = (pid: number) => {
    const next = (heldByPid.get(pid) ?? 1) - 1;
    if (next <= 0) heldByPid.delete(pid);
    else heldByPid.set(pid, next);
  };

  async function acquireSlot(pid: number): Promise<Slot> {
    const free = warmSlots.find((slot) => !slot.busy);
    if (free) {
      free.busy = true;
      free.ownerPid = pid;
      incrementHeld(pid);
      return free;
    }
    // Deadlock prevention: if this test process already holds a slot (a file with more than one top-level
    // useCabin()), spawn an on-demand overflow slot instead of waiting.
    if ((heldByPid.get(pid) ?? 0) > 0) {
      const slot = await spawnSlot(`overflow-${++overflowSeq}`, bundleEntry, true);
      slot.busy = true;
      slot.ownerPid = pid;
      overflowSlots.set(slot.id, slot);
      allSlots.set(slot.id, slot);
      incrementHeld(pid);
      return slot;
    }
    return new Promise<Slot>((resolve) => {
      waiters.push({ pid, resolve });
    });
  }

  async function releaseSlot(slotId: string): Promise<void> {
    const slot = allSlots.get(slotId);
    if (!slot) return;
    if (slot.ownerPid !== null) {
      decrementHeld(slot.ownerPid);
      slot.ownerPid = null;
    }
    if (slot.overflow) {
      overflowSlots.delete(slot.id);
      allSlots.delete(slot.id);
      await slot.mf.dispose();
      return;
    }
    const next = waiters.shift();
    if (next) {
      slot.ownerPid = next.pid;
      incrementHeld(next.pid);
      next.resolve(slot);
      return;
    }
    slot.busy = false;
  }

  const server = createServer(async (request, response) => {
    try {
      const url = new URL(request.url ?? "/", "http://127.0.0.1");
      if (request.method === "POST" && url.pathname === "/lease") {
        const raw = await readBody(request);
        const body = (raw ? JSON.parse(raw) : {}) as LeaseRequest;
        const pid = Number(body.pid) || 0;
        const slot = await acquireSlot(pid);
        try {
          if (body.cabin && !slot.cabinSql) {
            await bakeCabin(slot);
          }
          const vars: Record<string, string> = {
            ADMIN_CODE,
            NETWORK_HOST: slot.host,
            ...body.vars,
          };
          await resetRemoteSlot(slot.port, vars, body.cabin ? slot.cabinSql : undefined);
          await slot.mf.purgeCache();
          const answer: LeaseResponse = {
            slotId: slot.id,
            host: slot.host,
            ...(body.cabin ? { cabinClients: slot.cabinClients } : {}),
          };
          sendJSON(response, 200, answer);
        } catch (error) {
          await releaseSlot(slot.id);
          throw error;
        }
        return;
      }
      if (request.method === "POST" && url.pathname === "/release") {
        const raw = await readBody(request);
        const body = (raw ? JSON.parse(raw) : {}) as { slotId?: string };
        if (body.slotId) await releaseSlot(body.slotId);
        response.writeHead(204);
        response.end();
        return;
      }
      sendJSON(response, 404, { error: "not found" });
    } catch (error) {
      sendJSON(response, 500, { error: error instanceof Error ? error.message : String(error) });
    }
  });

  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  const { port } = server.address() as AddressInfo;

  return {
    url: `http://127.0.0.1:${port}`,
    size,
    async close() {
      server.closeAllConnections();
      await new Promise<void>((resolve) => server.close(() => resolve()));
      await Promise.allSettled([...allSlots.values()].map((slot) => slot.mf.dispose()));
    },
  };
}

/** Standalone single-Miniflare launcher used when `FATLINE_TEST_POOL` is unset. */
export async function startStandaloneMiniflare(bundleEntry: string, vars: Record<string, string>): Promise<{ host: string; stop(): Promise<void> }> {
  const mf = new Miniflare(miniflareOptionsFor(bundleEntry) as ConstructorParameters<typeof Miniflare>[0]);
  const url = await mf.ready;
  const port = Number(url.port);
  const host = `localhost:${port}`;
  await resetRemoteSlot(port, { ADMIN_CODE, NETWORK_HOST: host, ...vars });
  return {
    host,
    async stop() {
      await mf.dispose();
    },
  };
}
