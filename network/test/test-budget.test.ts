import assert from "node:assert/strict";
import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { describe, test } from "node:test";
import { fileURLToPath } from "node:url";

/**
 * Startup-count budget: new test files must use `useNetwork` or `useCabin`
 * so they share the warm Miniflare pool instead of spawning per-file `wrangler unstable_dev` processes.
 * Only the allowlisted files below may call `unstable_dev`, `startNetwork`, or `seededNetwork` directly.
 */

const TEST_DIR = fileURLToPath(new URL(".", import.meta.url));

const ALLOWED: Record<string, string> = {
  "admin-code.test.ts": "uses unstable_dev with custom wrangler config (missing/custom ADMIN_CODE)",
  "admin-role.test.ts": "uses seededNetwork for members whose stored role isn't who runs the network",
  "cost.test.ts": "uses startNetwork directly with COST_HEADERS and custom setup",
  "older-members.test.ts": "uses seededNetwork for older members, devices, invites and posts no route makes",
  "limits.test.ts": "uses unstable_dev with custom wrangler rate limits",
  "moved-network.test.ts": "uses startNetwork with fixed port for host migration",
  "polls.test.ts": "uses seededNetwork to read the stored votes and polls after the network stops",
  "reads.test.ts": "uses unstable_dev with custom wrangler READS rate limit",
};

const DIRECT_STARTUP = /\b(unstable_dev|startNetwork|seededNetwork)\b/;

describe("test startup budget", () => {
  test("no unlisted test file bypasses useNetwork/useCabin", () => {
    const files = readdirSync(TEST_DIR).filter((file) => file.endsWith(".test.ts") && file !== "test-budget.test.ts").sort();
    const violations: string[] = [];
    for (const file of files) {
      if (Object.hasOwn(ALLOWED, file)) continue;
      const source = readFileSync(join(TEST_DIR, file), "utf8");
      const match = DIRECT_STARTUP.exec(source);
      if (match) violations.push(`${file}: calls ${match[1]}`);
    }
    assert.deepEqual(
      violations,
      [],
      `Use useNetwork() or useCabin() so tests lease from the warm Miniflare pool instead of spawning workers directly:\n${violations.join("\n")}`,
    );
  });
});
