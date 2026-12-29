import { live } from "../lib/stories.ts";
import { useEffect, useRef, useState } from "preact/hooks";
import type { Story, StoryViews } from "../../../src/protocol/api.ts";
import { characterCount, MAX_STORY_CHARACTERS, STORY_SECONDS } from "../../../src/protocol/text.ts";
import { nameOf, set, state, storyViews, watched, writeStory } from "../app.ts";
import { ago, goneIn } from "../lib/time.ts";
import { Avatar, Icon, useApp } from "./bits.tsx";

const close = () => set({ story: null });
const open = (story: string) => set({ story });
export default function StoryPane() {
  const { story } = useApp();
  const all = live().flatMap(p => p.stories);
  const index = all.findIndex(s => s.hash === story);
  return <aside class="pane story-pane">
    {story === "new" ? <Composer/> : index < 0 ? <div class="note">This story has ended. <button onClick={close}>Close</button></div>
      : <Reader all={all} index={index}/>}
  </aside>;
}

function Header({ story, playing, play }: { story?: Story; playing?: boolean; play?: () => void }) {
  const fid = story?.fid ?? state.fid;
  return <header>
    <Avatar fid={fid} size={32}/><b class="clip">{fid === state.fid ? "Your story" : nameOf(fid)}</b>
    <span class="grow">{story ? ago(story.time, state.now) : ""}</span>
    {play && <button class="tap" onClick={play} aria-label={playing ? "Pause" : "Play"}><Icon name={playing ? "pause" : "play"} size={20}/></button>}
    <button class="tap" aria-label="Close story" onClick={close}><Icon name="x"/></button>
  </header>;
}

function Composer() {
  const [text, type] = useState("");
  const [file, pick] = useState<File | null>(null);
  const [preview, show] = useState("");
  const [busy, send] = useState(false);
  const [error, fail] = useState("");
  const input = useRef<HTMLInputElement>(null);
  const count = characterCount(text);
  useEffect(() => {
    if (!file) { show(""); return; }
    const url = URL.createObjectURL(file);
    show(url);
    return () => URL.revokeObjectURL(url);
  }, [file]);
  useEffect(() => {
    const key = (e: KeyboardEvent) => { if (e.key === "Escape" && !busy) close(); };
    addEventListener("keydown", key);
    return () => removeEventListener("keydown", key);
  }, [busy]);
  return <form class="story-frame" onSubmit={async e => {
    e.preventDefault();
    if (busy || count > MAX_STORY_CHARACTERS || (!file && !text.trim())) return;
    send(true); fail("");
    try { await writeStory({ kind: "create", text, file }); }
    catch (err) { fail(err instanceof Error ? err.message : "Couldn't share your story."); send(false); }
  }}>
    {preview && <img class="story-art" src={preview} alt=""/>}
    <header><Avatar fid={state.fid} size={32}/><b class="grow">Your story</b>
      <button type="button" class="tap" disabled={busy} aria-label="Close story" onClick={close}><Icon name="x"/></button></header>
    <div class="story-draft">
      <textarea aria-label="Story text" placeholder="What’s happening?" rows={5} value={text} disabled={busy}
        onInput={e => type(e.currentTarget.value.replace(/[\r\n\u2028\u2029]+/g, " "))}/>
      <small>{count} / {MAX_STORY_CHARACTERS}</small>
    </div>
    <footer>
      {error && <p role="alert">{error}</p>}
      <input hidden type="file" ref={input} accept="image/png,image/jpeg,image/gif" onChange={e => {
        pick(e.currentTarget.files?.[0] ?? null); e.currentTarget.value = "";
      }}/>
      <div><button type="button" class="story-action" disabled={busy} onClick={() => file ? pick(null) : input.current?.click()}>
        <Icon name="photo" size={20}/>{file ? "Remove photo" : "Photo"}</button>
        <button class="story-action" disabled={busy || count > MAX_STORY_CHARACTERS || (!file && !text.trim())}>{busy ? "Sharing…" : "Share"}</button></div>
      <small>Visible to {state.network?.name} · Gone in 24h</small>
    </footer>
  </form>;
}

function Reader({ all, index }: { all: Story[]; index: number }) {
  const story = all[index]!, own = story.fid === state.fid;
  const [pause, stop] = useState(false);
  const [reply, type] = useState("");
  const [viewers, list] = useState<StoryViews | null>(null);
  const [asking, ask] = useState(false);
  const [error, fail] = useState("");
  const [busy, send] = useState(false);
  const [time, tick] = useState(0);
  const picture = story.embeds.find(e => e.type === "image");
  const [ready, loaded] = useState(!picture);
  const [hidden, hide] = useState(document.hidden);
  const playing = ready && !pause && !hidden && !busy && !viewers && !asking && !error;
  const ends = story.time + STORY_SECONDS;
  const next = (auto = false) => {
    const rest = all.slice(index + 1);
    const target = auto && !own ? rest.find(s => !s.seen) : rest[0];
    if (target) open(target.hash); else close();
  };
  useEffect(() => {
    const visible = () => hide(document.hidden);
    const end = setTimeout(close, Math.max(0, ends * 1000 - Date.now()));
    document.addEventListener("visibilitychange", visible);
    return () => { clearTimeout(end); document.removeEventListener("visibilitychange", visible); };
  }, [ends]);
  useEffect(() => {
    if (ready && !hidden) void watched(story).catch(() => {});
  }, [ready, hidden]);
  useEffect(() => {
    if (!playing) return;
    const timer = setInterval(() => tick(t => t + 1), 100);
    return () => clearInterval(timer);
  }, [playing]);
  useEffect(() => { if (time >= 80 && playing) next(true); }, [time, playing]);
  useEffect(() => {
    const key = (e: KeyboardEvent) => {
      if (e.defaultPrevented || state.viewer || state.voters || busy) return;
      if (e.key === "Escape") { if (viewers) list(null); else close(); return; }
      if ((e.target as HTMLElement)?.closest?.("input, textarea, [contenteditable], [role=dialog]")) return;
      if (e.key === "ArrowLeft" && index) open(all[index - 1]!.hash);
      if (e.key === "ArrowRight") next();
      if (e.key === " ") { e.preventDefault(); stop(!pause); }
    };
    addEventListener("keydown", key);
    return () => removeEventListener("keydown", key);
  });
  async function act(kind: "like" | "reply" | "delete" | "views") {
    if (busy) return;
    send(true); fail("");
    try {
      if (kind === "views") list(await storyViews(story.hash));
      else await writeStory({ kind, story, text: reply });
      if (kind === "reply") type("");
    } catch (e) { fail(e instanceof Error ? e.message : "Try again."); }
    finally { send(false); }
  }
  return <section class="story-frame">
    {picture?.type === "image" && <img class="story-art" src={picture.full || picture.src} alt=""
      onLoad={() => loaded(true)} onError={() => fail("Couldn’t load the photo.")}/>}
    <div class="story-progress">{all.map((s,i) => <span key={s.hash}><i style={{ width: `${i < index ? 100 : i > index ? 0 : time * 1.25}%` }}/></span>)}</div>
    <Header story={story} playing={playing} play={() => stop(!pause)}/>
    <div class={`story-copy${picture ? " with-photo" : ""}`}>{story.text}</div>
    <footer>
      {error && <p role="alert">{error}</p>}
      <div><button class="tap" disabled={!index || busy} aria-label="Previous story" onClick={() => open(all[index-1]!.hash)}><Icon name="back"/></button>
        <small>{index + 1} / {all.length}</small>
        <button class="tap" disabled={busy} aria-label="Next story" onClick={() => next()}><Icon name="next"/></button></div>
      {own ? <div><button class="story-action" disabled={busy} onClick={() => void act("views")}>{story.views ?? 0} views</button>
        {asking && <button onClick={() => ask(false)}>Cancel</button>}
        <button class="story-action" disabled={busy} onClick={() => asking ? void act("delete") : ask(true)}>{asking ? "Confirm" : "Delete"}</button></div>
        : <form onSubmit={e => { e.preventDefault(); if (reply.trim()) void act("reply"); }}>
          <input value={reply} disabled={busy} placeholder="Reply in Home…" aria-label="Reply in Home" onFocus={() => stop(true)} onInput={e => type(e.currentTarget.value)}/>
          <button type="button" class="tap" disabled={busy} aria-label={story.liked ? "Unlike story" : "Like story"} onClick={() => void act("like")}><Icon name="heart" filled={story.liked}/></button>
          <button class="tap" aria-label="Post reply" disabled={busy || !reply.trim()}><Icon name="send"/></button>
        </form>}
      <small>{own ? "Your story" : `Replies appear in ${state.network?.name}`} · {goneIn(ends, state.now)}</small>
    </footer>
    {viewers && <div class="story-views scroll"><header><b class="grow">Seen by {viewers.count}</b>
      <button class="tap" onClick={() => list(null)} aria-label="Close viewers"><Icon name="x"/></button></header>
      {viewers.viewers.map(v => <div class="voter-row" key={v.fid}><Avatar fid={v.fid} username={v.username} src={v.avatar} size={32}/>{v.username}{v.liked && <Icon name="heart" filled/>}</div>)}
    </div>}
  </section>;
}
