import type { Context } from "./env.ts";
import { gifPlayback } from "./imagebytes.ts";

export const loopKey = (id: string) => `${id}/inline-v1.mp4`;

// Avoid retaining an unexpectedly large encoder response in Worker memory.
async function smaller(response: Response, limit: number) {
  if (!response.ok || !response.body || !response.headers.get("content-type")?.startsWith("video/mp4")) {
    throw new Error("No MP4 from encoder");
  }
  const reader = response.body.getReader();
  let size = 0;
  const out = new Uint8Array(limit);
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    if (size + value.length >= limit) { await reader.cancel(); return null; }
    out.set(value, size);
    size += value.length;
  }
  if (size < 12 || String.fromCharCode(...out.subarray(4, 8)) !== "ftyp") throw new Error("Invalid MP4");
  return out.subarray(0, size);
}

/** One durable job per attached image. A dropped waitUntil is retried by the hourly sweep. */
export async function prepareLoop(c: Context, id: string, read?: R2ObjectBody) {
  const bucket = c.env.MEDIA, encoder = c.env.LOOP_ENCODER;
  if (!bucket || !encoder) { await read?.body.cancel(); return; }
  const claim = await c.db.prepare(`UPDATE media SET loop_lease = ?2, loop_tries = loop_tries + 1
    WHERE id = ?1 AND type = 'image/gif' AND kind = 'upload' AND uses > 0
    AND loop_bytes IS NULL AND loop_lease <= ?3 RETURNING loop_tries`)
    .bind(id, c.now + 300, c.now).first<{ loop_tries: number }>();
  if (!claim) { await read?.body.cancel(); return; }
  let result = 0;
  const key = loopKey(id);
  try {
    const existing = await bucket.head(key);
    if (existing) {
      result = existing.size;
      await read?.body.cancel();
    } else {
      const original = read ?? await bucket.get(`${id}/original`);
      if (!original) throw new Error("Missing source");
      const data = new Uint8Array(await original.arrayBuffer());
      const info = gifPlayback(data);
      if (!info.animated) result = -1;
      if (info.convert && claim.loop_tries <= 3) {
        const response = await encoder.input(new Response(data).body!)
          .transform({ width: 640, height: 640, fit: "scale-down" })
          .output({ mode: "video", audio: false }).response();
        const video = await smaller(response, data.length);
        if (video) {
          await bucket.put(key, video, { httpMetadata: { contentType: "video/mp4" } });
          result = video.length;
        }
      }
    }
  } catch {
    console.warn("GIF conversion failed", id, claim.loop_tries);
    if (claim.loop_tries < 3) return;
  }
  const updated = await c.db.prepare("UPDATE media SET loop_bytes = ? WHERE id = ? AND loop_tries = ? RETURNING id")
    .bind(result, id, claim.loop_tries).first();
  if (!updated && result > 0 && !await c.db.prepare("SELECT 1 FROM media WHERE id = ?").bind(id).first()) await bucket.delete(key);
}

export async function retryLoops(c: Context) {
  if (!c.env.LOOP_ENCODER) return;
  const pending = await c.db.prepare(`SELECT id FROM media WHERE type = 'image/gif' AND loop_bytes IS NULL
    AND uses > 0 AND kind = 'upload' AND loop_lease <= ? ORDER BY loop_lease LIMIT 6`).bind(c.now).all<{ id: string }>();
  for (const row of pending.results) await prepareLoop(c, row.id);
}
