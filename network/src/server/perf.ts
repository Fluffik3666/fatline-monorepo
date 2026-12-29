import { appHeader } from "./appversion.ts";
import { diagnosticsOn } from "./env.ts";
import type { Context, Viewer } from "./env.ts";
import { badRequest, noContent, readJSON } from "./http.ts";
import { countDaily, DAILY, dailyCountStatement } from "./daily.ts";

/**
 * Anonymous client speed telemetry (docs/NETWORK.md, Diagnostics): real-device timings and
 * MetricKit summaries sent by the apps via `POST /perf`, kept only with DIAGNOSTICS=on, for whoever runs the
 * network to read from its database. Stores zero PII (no FID, username, or post content).
 */

export const PERF_METRICS = [
  "pre_main_ms",
  "cold_launch_to_feed",
  "warm_wake_to_fresh",
  "network_switch",
  "thread_open",
  "story_open",
  "send_to_dismiss",
  "send_to_ack",
  "image_first_paint",
  "scroll_hitch_live",
  "main_hang_ms",
  "mx_launch_p95",
  "mx_scroll_hitch",
  "mx_peak_mb",
  "mx_hang_p95",
  "mx_oom_exits",
  "mx_disk_writes_mb",
  // Where a cold launch's time goes, sent with cold_launch_to_feed.
  "launch_app_init_ms",
  "launch_keychain_ms",
  "launch_kept_ms",
  "launch_model_ms",
  "launch_model_inits",
  "launch_root_ms",
  "launch_feed_appear_ms",
  "cold_launch_kept",
  "cold_launch_read",
  "cold_launch_bg",
  // A feed read split: polls apart from wakes, and a wake's request (plus connection/protocol) and the network's part.
  "feed_read",
  "feed_request",
  "feed_request_full",
  "feed_request_304",
  "feed_request_reused",
  "feed_request_new",
  "feed_request_h3",
  "feed_request_h2",
  "feed_request_h1",
  "feed_server",
  // Thread open split: drawn immediately from a kept copy vs. waited on a network read.
  "thread_open_kept",
  "thread_open_read",
  "thread_read_home",
  "thread_read_activity",
  "thread_read_quote",
  "thread_read_notification",
  "thread_read_other",
  "scroll_home",
  "scroll_activity",
  "scroll_thread",
  "scroll_stories",
  "hitch_image",
  "hitch_layout",
  "hitch_feed",
  "hitch_mixed",
  "hitch_other",
  "feed_dns",
  "feed_connect",
  "feed_tls",
  "feed_wait",
  "feed_download",
  "image_hit_pct",
  "tap_thread",
  "hang_parsed",
  "hang_rejected",
  "stack_send_failed",
] as const;

export type PerfMetric = (typeof PERF_METRICS)[number];

export const PERF_LINKS = ["wifi", "cellular", "constrained", "unknown"] as const;
export type PerfLink = (typeof PERF_LINKS)[number];

const METRIC_SET = new Set<string>(PERF_METRICS);
const LINK_SET = new Set<string>(PERF_LINKS);
const METRIC_RE = /^[a-z0-9_]{1,40}$/;
const DEVICE_RE = /^[A-Za-z0-9,._-]{1,24}$/;
const MAX_BATCH = 50;
const MAX_MS = 600_000;
/**
 * The newest samples kept, from every member. A busy network sends about 20,000 a week, so this holds a few
 * weeks of them.
 */
const KEPT = 60_000;
const DAY = 24 * 60 * 60;

/** What a call stack is of: a hang, a slow launch, a crash, or runaway CPU, as MetricKit reports them. */
export const STACK_KINDS = ["hang", "launch", "crash", "cpu"] as const;
export type StackKind = (typeof STACK_KINDS)[number];
const STACK_KIND_SET = new Set<string>(STACK_KINDS);
const MAX_STACKS = 4;
/** The newest call stacks kept. Each new one past it takes the oldest. */
const STACKS_KEPT = 500;
const FRAMES_CHARACTERS = 6000;
const IMAGES_CHARACTERS = 3000;
/** `binary+hexoffset`, or `...` where the app cut a long stack. */
const FRAME_RE = /^(?:\.\.\.|[A-Za-z0-9._?-]{1,48}\+[0-9a-f]{1,16})$/;
/** `binary=UUID`. */
const IMAGE_RE = /^[A-Za-z0-9._?-]{1,48}=[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}$/;

export interface PerfStackRow {
  time: number;
  app: string;
  device: string;
  kind: StackKind;
  ms: number;
  frames: string;
  images: string;
}

export interface PerfRow {
  time: number;
  app: string;
  device: string;
  link: PerfLink;
  metric: PerfMetric;
  ms: number;
}

/** POST /perf: `{ "device", "samples": [{ "metric", "link", "ms" }] }`. Answers 204, kept or not. */
export async function reportPerf(context: Context, viewer: Viewer, request: Request) {
  if (!diagnosticsOn(context.env)) return noContent();
  const body = await readJSON(request, 8 * 1024);
  const device = typeof body.device === "string" ? body.device.trim() : "";
  if (!DEVICE_RE.test(device)) throw badRequest("device should be a short model name.");
  if (!Array.isArray(body.samples) || body.samples.length === 0 || body.samples.length > MAX_BATCH) {
    throw badRequest(`samples should be 1 to ${MAX_BATCH} items.`);
  }
  const parsed: { metric: PerfMetric; link: PerfLink; ms: number }[] = [];
  for (const raw of body.samples) {
    if (!raw || typeof raw !== "object") throw badRequest("each sample should be an object.");
    const item = raw as Record<string, unknown>;
    if (typeof item.metric !== "string" || !METRIC_RE.test(item.metric)) {
      throw badRequest("invalid perf metric.");
    }
    if (typeof item.link !== "string" || !LINK_SET.has(item.link)) throw badRequest("unknown perf link.");
    if (typeof item.ms !== "number" || !Number.isInteger(item.ms) || item.ms < 0 || item.ms > MAX_MS) {
      throw badRequest(`ms should be an integer from 0 to ${MAX_MS}.`);
    }
    // Skip unknown well-formed metrics so newer app builds don't drop the batch or log 400s on older Workers.
    if (!METRIC_SET.has(item.metric)) continue;
    parsed.push({ metric: item.metric as PerfMetric, link: item.link as PerfLink, ms: item.ms });
  }
  if (parsed.length === 0) return noContent();
  const today = await dailyCountStatement(context, viewer.fid, "perf").first<{ count: number }>();
  if ((today?.count ?? 0) >= DAILY.perf) return noContent();

  const app = appHeader(request);
  const db = context.db;
  const inserts = parsed.map((sample) =>
    db.prepare("INSERT INTO app_perf (time, app, device, link, metric, ms) VALUES (?, ?, ?, ?, ?, ?)")
      .bind(context.now, app, device, sample.link, sample.metric, sample.ms),
  );
  await db.batch([
    ...inserts,
    countDaily(context, viewer.fid, "perf", parsed.length),
    db.prepare(`DELETE FROM app_perf WHERE id <= (SELECT MAX(id) FROM app_perf) - ${KEPT}`),
  ]);
  return noContent();
}

/** Whether every line of `text` matches `line`, within `characters`. Empty passes only when `empty` does. */
function linesMatch(text: unknown, line: RegExp, characters: number, empty: boolean): text is string {
  if (typeof text !== "string" || text.length > characters) return false;
  if (text === "") return empty;
  return text.split("\n").every((each) => line.test(each));
}

/**
 * POST /perf/stacks: `{ "device", "stacks": [{ "kind", "ms", "frames", "images" }] }`, the call stacks
 * behind hangs, slow launches and crashes, as iOS's MetricKit gives them to the app: `frames` is
 * `binary+hexoffset` a line, `images` is `binary=UUID` a line. Offsets into code only, and no FID is
 * kept. Answers 204, kept or not.
 */
export async function reportPerfStacks(context: Context, viewer: Viewer, request: Request) {
  if (!diagnosticsOn(context.env)) return noContent();
  const body = await readJSON(request, 48 * 1024);
  const device = typeof body.device === "string" ? body.device.trim() : "";
  if (!DEVICE_RE.test(device)) throw badRequest("device should be a short model name.");
  if (!Array.isArray(body.stacks) || body.stacks.length === 0 || body.stacks.length > MAX_STACKS) {
    throw badRequest(`stacks should be 1 to ${MAX_STACKS} items.`);
  }
  const parsed: { kind: StackKind; ms: number; frames: string; images: string }[] = [];
  for (const raw of body.stacks) {
    if (!raw || typeof raw !== "object") throw badRequest("each stack should be an object.");
    const item = raw as Record<string, unknown>;
    if (typeof item.kind !== "string" || !METRIC_RE.test(item.kind)) throw badRequest("invalid stack kind.");
    if (typeof item.ms !== "number" || !Number.isInteger(item.ms) || item.ms < 0 || item.ms > MAX_MS) {
      throw badRequest(`ms should be an integer from 0 to ${MAX_MS}.`);
    }
    if (!linesMatch(item.frames, FRAME_RE, FRAMES_CHARACTERS, false)) throw badRequest("frames should be binary+offset lines.");
    if (!linesMatch(item.images, IMAGE_RE, IMAGES_CHARACTERS, true)) throw badRequest("images should be binary=UUID lines.");
    // A kind a newer app sends is skipped, as an unknown metric is.
    if (!STACK_KIND_SET.has(item.kind)) continue;
    parsed.push({ kind: item.kind as StackKind, ms: item.ms, frames: item.frames, images: item.images });
  }
  if (parsed.length === 0) return noContent();
  const today = await dailyCountStatement(context, viewer.fid, "stacks").first<{ count: number }>();
  const kept = parsed.slice(0, Math.max(0, DAILY.stacks - (today?.count ?? 0)));
  if (kept.length === 0) return noContent();

  const app = appHeader(request);
  const db = context.db;
  await db.batch([
    ...kept.map((stack) =>
      db.prepare("INSERT INTO app_perf_stacks (time, app, device, kind, ms, frames, images) VALUES (?, ?, ?, ?, ?, ?, ?)")
        .bind(context.now, app, device, stack.kind, stack.ms, stack.frames, stack.images),
    ),
    countDaily(context, viewer.fid, "stacks", kept.length),
    // Ids only grow while the newest is kept, so this reads only what it deletes.
    db.prepare(`DELETE FROM app_perf_stacks WHERE id <= (SELECT MAX(id) FROM app_perf_stacks) - ${STACKS_KEPT}`),
  ]);
  return noContent();
}

/** Reads recent anonymous perf samples and call stacks, newest first. */
export async function readPerf(context: Context, days = 7): Promise<{ rows: PerfRow[]; stacks: PerfStackRow[] }> {
  const clamped = Math.min(30, Math.max(1, Math.floor(Number.isFinite(days) ? days : 7)));
  const since = context.now - clamped * DAY;
  const [rows, stacks] = await context.db.batch([
    context.db
      .prepare(`SELECT time, app, device, link, metric, ms FROM app_perf WHERE time >= ? ORDER BY id DESC LIMIT ${KEPT}`)
      .bind(since),
    context.db
      .prepare(`SELECT time, app, device, kind, ms, frames, images FROM app_perf_stacks WHERE time >= ? ORDER BY id DESC LIMIT ${STACKS_KEPT}`)
      .bind(since),
  ]);
  return { rows: rows!.results as unknown as PerfRow[], stacks: stacks!.results as unknown as PerfStackRow[] };
}
