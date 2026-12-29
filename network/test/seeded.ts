import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { getPlatformProxy } from "wrangler";
import { NetworkClient } from "../client/client.ts";
import { Ed25519Key } from "../client/keys.ts";
import type { Identity } from "../client/keys.ts";
import { startNetwork, testConfig } from "../client/local.ts";
import type { TestNetwork } from "../client/local.ts";
import { toHex } from "../src/protocol/protobuf.ts";
import { LATEST_VERSION, MIGRATIONS, SCHEMA } from "../src/server/migrations.ts";

/**
 * A network's database with rows laid in by hand, for what no route makes any more, such as the members
 * from before networks kept their own accounts, and for reading what's stored once the network stops.
 */

const sql = (value: string | number | null) => (value === null ? "NULL" : typeof value === "number" ? String(value) : `'${value.replaceAll("'", "''")}'`);

/** A member with a device and a network key the network knows, signed in from nothing yet. */
export interface OldMember {
  fid: number;
  username: string | null;
  device: Ed25519Key;
  networkKey: Ed25519Key;
  /** The custody address that approved the device, or "" for an account the network opened. */
  custody: string;
  /** The device's approval, which some apps still send with every join, and the network ignores. */
  approval: { issuedAt: number; signature: string };
  /** The rows that make them. */
  rows: string[];
  /** A client for their device on `network`, as their phone was. */
  client(network: TestNetwork): NetworkClient;
}

/**
 * A member as the network keeps them: from before it kept its own accounts by default, with a device a
 * custody address approved, or one whose account it opened (`how: "invite"`).
 */
export function oldMember(fid: number, username: string | null, options: { role?: string; joined?: number; how?: "custody" | "invite"; copiedPicture?: string } = {}): OldMember {
  const device = Ed25519Key.random();
  const networkKey = Ed25519Key.random();
  const how = options.how ?? "custody";
  const custody = how === "custody" ? "0x" + fid.toString(16).padStart(40, "c") : "";
  const approval = how === "custody" ? { issuedAt: 1_790_000_000, signature: "0x" + "1b".repeat(65) } : { issuedAt: 1_790_000_000, signature: "0x" + "2c".repeat(64) };
  const joined = options.joined ?? fid;
  const rows = [
    `INSERT INTO members (fid, identity, username, role, custody, joined, checked, farcaster_media) VALUES (${fid}, 'network', ${sql(username)},
      ${sql(options.role ?? "member")}, ${sql(custody)}, ${joined}, ${joined}, ${sql(options.copiedPicture ?? null)})`,
    `INSERT INTO device_keys (key, fid, custody, issued_at, signature, added, how) VALUES (${sql(toHex(device.publicKey))}, ${fid}, ${sql(custody)},
      ${approval.issuedAt}, ${sql(approval.signature)}, ${joined}, ${sql(how)})`,
    // The approval's signature isn't checked again once a key is in; a sign-in checks its own.
    `INSERT INTO network_keys (key, fid, device_key, issued, signature, added) VALUES (${sql(toHex(networkKey.publicKey))}, ${fid}, ${sql(toHex(device.publicKey))},
      ${joined}, ${sql("0x" + "3d".repeat(64))}, ${joined})`,
  ];
  return {
    fid, username, device, networkKey, custody, approval, rows,
    client(network) {
      const identity: Identity = { fid, custody, device, approval };
      return new NetworkClient(identity, { host: network.host, networkKey, approval: { issued: joined, signature: "0x" + "3d".repeat(64) } });
    },
  };
}

/** The row of a picture copied in for an older member, for `copiedPicture`. Goes in before theirs. */
export const pictureRow = (id: string, fid: number) =>
  `INSERT INTO media (id, fid, kind, type, width, height, bytes, created, attached) VALUES (${sql(id)}, ${fid}, 'avatar', 'image/png', 64, 64, 100, 1, 1)`;

type Database = {
  prepare(text: string): { all(): Promise<{ results: Record<string, unknown>[] }> };
  batch(statements: unknown[]): Promise<unknown>;
};

/** A seeded network, and a way to read its database once it has stopped. */
export interface SeededNetwork extends TestNetwork {
  /** Stops the network, if it hasn't, then answers each of `queries` with its rows. */
  stopAndRead(queries: string[]): Promise<Record<string, unknown>[][]>;
}

/** A local network on a database at the latest version, with `rows` in it. */
export async function seededNetwork(rows: string[], options: { vars?: Record<string, string> } = {}): Promise<SeededNetwork> {
  const folder = mkdtempSync(join(tmpdir(), "fatline-seeded-"));
  const open = () => getPlatformProxy<{ DB: Database }>({ configPath: testConfig(), persist: { path: join(folder, "v3") } });
  const proxy = await open();
  const db = proxy.env.DB;
  const statements = [
    ...SCHEMA,
    ...MIGRATIONS.flat(),
    "CREATE TABLE schema_version (version INTEGER NOT NULL)",
    `INSERT INTO schema_version (version) VALUES (${LATEST_VERSION})`,
    ...rows,
  ];
  await db.batch(statements.map((text) => db.prepare(text)));
  await proxy.dispose();
  const network = await startNetwork({ persistTo: folder, ...(options.vars ? { vars: options.vars } : {}) });
  let stopped: Promise<void> | undefined;
  const stop = () => (stopped ??= network.stop());
  return {
    ...network,
    stop,
    async stopAndRead(queries) {
      await stop();
      const reader = await open();
      try {
        return await Promise.all(queries.map(async (text) => (await reader.env.DB.prepare(text).all()).results));
      } finally {
        await reader.dispose();
      }
    },
  };
}
