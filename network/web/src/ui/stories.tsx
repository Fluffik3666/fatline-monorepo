import type { Stories } from "../../../src/protocol/api.ts";
import { readStories, set } from "../app.ts";
import { Avatar, useApp } from "./bits.tsx";
import { live } from "../lib/stories.ts";

const open = (story: string) => set({ story });
const add = () => open("new");
/** Faces in rings, yours first, as the iPhone's row: your face watches your story and its + adds one, and with none live both add. */
export function StoryRings() {
  const { fid, network, stories, story, storyError } = useApp();
  if (!network?.stories) return null;
  const people = live();
  const ring = (p: Stories["people"][number], own = false) => {
    const unseen = p.stories.find(s => !s.seen);
    const current = p.stories.some(s => s.hash === story);
    return <button key={p.fid} class={`story-ring${unseen ? " unseen-story" : ""}${current ? " current" : ""}`}
      aria-label={own ? "Your story" : undefined} onClick={() => open((unseen ?? p.stories[0]!).hash)}>
      <span class="ring-face"><Avatar fid={p.fid} username={p.username} src={p.avatar}/>{own && <b>+</b>}</span>
      <span class="clip">{own ? "You" : p.username}</span>
    </button>;
  };
  const yours = people.find(p => p.fid === fid);
  return <div class="rings" aria-label="Stories">
    {yours ? <div class="story-own">{ring(yours, true)}<button class="story-add" aria-label="Add to your story" onClick={add}/></div>
      : <button class="story-ring no-story" aria-label="Add to your story" onClick={add}>
        <span class="ring-face"><Avatar fid={fid}/><b>+</b></span><span class="clip">You</span>
      </button>}
    {people.filter(p => p !== yours).map(p => ring(p))}
    {storyError ? <button class="meta" onClick={() => void readStories()}>Couldn’t load stories. Retry</button>
      : !stories ? <span class="meta">Loading stories…</span> : null}
  </div>;
}
