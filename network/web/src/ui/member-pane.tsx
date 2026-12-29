import { useEffect, useLayoutEffect, useReducer, useRef, useState } from "preact/hooks";
import type { Member } from "../../../src/protocol/api.ts";
import { memberOf, memberPage, mute, navigate, route, state } from "../app.ts";
import { ApiError, Offline } from "../lib/api.ts";
import { MemberTab } from "../lib/member-posts.ts";
import type { Kind } from "../lib/member-posts.ts";
import { touched } from "../lib/outbox.ts";
import { day } from "../lib/time.ts";
import { Avatar, Icon, Link, useApp } from "./bits.tsx";
import { Skeleton } from "./columns.tsx";
import { PostRow } from "./posts.tsx";

export default function MemberPane({ fid }: { fid: number }) {
  const { network, members, fid: viewer } = useApp();
  if (!network?.memberPosts) return <OriginalPane fid={fid} />;
  const member = memberOf(fid);
  // A change to any mute can hide an entire conversation, including embedded quotes.
  const key = [viewer, fid, ...members.filter(m => m.muted).map(m => m.fid)].join("/");
  return (
    <aside class="pane member-pane" aria-label="Member">
      <header class="head"><h2 class="title">Member</h2><Link class="tap end" href="/members" label="Close"><Icon name="x" /></Link></header>
      {member ? <Profile key={key} member={member} /> : members.length ? <Gone /> : <Skeleton />}
    </aside>
  );
}

const Gone = () => <p class="note meta">This member is no longer here.</p>;

function Profile({ member }: { member: Member }) {
  const { fid, username, displayName, role, bio, muted, joined } = member;
  const { pending, network, fid: viewer } = useApp();
  const [gone, setGone] = useState(false);
  const [changing, setChanging] = useState(false);
  const [tabs] = useState(() => {
    const kept = history.state?.profile;
    const tabs = { posts: new MemberTab(), replies: new MemberTab() };
    if (kept?.viewer === viewer && kept?.fid === fid) {
      tabs.posts.top = kept.posts;
      tabs.replies.top = kept.replies;
    }
    return tabs;
  });
  const [kind, select] = useState<Kind>(() => {
    const kept = history.state?.profile;
    return kept?.viewer === viewer && kept?.fid === fid && kept.kind === "replies" ? "replies" : "posts";
  });
  const tab = tabs[kind];
  const scroll = useRef<HTMLDivElement>(null);
  const more = useRef<HTMLDivElement>(null);
  const alive = useRef(true);
  const scrollTimer = useRef<number | undefined>(undefined);
  const [, redraw] = useReducer((n: number) => n + 1, 0);
  useLayoutEffect(() => () => {
    alive.current = false;
    clearTimeout(scrollTimer.current);
  }, []);

  function remember() {
    clearTimeout(scrollTimer.current);
    if (!alive.current || route(location.pathname).member !== fid) return;
    history.replaceState({ ...history.state, profile: { viewer, fid, kind, posts: tabs.posts.top, replies: tabs.replies.top } }, "");
  }

  async function load(reset = false) {
    if (tab.loading || muted || gone || !alive.current || (!reset && tab.loaded && !tab.next)) return;
    tab.retryFirst = reset;
    tab.loading = true;
    tab.error = "";
    redraw(0);
    try {
      const page = await memberPage(fid, kind, reset ? null : tab.next);
      if (alive.current) tab.accept(page, fid, kind, reset);
    } catch (e) {
      if (alive.current) {
        if (e instanceof ApiError && e.code === "no-member") setGone(true);
        else tab.error = e instanceof Offline ? "You’re offline" : `Couldn’t load ${kind}`;
      }
    } finally {
      tab.loading = false;
      if (alive.current) redraw(0);
    }
  }

  // Back restores only a position. Re-read the pages needed to reach it without saving any member content.
  useLayoutEffect(() => {
    const node = scroll.current;
    if (!node || muted) return;
    node.scrollTop = tab.top;
    if ((tab.top > node.scrollTop + 1 || !tab.posts.length) && tab.next && !tab.error) void load();
    remember();
  }, [tab, tab.posts.length, tab.next]);

  useEffect(() => {
    if (muted || gone) return;
    if (!tab.loaded && !tab.error) void load();
    const wake = () => { if (!document.hidden) void load(true); };
    document.addEventListener("visibilitychange", wake);
    window.addEventListener("online", wake);
    return () => {
      document.removeEventListener("visibilitychange", wake);
      window.removeEventListener("online", wake);
    };
  }, [tab, gone]);

  const previous = useRef(pending);
  useEffect(() => {
    if (previous.current.some(item => !pending.some(p => p.id === item.id))) void load(true);
    previous.current = pending;
  }, [pending]);

  useEffect(() => {
    if (!more.current || !tab.next || tab.loading || tab.error) return;
    const observer = new IntersectionObserver(entries => {
      if (entries.some(entry => entry.isIntersecting)) void load();
    }, { root: scroll.current });
    observer.observe(more.current);
    return () => observer.disconnect();
  }, [tab, tab.next, tab.loading, tab.error]);

  async function changeMute() {
    if (!muted && !window.confirm(`Mute @${username}?\n\nYou won’t see their posts, replies, or likes, or replies to them. They won’t know.`)) return;
    setChanging(true);
    const done = await mute(fid, !muted);
    if (done && !muted && route(state.path).member === fid && state.fid === viewer) navigate("/members");
    if (alive.current) setChanging(false);
  }

  if (gone) return <Gone />;
  const handle = "@" + username;
  const details = [displayName && handle, role === "admin" && "Admin", muted && "Muted"].filter(Boolean).join(" · ");
  const rows = tab.posts.map(post => touched(post, pending)).filter(post => !post.deleted);
  const retention = network?.retention;
  return (
    <div ref={scroll} class="scroll member-history" onScroll={e => {
      const node = e.currentTarget;
      if (!tab.loaded || (tab.next && node.scrollTop < tab.top && node.scrollTop + node.clientHeight >= node.scrollHeight - 1)) return;
      tab.top = node.scrollTop;
      // Avoid replacing history on every scroll frame. Flush before a link changes the route.
      clearTimeout(scrollTimer.current);
      scrollTimer.current = window.setTimeout(remember, 150);
    }} onClickCapture={remember} onClick={e => {
      if ((e.target as Element).closest("a")?.getAttribute("href") === `/members/${fid}`) e.currentTarget.scrollTop = 0;
    }}>
      <div class="member-intro">
        <div class="member-name">
          <Avatar fid={fid} size={64} />
          <div><h3 class="title">{displayName || handle}</h3>{details && <div class="secondary">{details}</div>}</div>
        </div>
        {bio.trim() && <p class="text">{bio}</p>}
        <div class="member-meta">
          <span class="meta">{joined ? "Joined " + new Date(joined * 1000).toLocaleDateString("en-US", { month: "short", year: "numeric" }) : ""}</span>
          {fid === viewer ? <Link class="strong" href="/settings/profile">Edit Profile</Link> :
            <button disabled={changing} onClick={() => void changeMute()}><span class="btn small quiet">{muted ? "Unmute" : "Mute"}</span></button>}
        </div>
      </div>
      {muted ? <p class="note meta">Unmute to see their posts and replies.</p> : <>
        <div class="member-tabs">
          {(["posts", "replies"] as const).map(k =>
            <button aria-pressed={kind === k} onClick={() => select(k)}><span>{k === "posts" ? "Posts" : "Replies"}</span></button>)}
        </div>
        {rows.map((post, i) => <div key={post.hash} ref={i === Math.max(0, rows.length - 5) ? more : undefined}>
          {i > 0 && <div class="rule quiet" />}
          <PostRow post={post} profile replyingTo={post.parentFid} />
        </div>)}
        {tab.error ? <div class="note lines2"><p>{tab.error}</p><button class="btn small quiet" onClick={() => void load(tab.retryFirst)}>Try Again</button></div> :
          tab.loading || !tab.loaded ? <Skeleton rows={2} /> :
          tab.next ? <button class="member-more strong" onClick={() => void load()}>Load More</button> :
          !rows.length ? <div class="note lines2"><p class="strong">No {kind} here yet</p>
            {retention && retention !== "forever" && <p class="secondary">This network keeps posts for {retention}.</p>}</div> : null}
      </>}
    </div>
  );
}

function OriginalPane({ fid }: { fid: number }) {
  useApp();
  const member = memberOf(fid);
  return (
    <aside class="pane member-pane" aria-label="Member">
      <header class="head"><h2 class="title">Member</h2><Link class="tap end" href="/members" label="Close"><Icon name="x" /></Link></header>
      {member ? (
        <div class="profile">
          <Avatar fid={member.fid} username={member.username} src={member.avatar} size={64} />
          <div class="lines2"><h3 class="title">{member.displayName || member.username}</h3><span class="secondary">{member.username}</span></div>
          {member.bio ? <p class="text">{member.bio}</p> : null}
          <span class="meta">{member.role === "admin" ? "Admin · " : ""}Joined {day(member.joined)}</span>
          {member.fid === state.fid ? <Link class="btn out start" href="/settings/profile">Edit Profile</Link> : (
            <>
              <button class="btn out start" onClick={() => void mute(member.fid, !member.muted)}>{member.muted ? "Unmute" : "Mute"} {member.username}</button>
              <span class="meta">{member.muted ? "You don't see their posts, replies, or likes, or replies to them." : "You won't see their posts, replies, or likes, or replies to them. They won't know."}</span>
            </>
          )}
        </div>
      ) : <p class="note meta">Nobody here by that number.</p>}
    </aside>
  );
}
