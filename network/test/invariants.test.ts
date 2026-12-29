import assert from "node:assert/strict";
import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

const NETWORK_DIR = fileURLToPath(new URL("..", import.meta.url));
const SERVER_DIR = join(NETWORK_DIR, "src/server");
const WEB_SRC_DIR = join(NETWORK_DIR, "web/src");

function walkCode(dir: string): string[] {
  const out: string[] = [];
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const full = join(dir, entry.name);
    if (entry.isDirectory()) out.push(...walkCode(full));
    else if (entry.name.endsWith(".ts") || entry.name.endsWith(".tsx")) out.push(full);
  }
  return out.sort();
}
const walkTs = walkCode;

test("network/.npmrc keeps install scripts off and versions exact", () => {
  const npmrc = readFileSync(join(NETWORK_DIR, ".npmrc"), "utf8");
  assert.match(npmrc, /^ignore-scripts=true$/m, "network/.npmrc must set ignore-scripts=true");
  assert.match(npmrc, /^save-exact=true$/m, "network/.npmrc must set save-exact=true");
});

test("server modules never cache in-flight I/O promises at module scope", () => {
  // Pure local crypto.subtle.digest memoizations have no I/O to stall when a request drops.
  const ALLOWED_PURE_DIGEST = new Set([
    "http.ts:const scriptHashes = new Map<string, Promise<string>>();",
  ]);
  const violations: string[] = [];
  for (const file of walkTs(SERVER_DIR)) {
    const rel = file.slice(SERVER_DIR.length + 1);
    const lines = readFileSync(file, "utf8").split("\n");
    for (let i = 0; i < lines.length; i += 1) {
      const line = lines[i]!;
      // Top-level (column 0) let/const holding a Promise, excluding per-request WeakMap<Context, ...>
      if (/^(let|const)\s+\w+.*Promise</.test(line) && !/WeakMap<\s*Context\b/.test(line)) {
        const key = `${rel}:${line.trim()}`;
        if (!ALLOWED_PURE_DIGEST.has(key)) violations.push(`${rel}:${i + 1}: ${line.trim()}`);
      }
    }
  }
  assert.deepEqual(violations, [], `Module-level Promise caches risk dropped-request isolate poisoning:\n${violations.join("\n")}`);
});

test("caches.default is only used in audited media/posts files and media checks DB permission", () => {
  const ALLOWED_CACHE_FILES = new Set(["media.ts", "posts.ts"]);
  const unexpected: string[] = [];
  for (const file of walkTs(SERVER_DIR)) {
    const rel = file.slice(SERVER_DIR.length + 1);
    const text = readFileSync(file, "utf8");
    if (text.includes("caches.default") && !ALLOWED_CACHE_FILES.has(rel)) {
      unexpected.push(rel);
    }
  }
  assert.deepEqual(unexpected, [], `Unexpected caches.default usage (must enforce auth/media row check): ${unexpected.join(", ")}`);

  const media = readFileSync(join(SERVER_DIR, "media.ts"), "utf8");
  assert.match(media, /FROM media WHERE/i, "media.ts must still check the media table on cached reads");
});

test("server SQL avoids magic fid != 0 / fid > 0 literals (use FEEDBACK_FID)", () => {
  const violations: string[] = [];
  for (const file of walkTs(SERVER_DIR)) {
    const rel = file.slice(SERVER_DIR.length + 1);
    if (rel === "migrations.ts" || rel === "schema.ts") continue;
    const lines = readFileSync(file, "utf8").split("\n");
    for (let i = 0; i < lines.length; i += 1) {
      if (/\bfid\s*(!=|>)\s*0\b/.test(lines[i]!)) {
        violations.push(`${rel}:${i + 1}: ${lines[i]!.trim()}`);
      }
    }
  }
  assert.deepEqual(violations, [], `Use FEEDBACK_FID instead of magic 0 in SQL:\n${violations.join("\n")}`);
});

test("server only calls outbound fetch() in audited relay/media files", () => {
  const ALLOWED_OUTBOUND_FETCH = new Set(["push.ts", "media.ts"]);
  const unexpected: string[] = [];
  for (const file of walkTs(SERVER_DIR)) {
    const rel = file.slice(SERVER_DIR.length + 1);
    if (ALLOWED_OUTBOUND_FETCH.has(rel)) continue;
    const lines = readFileSync(file, "utf8").split("\n");
    for (let i = 0; i < lines.length; i += 1) {
      const line = lines[i]!;
      if (/(?<![.\w])fetch\(/.test(line) && !/\b(async|override)\s+fetch\(/.test(line)) {
        unexpected.push(`${rel}:${i + 1}: ${line.trim()}`);
      }
    }
  }
  assert.deepEqual(unexpected, [], `Unexpected outbound fetch() in server (network must not fetch arbitrary URLs):\n${unexpected.join("\n")}`);
});

test("web app avoids raw innerHTML and dangerouslySetInnerHTML sinks", () => {
  const violations: string[] = [];
  for (const file of walkCode(WEB_SRC_DIR)) {
    const rel = file.slice(WEB_SRC_DIR.length + 1);
    const lines = readFileSync(file, "utf8").split("\n");
    for (let i = 0; i < lines.length; i += 1) {
      if (/\bdangerouslySetInnerHTML\b|\.innerHTML\s*=/.test(lines[i]!)) {
        violations.push(`${rel}:${i + 1}: ${lines[i]!.trim()}`);
      }
    }
  }
  assert.deepEqual(violations, [], `Avoid raw HTML injection sinks in network/web/src:\n${violations.join("\n")}`);
});
