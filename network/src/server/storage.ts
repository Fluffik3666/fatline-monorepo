import { storageLimit } from "../protocol/storage-limit.ts";
import type { Env } from "./env.ts";
import { problem } from "./http.ts";

/**
 * STORAGE_LIMIT_GB: a hard limit on what the bucket holds. R2 has none of its own, and charges for what's past
 * its free allowance. Every write in this server goes through `env.MEDIA`, so the limit wraps that: each
 * object's size is set aside in `stored` before it's written, in one statement that adds nothing if the total
 * would pass the limit. D1 runs writes one at a time, so uploads sent together can't pass it between them.
 */

/** How long a value to write is. A stream doesn't say, so none is taken under a limit. */
function sizeOf(value: unknown): number {
  if (value === null) return 0;
  if (typeof value === "string") return new TextEncoder().encode(value).length;
  if (value instanceof ArrayBuffer || ArrayBuffer.isView(value)) return value.byteLength;
  if (value instanceof Blob) return value.size;
  throw new Error("Under STORAGE_LIMIT_GB, write bytes whose length is known.");
}

export function withStorageLimit(env: Env): Env {
  const limit = storageLimit(env.STORAGE_LIMIT_GB), bucket = env.MEDIA;
  if (limit === null || !bucket) return env;
  const release = (keys: string[]) => env.DB.prepare("DELETE FROM stored WHERE key IN (SELECT value FROM json_each(?))").bind(JSON.stringify(keys)).run();
  const limited = {
    get: bucket.get.bind(bucket),
    head: bucket.head.bind(bucket),
    async put(key: string, value: unknown, options?: R2PutOptions) {
      const bytes = sizeOf(value);
      const before = await env.DB.prepare("SELECT bytes FROM stored WHERE key = ?").bind(key).first<{ bytes: number }>();
      const kept = await env.DB.prepare(`INSERT INTO stored (key, bytes) SELECT ?1, ?2
          WHERE (SELECT bytes FROM stored_total WHERE one = 1) - COALESCE((SELECT bytes FROM stored WHERE key = ?1), 0) + ?2 <= ?3
          ON CONFLICT (key) DO UPDATE SET bytes = excluded.bytes`).bind(key, bytes, limit).run();
      if (kept.meta.changes === 0) throw problem("storage-full");
      try {
        return await bucket.put(key, value as ArrayBuffer, options);
      } catch (error) {
        // It may have been written all the same. Counting it until it's deleted errs on the side of the limit,
        // but one that was never there would stay counted, so only a key nothing will delete is let go.
        if (!before && !(await bucket.head(key).catch(() => true))) await release([key]);
        throw error;
      }
    },
    async delete(keys: string | string[]) {
      await bucket.delete(keys);
      // After, so nothing takes the room while it's still there.
      await release(typeof keys === "string" ? [keys] : keys);
    },
  };
  return { ...env, MEDIA: limited as unknown as R2Bucket };
}
