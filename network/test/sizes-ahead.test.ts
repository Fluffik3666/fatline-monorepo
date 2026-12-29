import assert from "node:assert/strict";
import { test } from "node:test";
import type { Context } from "../src/server/env.ts";
import { makeSizesAhead, mediaLinks, serve } from "../src/server/media.ts";

/** A new post's, story's or member's picture has its size made after the answer, so its first viewer doesn't wait. */

const ID = "BBBBBBBBBBBBBBBBBBBBBB";
const PNG = Uint8Array.of(0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a);
const AVIF = Uint8Array.of(0, 0, 0, 0x1c, 0x66, 0x74, 0x79, 0x70);

function network(type = "image/png") {
  const kept = new Map<string, { bytes: Uint8Array; type: string }>([[`${ID}/original`, { bytes: PNG, type }]]);
  const made: string[] = [];
  const waits: Promise<unknown>[] = [];
  const context = {
    host: "cabin.example",
    now: Math.floor(Date.now() / 1000),
    waitUntil: (work: Promise<unknown>) => void waits.push(work),
    db: { prepare: () => ({ bind: () => ({ first: async () => ({ type }) }) }) },
    env: {
      MEDIA_SECRET: "test-secret",
      MEDIA: {
        head: async (key: string) => (kept.has(key) ? {} : null),
        get: async (key: string) => {
          const found = kept.get(key);
          return found ? { body: new Response(found.bytes).body, httpMetadata: { contentType: found.type } } : null;
        },
        put: async (key: string, bytes: Uint8Array, options: { httpMetadata: { contentType: string } }) =>
          void kept.set(key, { bytes, type: options.httpMetadata.contentType }),
      },
      IMAGES: {
        input: () => ({
          transform: (transform: { width: number }) => ({
            output: (output: { format: string }) => {
              made.push(`${transform.width} ${output.format}`);
              return { image: () => new Response(AVIF).body };
            },
          }),
        }),
      },
    },
  } as unknown as Context;
  return { context, kept, made, settle: () => Promise.all(waits.splice(0)) };
}

test("a posted picture's display size is made after the answer, and its first load reads it", async () => {
  const { context, kept, made, settle } = network();
  makeSizesAhead(context, [ID, ID]);
  await settle();
  assert.deepEqual(made, ["1280 image/avif"], "made once");
  assert.equal(kept.get(`${ID}/display.avif`)?.type, "image/avif");

  const link = (await mediaLinks(context)).link(ID, "display");
  const response = await serve(context, new Request(link, { headers: { accept: "image/avif,image/webp,image/*;q=0.8" } }), ID, "display");
  await settle();
  assert.equal(response.headers.get("content-type"), "image/avif");
  assert.deepEqual(new Uint8Array(await response.arrayBuffer()), AVIF);
  assert.equal(made.length, 1, "not made again");
});

test("a member's new picture gets the small size everyone sees it at", async () => {
  const { context, kept, made, settle } = network();
  makeSizesAhead(context, [ID], "thumb");
  await settle();
  assert.deepEqual(made, ["192 image/avif"]);
  assert.ok(kept.has(`${ID}/thumb.avif`));
});

test("a size that's already there, a GIF, or a network without resizing makes nothing", async () => {
  const already = network();
  already.kept.set(`${ID}/display.avif`, { bytes: AVIF, type: "image/avif" });
  makeSizesAhead(already.context, [ID]);
  await already.settle();
  assert.deepEqual(already.made, []);

  const gif = network("image/gif");
  makeSizesAhead(gif.context, [ID]);
  await gif.settle();
  assert.deepEqual(gif.made, []);
  assert.equal(gif.kept.size, 1);

  const off = network();
  delete (off.context.env as { IMAGES?: unknown }).IMAGES;
  makeSizesAhead(off.context, [ID]);
  await off.settle();
  assert.equal(off.kept.size, 1);
});

test("GIF conversion persists one smaller, silent clip and serves signed HEAD and ranges", async () => {
  const { animation } = await import("./handmade.ts");
  const { prepareLoop } = await import("../src/server/loops.ts");
  const gif = animation(1, 3);
  const video = new Uint8Array([0, 0, 0, 12, 102, 116, 121, 112, 105, 115, 111, 109]);
  let bytes: number | null = null, encodes = 0, reads = 0;
  let saved: Uint8Array | undefined;
  const c = {
    host: "cabin.example", now: Math.floor(Date.now() / 1000),
    waitUntil: () => {},
    db: { prepare: (sql: string) => ({ bind: (first: number) => ({ first: () => {
      if (sql.includes("RETURNING loop_tries")) return bytes === null ? { loop_tries: 1 } : null;
      if (sql.includes("SET loop_bytes")) { bytes = first; return { id: ID }; }
      return { type: "image/gif", loop_bytes: bytes };
    } }) }) },
    env: {
      MEDIA_SECRET: "test-secret",
      MEDIA: {
        head: () => saved ? { size: saved.length } : null,
        get: (key: string, options: { range: { offset: number; length: number } }) => {
          if (key.endsWith("original")) return new Response(gif);
          reads++;
          const { offset, length } = options.range;
          return new Response(saved!.slice(offset, offset + length));
        },
        put: (_: string, data: Uint8Array) => { saved = data; },
      },
      LOOP_ENCODER: { input: () => ({ transform: (size: object) => ({ output: (mode: object) => {
        assert.deepEqual(size, { width: 640, height: 640, fit: "scale-down" });
        assert.deepEqual(mode, { mode: "video", audio: false });
        encodes++;
        return { response: () => new Response(video, { headers: { "content-type": "video/mp4" } }) };
      } }) }) },
    },
  } as unknown as Context;
  await prepareLoop(c, ID);
  await prepareLoop(c, ID);
  assert.deepEqual(saved, video);
  assert.equal(encodes, 1);
  const url = (await mediaLinks(c)).link(ID, "loop");
  const read = (init?: RequestInit) => serve(c, new Request(url, init), ID, "loop");
  const head = await read({ method: "HEAD" });
  assert.equal(head.headers.get("content-length"), "12");
  assert.equal(head.body, null);
  assert.equal(reads, 0);
  const partial = await read({ headers: { range: "bytes=4-7" } });
  assert.equal(partial.status, 206);
  assert.equal(partial.headers.get("content-range"), "bytes 4-7/12");
  assert.equal(await partial.text(), "ftyp");
  assert.equal((await read({ headers: { range: "bytes=12-" } })).status, 416);
  assert.deepEqual(new Uint8Array(await (await read()).arrayBuffer()), video);
});
