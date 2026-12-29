import assert from "node:assert/strict";
import { test } from "node:test";
import { inflateSync } from "node:zlib";
import { canDraw, CARD, drawCard } from "../src/server/card.ts";

/** An invite's picture (src/server/card.ts), read back from its PNG: whether each pixel isn't paper. */
async function drawn(name: string, picture: Uint8Array | null = null) {
  const png = await drawCard(name, picture);
  const length = new DataView(png.buffer).getUint32(33);
  const rows = inflateSync(png.subarray(41, 41 + length));
  const at = (x: number, y: number) => [...rows.subarray(y * (CARD.width * 3 + 1) + 1 + x * 3).subarray(0, 3)];
  let [left, right] = [CARD.width, 0];
  for (let y = 0; y < CARD.height; y++) for (let x = 400; x < CARD.width; x++) if (at(x, y)[0]! < 120) [left, right] = [Math.min(left, x), Math.max(right, x)];
  return { at, left, right };
}

test("every name stays inside the picture's margins, however long", async () => {
  for (const name of ["a", "Porch", "Saturday Morning Soccer", "W".repeat(64), "Wide words ".repeat(5).trim(), "x " + "M".repeat(62)]) {
    const { left, right } = await drawn(name);
    assert.ok(left >= 410 && right <= CARD.width - 90, `${name}: ${left} to ${right}`);
  }
});

test("the tile is the network's picture, over paper where it's clear, with round corners", async () => {
  const blue = new Uint8Array(256 * 256 * 4).map((_, at) => [0, 0, 255, 255][at % 4]!);
  const filled = await drawn("Cabin", blue);
  assert.deepEqual(filled.at(224, 315), [0, 0, 255]);
  assert.deepEqual(filled.at(97, 188), [253, 251, 247], "a corner");
  assert.deepEqual((await drawn("Cabin", new Uint8Array(256 * 256 * 4))).at(224, 315), [253, 251, 247], "clear");
  const porch = await drawn("Porch");
  assert.deepEqual([porch.at(110, 260), porch.at(299, 243), porch.at(150, 400)], [[27, 63, 102], [242, 192, 120], [58, 114, 168]], "ground, sun and doorway behind a letter");
});

test("only names in letters it has can be drawn", () => {
  for (const name of ["Porch", "Ångström & Çelik", "Ann's “Cabin”"]) assert.ok(canDraw(name), name);
  for (const name of ["", " ", "Кухня", "Home 🏠"]) assert.ok(!canDraw(name), name);
});
