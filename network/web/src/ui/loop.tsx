import { useEffect, useRef, useState } from "preact/hooks";
import { route, state, subscribe } from "../app.ts";
import { Icon } from "./bits.tsx";

// Small clips are fetched as a single cacheable 200. This avoids Safari's initial
// range probes and repeating network reads on replay. Keep only 4 MB in this tab.
const clips = new Map<string, Blob>();
subscribe(() => { if (state.phase !== "in") clips.clear(); });
async function clip(url: string, bytes: number, signal: AbortSignal) {
  const address = new URL(url, location.href);
  if (address.origin !== location.origin) throw new Error();
  const key = state.fid + address.pathname;
  const kept = clips.get(key);
  if (kept) return kept;
  const result = await fetch(address, { signal, redirect: "error" });
  if (result.status !== 200 || Number(result.headers.get("content-length")) !== bytes) throw new Error();
  const data = await result.blob();
  if (signal.aborted || data.size !== bytes || state.phase !== "in") throw new Error();
  clips.set(key, data);
  let size = [...clips.values()].reduce((n, blob) => n + blob.size, 0);
  for (const [k, blob] of clips) {
    if (size <= 4_000_000) break;
    size -= blob.size;
    clips.delete(k);
  }
  return data;
}

type Entry = { canPlay: () => boolean; run: (on: boolean) => void; ratio: number };
const rows = new Map<HTMLElement, Entry>();
let manual: HTMLElement | undefined;
let timer: number | undefined;
const reduced = matchMedia("(prefers-reduced-motion: reduce)");
const connection = (navigator as Navigator & { connection?: EventTarget & { saveData: boolean } }).connection;

// All columns share one player budget. Wait for scrolling to settle before starting a request.
function choose() {
  clearTimeout(timer);
  let best: HTMLElement | undefined;
  let nearest = Infinity;
  if (!document.hidden && !state.story && !state.viewer && !state.voters) {
    for (const [node, item] of rows) {
      if (manual === node && item.ratio > 0.15) { best = node; break; }
      if (item.ratio < .65 || reduced.matches || connection?.saveData || !item.canPlay()) continue;
      const r = node.getBoundingClientRect();
      const distance = Math.abs(r.top + r.bottom - innerHeight);
      if (distance < nearest) { nearest = distance; best = node; }
    }
  }
  if (manual !== best) manual = undefined;
  for (const [node, item] of rows) if (node !== best) item.run(false);
  if (best) {
    const start = () => rows.get(best!)?.run(true);
    if (best === manual) start();
    else timer = window.setTimeout(start, 250);
  }
}

const observer = new IntersectionObserver(entries => {
  for (const entry of entries) {
    const row = rows.get(entry.target as HTMLElement);
    if (row) row.ratio = entry.intersectionRatio;
  }
  choose();
}, { threshold: [0, .15, .65, 1] });
document.addEventListener("visibilitychange", choose);
reduced.addEventListener("change", choose);
connection?.addEventListener("change", choose);
document.addEventListener("scroll", () => { if (rows.size) choose(); }, true);

export default function Loop({ poster, original, loop, style }: {
  poster: string; original: string; loop: { url?: string; bytes: number }; style: Record<string, string>;
}) {
  const ref = useRef<HTMLButtonElement>(null);
  const [playing, run] = useState(false);
  const [source, setSource] = useState<string>();
  const [failed, report] = useState(false);
  const paused = useRef(false);
  const video = loop.url;
  useEffect(() => {
    if (!playing || !video) return;
    if (loop.bytes > 256_000) { setSource(video); return () => setSource(undefined); }
    const controller = new AbortController();
    let object: string | undefined;
    void clip(video, loop.bytes, controller.signal).then(data => {
      if (!controller.signal.aborted) setSource(object = URL.createObjectURL(data));
    }).catch(() => { if (!controller.signal.aborted) { stop(); report(true); } });
    return () => {
      controller.abort();
      if (object) URL.revokeObjectURL(object);
      setSource(undefined);
    };
  }, [playing, video, loop.bytes]);
  useEffect(() => {
    const node = ref.current!;
    rows.set(node, {
      ratio: 0, run,
      canPlay: () => !paused.current && !!video && loop.bytes <= 256_000 && route(state.path).main !== "search",
    });
    observer.observe(node);
    return () => { rows.delete(node); observer.unobserve(node); choose(); };
  }, [video, loop.bytes]);
  useEffect(choose, [state.viewer, state.story, state.voters, state.path]);
  const stop = () => { paused.current = true; manual = undefined; run(false); };
  return <button ref={ref} class="pic motion" style={style} aria-label={playing ? "Pause GIF" : "Play GIF"}
    onClick={() => {
      if (playing) return stop();
      report(false); paused.current = false; manual = ref.current!;
      for (const [node, row] of rows) row.run(node === manual);
    }}>
    {playing && source ? <video poster={poster} src={source} loop muted playsInline
      ref={v => { if (v && v.paused) { v.muted = true; void v.play().catch(e => { if (v.isConnected && e.name !== "AbortError") stop(); }); } }}
      onError={() => { stop(); report(true); }} /> :
      <img src={playing && !video ? original : poster} loading="lazy" decoding="async" alt="" onError={() => { if (playing) { stop(); report(true); } }} />}
    <span><Icon name={playing ? "pause" : "play"} size={14} /> {failed ? "Retry" : "GIF"}
      {!playing && ` · ${Math.ceil(loop.bytes / 1000)} KB`}</span>
  </button>;
}
