import { useEffect, useRef, useState } from "preact/hooks";
import type { Post } from "../../../src/protocol/api.ts";
import { route, searchPosts } from "../app.ts";
import { Icon, useApp } from "./bits.tsx";
import { PostRow } from "./posts.tsx";

export default function Library({ savedOnly }: { savedOnly: boolean }) {
  const { members, saved, path, now, pending } = useApp();
  const [q, query] = useState("");
  const [author, by] = useState("");
  const [media, pictures] = useState(false);
  const [only, bookmarks] = useState(savedOnly);
  const [rows, show] = useState<Post[]>([]);
  const [more, next] = useState<string | number | null>(null);
  const [error, fail] = useState(false);
  const [busy, loading] = useState(true);
  const epoch = useRef(0);
  const scroll = useRef<HTMLDivElement>(null);
  const hashes = only ? saved : null;
  const read = async (cursor: typeof more = null) => {
    const id = ++epoch.current;
    loading(true);
    fail(false);
    try {
      const offset = typeof cursor === "number" ? cursor : 0;
      const page = hashes && !hashes.length ? { posts: [], next: null } : await searchPosts({
        q, author: author ? Number(author) : undefined, media, hashes: hashes?.slice(offset, offset + 50),
        cursor: typeof cursor === "string" ? cursor : undefined,
      });
      if (id !== epoch.current) return;
      show(old => cursor === null ? page.posts : [...old, ...page.posts]);
      next(hashes && offset + 50 < hashes.length ? offset + 50 : page.next);
    } catch {
      if (id === epoch.current) fail(true);
    } finally {
      if (id === epoch.current) loading(false);
    }
  };
  useEffect(() => {
    const timer = setTimeout(() => void read(), q ? 250 : 0);
    return () => { clearTimeout(timer); epoch.current++; };
  }, [q, author, media, hashes, pending]);
  useEffect(() => {
    show([]); loading(true); next(null);
    if (scroll.current) scroll.current.scrollTop = 0;
  }, [q, author, media, only]);
  const posts = rows.filter(p => (!p.ends || p.ends > now) && (!only || saved.includes(p.hash)));
  return <main class="col">
    <header class="head"><h1 class="title">{savedOnly ? "Saved" : "Search"}</h1>{savedOnly ? <span class="meta">Only you, on this browser</span> : null}</header>
    {savedOnly ? null : <div class="find">
      <label><Icon name="search" size={20} /><input placeholder="Search posts" aria-label="Search posts" type="search" maxLength={256}
        value={q} onInput={e => query(e.currentTarget.value)} /></label>
      <div><select aria-label="Posted by" value={author} onChange={e => by(e.currentTarget.value)}>
        <option value="">Anyone</option>{members.map(m => <option key={m.fid} value={m.fid}>{m.username}</option>)}
      </select>
      <button aria-pressed={media} onClick={() => pictures(!media)}><Icon name="photo" size={16}/> Media</button>
      <button aria-pressed={only} onClick={() => bookmarks(!only)}><Icon name="bookmark" size={16}/> Saved</button></div>
    </div>}
    <div class="scroll" ref={scroll}><div class="page"><div class="box">
      {posts.map(p => <PostRow key={p.hash} post={p} picked={route(path).post === p.hash} replyingTo={p.parentFid} />)}
      {busy ? <p class="note meta">Loading…</p> : error ?
        <button class="note strong" onClick={() => void read()}>Couldn’t load posts. Retry</button> :
        more !== null ? <button class="more" onClick={() => void read(more)}>Load more</button> :
        !posts.length ? <p class="note secondary">{savedOnly ? "Use the bookmark on a post to keep it here." : "No posts found. Try another word or filter."}</p> : null}
    </div></div></div>
  </main>;
}
