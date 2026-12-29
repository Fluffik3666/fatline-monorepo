import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

/**
 * Bundles `test/pool-entry.ts` once via Wrangler dry-run into `network/.test-bundle/` so every
 * warm Miniflare slot (and standalone `node --test` runs) shares one pre-compiled Worker bundle.
 */

export const NETWORK_DIR = fileURLToPath(new URL("../", import.meta.url));
export const BUNDLE_DIR = join(NETWORK_DIR, ".test-bundle");
export const BUNDLE_ENTRY = join(BUNDLE_DIR, "pool-entry.js");

function newestMtime(path: string): number {
  if (!existsSync(path)) return 0;
  const stat = statSync(path);
  if (!stat.isDirectory()) return stat.mtimeMs;
  let newest = stat.mtimeMs;
  for (const entry of readdirSync(path, { withFileTypes: true })) {
    const child = newestMtime(join(path, entry.name));
    if (child > newest) newest = child;
  }
  return newest;
}

function isFresh(): boolean {
  if (!existsSync(BUNDLE_ENTRY)) return false;
  const builtAt = statSync(BUNDLE_ENTRY).mtimeMs;
  const sources = [
    join(NETWORK_DIR, "src/server"),
    join(NETWORK_DIR, "src/protocol"),
    join(NETWORK_DIR, "test/pool-entry.ts"),
    join(NETWORK_DIR, "wrangler.jsonc"),
  ];
  return sources.every((source) => newestMtime(source) <= builtAt);
}

/**
 * Ensures `network/.test-bundle/pool-entry.js` exists and is up to date.
 * Pass `{ force: true }` (used by `test/run.ts`) to rebuild unconditionally once per test run.
 */
export function ensureBundle(options: { force?: boolean } = {}): string {
  if (!options.force && isFresh()) return BUNDLE_ENTRY;

  const text = readFileSync(join(NETWORK_DIR, "wrangler.jsonc"), "utf8").replace(/^\s*\/\/.*$/gm, "");
  const config = JSON.parse(text) as Record<string, unknown>;
  config.main = join(NETWORK_DIR, "test/pool-entry.ts");
  delete config.build;
  delete config.assets;

  const tempDir = mkdtempSync(join(tmpdir(), "fatline-bundle-"));
  const tempConfig = join(tempDir, "wrangler.json");
  try {
    writeFileSync(tempConfig, JSON.stringify(config));
    mkdirSync(BUNDLE_DIR, { recursive: true });
    const wranglerBin = join(NETWORK_DIR, "node_modules/.bin/wrangler");
    execFileSync(wranglerBin, ["deploy", "--dry-run", "--outdir", BUNDLE_DIR, "--config", tempConfig], {
      cwd: NETWORK_DIR,
      stdio: "pipe",
      env: { ...process.env, WRANGLER_SEND_METRICS: "false" },
    });
  } finally {
    rmSync(tempDir, { recursive: true, force: true });
  }

  if (!existsSync(BUNDLE_ENTRY)) {
    throw new Error(`Expected Wrangler dry-run bundle at ${BUNDLE_ENTRY}`);
  }
  return BUNDLE_ENTRY;
}
