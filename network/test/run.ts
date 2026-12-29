import { execFileSync, spawn } from "node:child_process";
import { readdirSync } from "node:fs";
import { join } from "node:path";
import { ensureBundle, NETWORK_DIR } from "./bundle.ts";
import { startPool } from "./pool.ts";
import type { LeaseResponse } from "./pool.ts";

/**
 * `npm test` entrypoint for `network/`.
 *
 * 1. Builds the web app once (`vite build web`).
 * 2. Bundles `test/pool-entry.ts` once into `network/.test-bundle/`.
 * 3. Starts the warm Miniflare pool with per-slot pre-baked Cabin snapshots.
 * 4. Runs `node --test` forwarding any CLI args (defaulting to `test/*.test.ts`).
 * 5. Disposes all Miniflare instances cleanly on exit.
 */

const args = process.argv.slice(2);

function buildWeb(): void {
  const viteBin = join(NETWORK_DIR, "node_modules/.bin/vite");
  execFileSync(viteBin, ["build", "web"], { cwd: NETWORK_DIR, stdio: "inherit" });
}

async function runSmoke(): Promise<void> {
  const started = performance.now();
  buildWeb();
  const bundlePath = ensureBundle({ force: true });
  const pool = await startPool(bundlePath, 1);
  try {
    // 1. Lease empty slot
    const emptyRes = await fetch(`${pool.url}/lease`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ pid: process.pid, vars: {} }),
    });
    if (!emptyRes.ok) throw new Error(`Empty lease failed: ${emptyRes.status} ${await emptyRes.text()}`);
    const empty = (await emptyRes.json()) as LeaseResponse;
    const infoRes = await fetch(`http://${empty.host}/api/v1/`);
    if (!infoRes.ok) throw new Error(`GET /api/v1/ failed: ${infoRes.status}`);
    await fetch(`${pool.url}/release`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ slotId: empty.slotId }),
    });

    // 2. Lease Cabin slot
    const cabinRes = await fetch(`${pool.url}/lease`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ pid: process.pid, vars: {}, cabin: true }),
    });
    if (!cabinRes.ok) throw new Error(`Cabin lease failed: ${cabinRes.status} ${await cabinRes.text()}`);
    const cabin = (await cabinRes.json()) as LeaseResponse;
    const alice = cabin.cabinClients?.find((client) => client.username === "alice");
    if (!alice) throw new Error("Missing alice in Cabin lease");
    const membersRes = await fetch(`http://${cabin.host}/api/v1/members`, {
      headers: { authorization: `Bearer ${alice.token}` },
    });
    if (!membersRes.ok) throw new Error(`GET /api/v1/members failed: ${membersRes.status}`);
    const membersBody = (await membersRes.json()) as { members: unknown[] };
    if (membersBody.members.length !== 4) {
      throw new Error(`Expected 4 Cabin members, got ${membersBody.members.length}`);
    }
    await fetch(`${pool.url}/release`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ slotId: cabin.slotId }),
    });

    const elapsed = ((performance.now() - started) / 1000).toFixed(2);
    console.log(`smoke ok in ${elapsed}s (empty + cabin lease/reset verified)`);
  } finally {
    await pool.close();
  }
}

/** Every test file. `node --test` runs them in its own order, by name. */
const testFiles = () => readdirSync(join(NETWORK_DIR, "test")).filter((file) => file.endsWith(".test.ts")).map((file) => `test/${file}`);

async function main(): Promise<void> {
  if (args.includes("--smoke")) {
    await runSmoke();
    return;
  }

  buildWeb();
  const bundlePath = ensureBundle({ force: true });
  const pool = await startPool(bundlePath);

  const testArgs = args.length > 0 ? args : testFiles();

  const child = spawn(process.execPath, ["--test", "--test-timeout=120000", ...testArgs], {
    cwd: NETWORK_DIR,
    stdio: "inherit",
    env: {
      ...process.env,
      FATLINE_TEST_POOL: pool.url,
      FATLINE_TEST_BUNDLE: bundlePath,
    },
  });

  let shuttingDown = false;
  const shutdown = (signal: NodeJS.Signals) => {
    if (shuttingDown) return;
    shuttingDown = true;
    child.kill(signal);
  };
  process.on("SIGINT", () => shutdown("SIGINT"));
  process.on("SIGTERM", () => shutdown("SIGTERM"));

  const code = await new Promise<number>((resolve) => {
    child.on("exit", (exitCode, signal) => {
      if (exitCode !== null) resolve(exitCode);
      else if (signal) resolve(128);
      else resolve(1);
    });
  }).finally(async () => {
    await pool.close();
  });

  process.exit(code);
}

main().catch((error) => {
  console.error(error);
  process.exit(1);
});
