import { CAP, GLYPHS, KERNS, LABEL, UNITS } from "./cardglyphs.ts";
import type { Context } from "./env.ts";
import { CARD_KEY } from "./icon.ts";
import { DOORWAY, tileColors } from "../protocol/tile.ts";

/**
 * The picture a link preview shows for an invite: "You're invited to join", the network's name, and its
 * picture, or its letter without one. A Worker has no canvas, so this draws it:
 * outlines from Inter filled into pixels, and a PNG round them. `IMAGES` only reads the network's picture.
 */

export const CARD = { width: 1200, height: 630 };
const TILE = { x: 96, size: 256, radius: 67 };
const TEXT_X = 416;
const TEXT_WIDTH = CARD.width - TEXT_X - TILE.x;
const LABEL_SIZE = 40;
const NAME_SIZES = [96, 80, 64];
const GAP = 24;
const PAPER = [253, 251, 247] as const;
const INK = [10, 47, 29] as const;
const SECONDARY = [80, 102, 91] as const;
/** Raise it when the drawing changes, so kept pictures are drawn again. */
const DESIGN = 2;
/** How long the network's picture can take to read, before a preview gets it by itself. */
const READ_MS = 5000;

type Color = readonly [number, number, number];

/** What the picture is of, and what names it: it changes when the name, the network's picture or the drawing does. */
export async function cardVersion(name: string, icon: string | null): Promise<string> {
  const hash = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(JSON.stringify([DESIGN, name, icon])));
  return [...new Uint8Array(hash, 0, 8)].map((byte) => byte.toString(16).padStart(2, "0")).join("");
}

/** Whether Inter here has every letter of the name. Without one, a preview has no such picture. */
export const canDraw = (name: string) => name.trim() !== "" && [...name].every((letter) => Object.hasOwn(GLYPHS, letter));

/** The card, kept in the bucket once drawn. Null when the network has a picture that can't be read. */
export async function card(context: Context, name: string, icon: string | null): Promise<Uint8Array | null> {
  const bucket = context.env.MEDIA;
  const version = await cardVersion(name, icon);
  try {
    const kept = await bucket?.get(CARD_KEY);
    if (kept?.customMetadata?.version === version) return new Uint8Array(await kept.arrayBuffer());
  } catch (error) {
    console.error("reading the invite card failed", String(error));
  }
  const picture = icon ? await readIcon(context) : null;
  if (icon && !picture) return null;
  const png = await drawCard(name, picture);
  if (bucket) {
    context.waitUntil(bucket.put(CARD_KEY, png, { httpMetadata: { contentType: "image/png" }, customMetadata: { version } })
      .catch((error: unknown) => console.error("keeping the invite card failed", String(error))));
  }
  return png;
}

/** The network's picture as the tile's pixels, red, green, blue and alpha. Null when it can't be read, or not in time. */
async function readIcon(context: Context): Promise<Uint8Array | null> {
  const { MEDIA, IMAGES } = context.env;
  if (!MEDIA || !IMAGES) return null;
  let timer: ReturnType<typeof setTimeout> | undefined;
  const timeout = new Promise<never>((_, reject) => {
    timer = setTimeout(() => reject(new Error("timed out")), READ_MS);
  });
  const read = async () => {
    const object = await MEDIA.get("network/icon");
    if (!object) return null;
    const result = await IMAGES.input(object.body)
      .transform({ width: TILE.size, height: TILE.size, fit: "cover" })
      .output({ format: "image/png" });
    const file = new Uint8Array(await new Response(result.image()).arrayBuffer());
    const pixels = await readPNG(file, TILE.size);
    if (!pixels) console.error("invite card's picture is a PNG it can't read", file.length, [...file.subarray(16, 29)].join(" "));
    return pixels;
  };
  try {
    return await Promise.race([read(), timeout]);
  } catch (error) {
    console.error("invite card's picture failed", String(error));
    return null;
  } finally {
    if (timer !== undefined) clearTimeout(timer);
  }
}

export async function drawCard(name: string, picture: Uint8Array | null): Promise<Uint8Array> {
  const pixels = new Uint8Array(CARD.width * CARD.height * 3);
  pixels.set(PAPER);
  for (let done = 3; done < pixels.length; done *= 2) pixels.copyWithin(done, 0, done);
  const top = (CARD.height - TILE.size) / 2;
  drawTile(pixels, top, picture, name);
  if (!picture) {
    const letter = [...name.trim()][0]!;
    const capital = letter.toUpperCase();
    const glyph = Object.hasOwn(GLYPHS, capital) ? capital : letter;
    const scale = TILE.size / DOORWAY.size;
    const size = DOORWAY.letter.size * scale;
    fill(pixels, [{ path: GLYPHS[glyph]![0], x: TILE.x + (TILE.size - (GLYPHS[glyph]![1] * size) / UNITS) / 2, y: top + DOORWAY.letter.baseline * scale, size }], PAPER);
  }
  const { size, lines } = fit(name.trim().replace(/\s+/g, " "));
  const leading = Math.round(size * 1.125);
  const block = capHeight(LABEL_SIZE) + GAP + capHeight(size) + (lines.length - 1) * leading;
  let baseline = (CARD.height - block) / 2 + capHeight(LABEL_SIZE);
  fill(pixels, [{ path: LABEL, x: TEXT_X, y: baseline, size: LABEL_SIZE }], SECONDARY);
  baseline += GAP + capHeight(size);
  for (const line of lines) {
    // A letter's own space at its left would set a large name in from the line above it.
    fill(pixels, glyphsOf(line, size).map((glyph) => ({ ...glyph, x: TEXT_X + glyph.x - size * 0.045, y: baseline, size })), INK);
    baseline += leading;
  }
  return png(pixels);
}

const capHeight = (size: number) => (CAP * size) / UNITS;

/** Where each letter of a line starts, and where the line ends. */
function measure(line: string, size: number) {
  const letters = [...line];
  let x = 0;
  const starts = letters.map((letter, at) => {
    const start = x;
    const next = letters[at + 1];
    let kern = 0;
    if (next) for (const [by, seconds] of Object.entries(KERNS[letter] ?? {})) if (seconds.includes(next)) kern = Number(by);
    x += ((GLYPHS[letter]![1] + kern) * size) / UNITS - size * 0.02;
    return { path: GLYPHS[letter]![0], x: start };
  });
  return { starts, width: x };
}
const glyphsOf = (line: string, size: number) => measure(line, size).starts;

/** The largest size that holds the name on one line, then on two, then two lines of the smallest cut with an ellipsis. */
function fit(name: string): { size: number; lines: string[] } {
  const fits = (line: string, size: number) => measure(line, size).width <= TEXT_WIDTH;
  for (const size of NAME_SIZES.slice(0, 2)) if (fits(name, size)) return { size, lines: [name] };
  for (const size of NAME_SIZES.slice(1)) {
    const words = name.split(" ");
    let first = "";
    while (words.length && fits(`${first} ${words[0]}`.trim(), size)) first = `${first} ${words.shift()}`.trim();
    const rest = words.join(" ");
    if (first && fits(rest, size)) return { size, lines: rest ? [first, rest] : [first] };
  }
  const size = NAME_SIZES.at(-1)!;
  const longest = (text: string, end = "") => {
    const letters = [...text];
    while (letters.length > 1 && !fits(letters.join("").trimEnd() + end, size)) letters.pop();
    return letters.join("");
  };
  let first = longest(name);
  // Break at a space where there is one.
  if (first.includes(" ")) first = first.slice(0, first.lastIndexOf(" "));
  const rest = name.slice(first.length).trimStart();
  return { size, lines: [first, fits(rest, size) ? rest : `${longest(rest, "…").trimEnd()}…`] };
}

/** The rounded square: the network's picture, over paper where it's clear, or the doorway for its letter. */
function drawTile(pixels: Uint8Array, top: number, picture: Uint8Array | null, name: string) {
  const { x: left, size, radius } = TILE;
  const colors = tileColors(name);
  const [ground, arch, sun] = [rgb(colors.ground), rgb(colors.arch), rgb(colors.sun)];
  const scale = size / DOORWAY.size;
  /** How much of a pixel is in a circle, or in the doorway standing on it. */
  const within = (shape: { x: number; y: number; r: number }, x: number, y: number, stands = false) =>
    Math.min(1, Math.max(0, shape.r * scale - Math.hypot(x + 0.5 - shape.x * scale, stands ? Math.min(0, y + 0.5 - shape.y * scale) : y + 0.5 - shape.y * scale) + 0.5));
  for (let y = 0; y < size; y++) {
    for (let x = 0; x < size; x++) {
      const dx = Math.max(radius - x - 0.5, x + 0.5 - (size - radius), 0);
      const dy = Math.max(radius - y - 0.5, y + 0.5 - (size - radius), 0);
      const inside = dx && dy ? Math.min(1, Math.max(0, radius - Math.sqrt(dx * dx + dy * dy) + 0.5)) : 1;
      if (!inside) continue;
      const from = (y * size + x) * 4;
      const amount = picture ? (inside * picture[from + 3]!) / 255 : inside;
      const to = ((top + y) * CARD.width + left + x) * 3;
      const [bySun, byArch] = picture ? [0, 0] : [within(DOORWAY.sun, x, y), within(DOORWAY.arch, x, y, true)];
      for (let part = 0; part < 3; part++) {
        const lit = ground[part]! + (sun[part]! - ground[part]!) * bySun;
        const color = picture ? picture[from + part]! : lit + (arch[part]! - lit) * byArch;
        pixels[to + part]! += (color - pixels[to + part]!) * amount;
      }
    }
  }
}

const rgb = (hex: string): Color => [1, 3, 5].map((at) => parseInt(hex.slice(at, at + 2), 16)) as unknown as Color;

function blend(pixels: Uint8Array, pixel: number, color: Color, amount: number) {
  for (let part = 0; part < 3; part++) {
    const at = pixel * 3 + part;
    pixels[at] = Math.round(pixels[at]! + (color[part]! - pixels[at]!) * amount);
  }
}

interface Shape {
  path: string;
  x: number;
  y: number;
  size: number;
}

/**
 * Fills outlines, smooth at their edges: each edge adds how much of every pixel it covers to `cover`, and a
 * running sum along each row turns that into what's inside. Only the rows the shapes touch are kept.
 */
function fill(pixels: Uint8Array, shapes: Shape[], color: Color) {
  const { width, height } = CARD;
  const cover = new Float32Array((width + 1) * height);
  let [low, high] = [height, 0];
  const edge = (x0: number, y0: number, x1: number, y1: number) => {
    if (y0 === y1) return;
    const down = y0 < y1 ? 1 : -1;
    if (down < 0) [x0, y0, x1, y1] = [x1, y1, x0, y0];
    const slope = (x1 - x0) / (y1 - y0);
    low = Math.min(low, Math.max(0, Math.floor(y0)));
    high = Math.max(high, Math.min(height, Math.ceil(y1)));
    for (let row = Math.max(0, Math.floor(y0)); row < Math.min(height, Math.ceil(y1)); row++) {
      const from = Math.max(y0, row);
      const to = Math.min(y1, row + 1);
      const tall = (to - from) * down;
      const a = x0 + (from - y0) * slope;
      const b = x0 + (to - y0) * slope;
      const [left, right] = a < b ? [a, b] : [b, a];
      const start = row * (width + 1);
      const first = Math.max(0, Math.min(width - 1, Math.floor(left)));
      const last = Math.max(first, Math.min(width - 1, Math.ceil(right) - 1));
      // How much of the row's height is to the left of each pixel's right side, less what the ones before it had.
      let before = 0;
      for (let column = first; column <= last; column++) {
        const share = column === last ? 1 : (column + 1 - left) / (right - left);
        // The part of the pixel right of the edge, taking the edge's middle within it.
        const middle = (Math.max(left, column) + Math.min(right, column + 1)) / 2 - column;
        const part = (share - before) * tall;
        cover[start + column]! += part * (1 - middle);
        cover[start + column + 1]! += part * middle;
        before = share;
      }
    }
  };
  for (const { path, x, y, size } of shapes) {
    const scale = size / UNITS;
    outline(path, (x0, y0, x1, y1) => edge(x + x0 * scale, y - y0 * scale, x + x1 * scale, y - y1 * scale));
  }
  for (let row = low; row < high; row++) {
    let sum = 0;
    for (let column = 0; column < width; column++) {
      sum += cover[row * (width + 1) + column]!;
      const amount = Math.min(1, Math.abs(sum));
      if (amount > 0.004) blend(pixels, row * width + column, color, amount);
    }
  }
}

/** An outline's straight edges, its curves cut into eight. The path is absolute: M, L, H, V, Q and Z. */
function outline(path: string, edge: (x0: number, y0: number, x1: number, y1: number) => void) {
  let [x, y, startX, startY] = [0, 0, 0, 0];
  const line = (toX: number, toY: number) => {
    edge(x, y, toX, toY);
    [x, y] = [toX, toY];
  };
  for (const [, command, rest] of path.matchAll(/([MLHVQZ])([^MLHVQZ]*)/g)) {
    const n = (rest!.match(/-?\d+/g) ?? []).map(Number);
    if (command === "M") {
      [x, y, startX, startY] = [n[0]!, n[1]!, n[0]!, n[1]!];
      // More points after a move's are lines.
      for (let at = 2; at < n.length; at += 2) line(n[at]!, n[at + 1]!);
    } else if (command === "L") for (let at = 0; at < n.length; at += 2) line(n[at]!, n[at + 1]!);
    else if (command === "H") for (const to of n) line(to, y);
    else if (command === "V") for (const to of n) line(x, to);
    else if (command === "Q") for (let at = 0; at < n.length; at += 4) {
      const [fromX, fromY, midX, midY, toX, toY] = [x, y, n[at]!, n[at + 1]!, n[at + 2]!, n[at + 3]!];
      for (let step = 1; step <= 8; step++) {
        const t = step / 8;
        line((1 - t) ** 2 * fromX + 2 * t * (1 - t) * midX + t * t * toX, (1 - t) ** 2 * fromY + 2 * t * (1 - t) * midY + t * t * toY);
      }
    } else line(startX, startY);
  }
}

let crcs: Uint32Array | undefined;
function crc(bytes: Uint8Array) {
  crcs ??= Uint32Array.from({ length: 256 }, (_, n) => {
    for (let bit = 0; bit < 8; bit++) n = n & 1 ? 0xedb88320 ^ (n >>> 1) : n >>> 1;
    return n;
  });
  let sum = 0xffffffff;
  for (const byte of bytes) sum = crcs[(sum ^ byte) & 255]! ^ (sum >>> 8);
  return (sum ^ 0xffffffff) >>> 0;
}

async function png(pixels: Uint8Array): Promise<Uint8Array> {
  const { width, height } = CARD;
  const rows = new Uint8Array((width * 3 + 1) * height);
  for (let row = 0; row < height; row++) rows.set(pixels.subarray(row * width * 3, (row + 1) * width * 3), row * (width * 3 + 1) + 1);
  const packed = new Uint8Array(await new Response(new Blob([rows]).stream().pipeThrough(new CompressionStream("deflate"))).arrayBuffer());
  const header = new Uint8Array(13);
  const view = new DataView(header.buffer);
  view.setUint32(0, width);
  view.setUint32(4, height);
  header.set([8, 2, 0, 0, 0], 8);
  const chunk = (type: string, data: Uint8Array) => {
    const out = new Uint8Array(data.length + 12);
    const at = new DataView(out.buffer);
    at.setUint32(0, data.length);
    out.set(new TextEncoder().encode(type), 4);
    out.set(data, 8);
    at.setUint32(data.length + 8, crc(out.subarray(4, data.length + 8)));
    return out;
  };
  const parts = [new Uint8Array([137, 80, 78, 71, 13, 10, 26, 10]), chunk("IHDR", header), chunk("IDAT", packed), chunk("IEND", new Uint8Array())];
  return new Uint8Array(await new Blob(parts).arrayBuffer());
}

/**
 * A square PNG's pixels, red, green, blue and alpha, or null when it isn't `size` across or is a kind `IMAGES`
 * doesn't make (interlaced, or 16 bits). It could give the pixels as they are, but not on a local run.
 */
export async function readPNG(file: Uint8Array, size: number): Promise<Uint8Array | null> {
  const view = new DataView(file.buffer, file.byteOffset, file.byteLength);
  const [bits, kind] = [file[24]!, file[25]!];
  const channels = { 0: 1, 2: 3, 3: 1, 4: 2, 6: 4 }[kind];
  if (view.getUint32(16) !== size || view.getUint32(20) !== size || file[28] !== 0 || !channels || bits > 8 || (bits < 8 && channels > 1)) return null;
  let palette = new Uint8Array();
  let clear = new Uint8Array();
  const packed: Uint8Array[] = [];
  for (let at = 8; at + 12 <= file.length; at += view.getUint32(at) + 12) {
    const type = String.fromCharCode(...file.subarray(at + 4, at + 8));
    const data = file.slice(at + 8, at + 8 + view.getUint32(at));
    if (type === "PLTE") palette = data;
    else if (type === "tRNS" && kind === 3) clear = data;
    else if (type === "IDAT") packed.push(data);
  }
  const rows = new Uint8Array(await new Response(new Blob(packed).stream().pipeThrough(new DecompressionStream("deflate"))).arrayBuffer());
  const wide = Math.ceil((size * channels * bits) / 8);
  const step = Math.max(1, (channels * bits) / 8);
  if (rows.length !== (wide + 1) * size) return null;
  const out = new Uint8Array(size * size * 4);
  let above = new Uint8Array(wide);
  for (let y = 0; y < size; y++) {
    const filter = rows[y * (wide + 1)]!;
    const row = rows.subarray(y * (wide + 1) + 1, (y + 1) * (wide + 1));
    for (let at = 0; at < wide; at++) {
      const left = at >= step ? row[at - step]! : 0;
      const up = above[at]!;
      const corner = at >= step ? above[at - step]! : 0;
      if (filter === 1) row[at]! += left;
      else if (filter === 2) row[at]! += up;
      else if (filter === 3) row[at]! += (left + up) >> 1;
      else if (filter === 4) {
        const [byLeft, byUp, byCorner] = [Math.abs(up - corner), Math.abs(left - corner), Math.abs(left + up - 2 * corner)];
        row[at]! += byLeft <= byUp && byLeft <= byCorner ? left : byUp <= byCorner ? up : corner;
      }
    }
    above = row;
    for (let x = 0; x < size; x++) {
      const to = (y * size + x) * 4;
      if (kind === 2 || kind === 6) out.set([row[x * channels]!, row[x * channels + 1]!, row[x * channels + 2]!, kind === 6 ? row[x * 4 + 3]! : 255], to);
      else {
        const value = bits === 8 ? row[x * channels]! : (row[(x * bits) >> 3]! >> (8 - bits - ((x * bits) & 7))) & ((1 << bits) - 1);
        if (kind === 3) out.set([palette[value * 3]!, palette[value * 3 + 1]!, palette[value * 3 + 2]!, clear[value] ?? 255], to);
        else {
          const gray = (value * 255) / ((1 << bits) - 1);
          out.set([gray, gray, gray, kind === 4 ? row[x * 2 + 1]! : 255], to);
        }
      }
    }
  }
  return out;
}
