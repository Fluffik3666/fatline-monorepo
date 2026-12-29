import assert from "node:assert/strict";
import { describe, test } from "node:test";
import { alice, bob, carol, rejects, useCabin } from "./fixtures.ts";

/** Anonymous client speed telemetry (`POST /perf`, readPerf). */

const ALL_PERF_METRICS = [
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

const HANG = {
  kind: "hang",
  ms: 812,
  frames: "Fatline+1a2b3c\nSwiftUICore+4f00\n...\nlibswiftCore.dylib+9c",
  images: "Fatline=0F8E9A6C-1B2D-4E3F-8A7B-6C5D4E3F2A1B\nSwiftUICore=AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE",
};

const fixture = useCabin({ DIAGNOSTICS: "on", COST_HEADERS: "1" });
const { as } = fixture;

interface PerfData {
  rows: { time: number; app: string; device: string; link: string; metric: string; ms: number }[];
  stacks: { time: number; app: string; device: string; kind: string; ms: number; frames: string; images: string }[];
}

/** What the network keeps (readPerf). */
async function keptPerf(): Promise<PerfData> {
  const response = await fixture.network.fetch("/__test/perf?days=7");
  assert.equal(response.status, 200);
  return (await response.json()) as PerfData;
}

describe("perf telemetry", () => {
  test("records valid batches with zero PII and keeps them for the admin", async () => {
    await as(bob).reportPerf(
      {
        device: "iPhone16,1",
        samples: [
          { metric: "cold_launch_to_feed", link: "cellular", ms: 280 },
          { metric: "thread_open", link: "wifi", ms: 24 },
        ],
      },
      { "fatline-app": "iphone/0.4.0+53", "fatline-features": "left-farcaster" },
    );

    const data = await keptPerf();
    assert.equal(data.rows.length, 2);
    assert.equal(data.rows[0]!.app, "iphone/0.4.0+53");
    assert.equal(data.rows[0]!.device, "iPhone16,1");
    assert.equal("fid" in data.rows[0]!, false, "No FID stored on perf rows");
  });

  test("accepts every allowlisted metric and ignores unknown future metrics without dropping the batch", async () => {
    const before = (await keptPerf()).rows.length;
    for (let start = 0; start < ALL_PERF_METRICS.length; start += 50) {
      await as(bob).reportPerf({
        device: "iPhone16,1",
        samples: ALL_PERF_METRICS.slice(start, start + 50).map((metric, i) => ({ metric, link: "wifi", ms: i + 1 })),
      });
    }
    const afterAll = await keptPerf();
    assert.equal(afterAll.rows.length, before + ALL_PERF_METRICS.length);

    // Mixed batch: unknown future metric is skipped, known metric in the same batch is kept.
    await as(bob).reportPerf({
      device: "iPhone16,1",
      samples: [
        { metric: "future_metric_v2", link: "wifi", ms: 42 },
        { metric: "pre_main_ms", link: "wifi", ms: 120 },
      ],
    });
    const afterMixed = await keptPerf();
    assert.equal(afterMixed.rows.length, before + ALL_PERF_METRICS.length + 1);
    assert.equal(afterMixed.rows[0]!.metric, "pre_main_ms");

    // Batch with only unknown future metrics answers 204 and stores nothing.
    await as(bob).reportPerf({
      device: "iPhone16,1",
      samples: [{ metric: "future_metric_only", link: "wifi", ms: 10 }],
    });
    const afterOnlyUnknown = await keptPerf();
    assert.equal(afterOnlyUnknown.rows.length, before + ALL_PERF_METRICS.length + 1);
  });

  test("rejects malformed metrics, unknown links, or out-of-range durations", async () => {
    await rejects(as(bob).reportPerf({ device: "iPhone16,1", samples: [{ metric: "", link: "wifi", ms: 10 }] }), 400);
    await rejects(as(bob).reportPerf({ device: "iPhone16,1", samples: [{ metric: "bad metric!", link: "wifi", ms: 10 }] }), 400);
    await rejects(as(bob).reportPerf({ device: "iPhone16,1", samples: [{ metric: "thread_open", link: "satellite", ms: 10 }] }), 400);
    await rejects(as(bob).reportPerf({ device: "iPhone16,1", samples: [{ metric: "thread_open", link: "wifi", ms: -1 }] }), 400);
    await rejects(as(bob).reportPerf({ device: "bad device!", samples: [{ metric: "thread_open", link: "wifi", ms: 10 }] }), 400);
    await rejects(as(bob).reportPerf({ device: "iPhone16,1", samples: [] }), 400);
  });

  test("keeps call stacks with no FID, skips kinds it doesn't know, and keeps them for the admin", async () => {
    await as(bob).reportPerfStacks(
      { device: "iPhone17,1", stacks: [HANG, { ...HANG, kind: "future_kind", ms: 5 }, { ...HANG, kind: "launch", ms: 2400, images: "" }] },
      { "fatline-app": "iphone/0.4.0+59" },
    );
    const data = await keptPerf();
    assert.equal(data.stacks.length, 2);
    assert.deepEqual(data.stacks.map((stack) => stack.kind), ["launch", "hang"]);
    const hang = data.stacks[1]!;
    assert.equal(hang.app, "iphone/0.4.0+59");
    assert.equal(hang.device, "iPhone17,1");
    assert.equal(hang.ms, 812);
    assert.equal(hang.frames, HANG.frames);
    assert.equal(hang.images, HANG.images);
    assert.equal("fid" in hang, false, "No FID stored on call stacks");
  });

  test("refuses call stacks that aren't binary+offset lines, and stops at a member's day", async () => {
    const send = (stack: Record<string, unknown>) => as(bob).reportPerfStacks({ device: "iPhone17,1", stacks: [{ ...HANG, ...stack }] as never });
    await rejects(send({ frames: "" }), 400);
    await rejects(send({ frames: "Fatline+1a2b3c\n<script>alert(1)</script>" }), 400);
    await rejects(send({ frames: "Fatline+XYZ" }), 400);
    await rejects(send({ frames: `Fatline+${"a".repeat(17)}` }), 400);
    await rejects(send({ frames: Array.from({ length: 700 }, () => "Fatline+1a2b3c").join("\n") }), 400);
    await rejects(send({ images: "Fatline=not-a-uuid" }), 400);
    await rejects(send({ ms: -1 }), 400);
    await rejects(send({ kind: "bad kind!" }), 400);
    await rejects(as(bob).reportPerfStacks({ device: "iPhone17,1", stacks: [] }), 400);
    await rejects(as(bob).reportPerfStacks({ device: "iPhone17,1", stacks: Array.from({ length: 5 }, () => HANG) }), 400);

    // 20 stacks a member a day: the batch that crosses it keeps what fits, then 204 and nothing kept.
    const before = (await keptPerf()).stacks.length;
    for (let i = 0; i < 6; i++) await as(carol).reportPerfStacks({ device: "iPhone17,1", stacks: [HANG, HANG, HANG] });
    await as(carol).reportPerfStacks({ device: "iPhone17,1", stacks: [HANG, HANG, HANG, HANG] });
    await as(carol).reportPerfStacks({ device: "iPhone17,1", stacks: [HANG] });
    const after = (await keptPerf()).stacks.length;
    assert.equal(after - before, 20);
  });

  test("keeps a member's call stacks after their day of samples is used up", async () => {
    // Counted against the samples' 500, stacks from the busiest phones would all be dropped.
    const samples = Array.from({ length: 50 }, () => ({ metric: "thread_open", link: "wifi", ms: 10 }));
    for (let i = 0; i < 10; i++) await as(alice).reportPerf({ device: "iPhone17,1", samples });
    const before = (await keptPerf()).stacks.length;
    await as(alice).reportPerfStacks({ device: "iPhone17,1", stacks: [HANG] });
    const after = (await keptPerf()).stacks.length;
    assert.equal(after - before, 1);
  });
});
