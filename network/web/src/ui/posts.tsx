import { lazy, Suspense } from "preact/compat";
import { Like } from "./like.tsx";
import type { ComponentChildren } from "preact";
import type { Post } from "../../../src/protocol/api.ts";
import { useState } from "preact/hooks";
import { bookmark, FEEDBACK_FID, nameOf, navigate, postHref, refreshPostPreviews, remove, replyTo, state, tabHref, view, waiting } from "../app.ts";
import { FACES_MOST, hasCard, isWide, repliesLabel, shownText, xPost, xPostLink } from "../lib/feed.ts";
import { ago, goneIn, stamp } from "../lib/time.ts";
import { Avatar, Icon, Link, PostText } from "./bits.tsx";
import { PollBars } from "./polls.tsx";

/** The tallest one picture's shape gets, width over height, as `FatlineStyle.singlePictureTallest`. Past it, it's cropped. */
const SINGLE_TALLEST = 1 / 2;
const Loop = lazy(() => import("./loop.tsx"));

/**
 * One picture shows whole at its own shape, as on X: the column's width, or narrower so it's no taller
 * than `--single-picture`. More sit in a row 256 high that scrolls sideways, each 3:4 to 1:1.
 * `still` ones, in an Activity row that opens its post as a whole, don't open on their own.
 */
export function Pictures({ post, still }: { post: Post; still?: boolean }) {
  const pictures = post.embeds.flatMap((embed) => (embed.type === "image" ? [embed] : []));
  if (!pictures.length) return null;
  const open = (index: number) => view(pictures.map((picture) => ({ src: picture.full, width: picture.width, height: picture.height })), index, { name: nameOf(post.fid), text: shownText(post, location.host) });
  const picture = (index: number, style: Record<string, string>) => {
    const { src, width, height } = pictures[index]!;
    const image = <img src={src} alt="" width={width} height={height} loading="lazy" decoding="async" />;
    const attachment = pictures[index]!;
    if (!still && attachment.loop) return <Suspense fallback={<span class="pic" style={style}>{image}</span>}>
      <Loop key={attachment.url} style={style} poster={src} original={attachment.full} loop={attachment.loop} />
    </Suspense>;
    if (still) return <span class="pic" style={style}>{image}</span>;
    return (
      <button class="pic" style={style} aria-label={`Picture ${index + 1} of ${pictures.length}`} onClick={() => open(index)}>
        {image}
      </button>
    );
  };
  const shape = (index: number) => pictures[index]!.width / Math.max(pictures[index]!.height, 1);
  if (pictures.length === 1) return picture(0, { "--shape": `${Math.max(SINGLE_TALLEST, shape(0))}` });
  return <div class="pics">{pictures.map((_, index) => picture(index, { "--shape": `${Math.max(0.75, Math.min(1, shape(index)))}` }))}</div>;
}

/**
 * A link's card, as the author's app made it, and a quoted post. A link with no card is only the link in
 * the text. As the iPhone's (`NetworkLinkCard`): a wide picture goes across the top, over the title on two
 * lines and the site; a square or small one sits beside the words. A post on X shows as a quote does: its
 * author, its text with its lines, its photo.
 */
function Cards({ post, profile }: { post: Post; profile?: boolean }) {
  return (
    <>
      {post.embeds.map((embed) => {
        if (embed.type === "image") return null;
        const quoted = embed.post;
        if (quoted) {
          return (
            <Link class="card" href={postHref(quoted.hash)}>
              <span class="line1"><Avatar fid={quoted.fid} size={24} /><span class="name grow">{nameOf(quoted.fid)}</span><span class="meta">{ago(quoted.time, state.now)}</span></span>
              <span class="lines">{quoted.text}</span>
            </Link>
          );
        }
        if (embed.type === "post" || quoted === null) return <span class="card meta">{profile ? "Post unavailable" : "This post was deleted"}</span>;
        if (!hasCard(embed) || !embed.preview) return null;
        const preview = embed.preview;
        const x = xPost(embed.url, preview);
        if (x) {
          return (
            <a class="card" href={embed.url} target="_blank" rel="noopener noreferrer">
              <span class="line1"><Avatar username={x.handle} src={x.avatar} size={24} /><span class="grow clip"><span class="name">{x.name}</span> <span class="meta">@{x.handle} · {hostOf(embed.url)}</span></span></span>
              {x.text ? <span class="lines x-text">{x.text}</span> : null}
              {x.photo ? <span class="card-photo"><img src={x.photo} alt="" loading="lazy" decoding="async" /></span> : null}
            </a>
          );
        }
        if (isWide(preview)) {
          return (
            <a class="card wide" href={embed.url} target="_blank" rel="noopener noreferrer">
              <span class="card-wide-pic"><img src={preview.image} alt="" width={preview.width} height={preview.height} loading="lazy" decoding="async" /></span>
              <span class="words">
                <span class="name two">{preview.title}</span>
                <span class="meta clip">{hostOf(embed.url)}</span>
              </span>
            </a>
          );
        }
        return (
          <a class="card link" href={embed.url} target="_blank" rel="noopener noreferrer">
            {embed.preview.image ? <span class="card-pic"><img src={embed.preview.image} alt="" loading="lazy" decoding="async" /></span> : null}
            <span class="words">
              <span class="name clip">{embed.preview.title}</span>
              {embed.preview.description ? <span class="meta lines">{embed.preview.description}</span> : null}
              <span class="meta clip">{hostOf(embed.url)}</span>
            </span>
          </a>
        );
      })}
    </>
  );
}

function hostOf(url: string) {
  try {
    return new URL(url).host;
  } catch {
    return url;
  }
}

/** Reply's and Like's icons, one size in every row and the opened post: 18, near X's 18.75. */
const ACT_ICON = 18;

/**
 * Reply and like, each in a slot of its own width, so the heart stays put with a count or without. Every
 * row has them in one place, under its words on the text column; the counts are
 * at the meta size. Reply opens the post beside the feed, its own pane even for a reply, with the composer
 * there taking the cursor to answer it. Your own opened post can be deleted. A run's row answers `answers`, its
 * last post, and counts `replies` across its posts; Like is always `post`'s.
 */
function Actions({ post, opened, answers = post, replies = post.replies }: { post: Post; opened?: boolean; answers?: Post; replies?: number }) {
  const [asking, setAsking] = useState(false);
  const [refreshing, setRefreshing] = useState(false);
  const saved = state.saved.includes(post.hash);
  const mine = opened && post.fid === state.fid;
  const externalLinks = mine ? post.embeds.filter((embed) => embed.type === "link" && embed.post === undefined && !xPostLink(embed.url)) : [];
  const hasPreview = externalLinks.some((embed) => embed.type === "link" && Boolean(embed.preview));
  const reloadPreview = async () => {
    if (refreshing) return;
    setRefreshing(true);
    try {
      await refreshPostPreviews(post);
    } finally {
      setRefreshing(false);
    }
  };
  return (
    <div class="acts">
      <Link class="act" href={postHref(answers.hash)} label={`Reply, ${replies} replies`} onGo={() => replyTo(answers)}><Icon name="bubble" size={ACT_ICON} />{replies || ""}</Link>
      <Like post={post} />
      {mine && !asking ? (
        <span class="end-act confirm">
          {externalLinks.length > 0 ? (
            <button class="meta strong" disabled={refreshing} onClick={() => void reloadPreview()}>
              {refreshing ? "Loading…" : hasPreview ? "Refresh preview" : "Load preview"}
            </button>
          ) : null}
          <button class="meta strong" onClick={() => setAsking(true)}>Delete</button>
        </span>
      ) : null}
      {mine && asking ? (
        <span class="end-act confirm">
          <button class="meta strong" onClick={() => setAsking(false)}>Cancel</button>
          <button class="meta strong danger" onClick={() => (void remove(post), navigate(tabHref()))}>Delete Post</button>
        </span>
      ) : null}
      {!asking && <button class={`act bookmark${saved ? " lit" : ""}`} aria-pressed={saved}
        aria-label={saved ? "Remove from Saved" : "Save for later"} onClick={() => bookmark(post.hash)}>
        <Icon name="bookmark" size={ACT_ICON} filled={saved} />
      </button>}
    </div>
  );
}

/** Where a post's author leads: their card, or nowhere for feedback, which is no member. */
/** Someone's picture or name, which opens them in Members. feedback isn't a member, so it opens nothing. */
export function Who({ fid, class: cls, label, style, children }: { fid: number; class: string; label?: string; style?: Record<string, string | number>; children: ComponentChildren }) {
  return fid === FEEDBACK_FID ? <span class={cls} style={style}>{children}</span> : <Link class={cls} href={`/members/${fid}`} label={label} style={style}>{children}</Link>;
}

/** A post in a list: the feed, a conversation, or Activity. */
export function PostRow(props: { post: Post; profile?: boolean; above?: boolean; below?: boolean; replyingTo?: number | null; picked?: boolean }) {
  const { post } = props;
  const cls = `post${props.above ? " above" : ""}${props.below ? " below" : ""}${props.picked ? " picked" : ""}`;
  if (post.deleted) {
    return (
      <article class={`${cls} plain`}>
        <span class="av" aria-hidden="true" />
        <div class="body"><span class="secondary">This post was deleted</span></div>
      </article>
    );
  }
  return (
    <article class={cls}>
      <Who fid={post.fid} class="face" label={nameOf(post.fid)}><Avatar fid={post.fid} /></Who>
      <div class="body">
        <div class="line1"><Who fid={post.fid} class="name grow clip">{nameOf(post.fid)}</Who><span class="meta">{ago(post.time, state.now)}</span></div>
        {props.replyingTo ? <span class="meta">Replying to <b>{nameOf(props.replyingTo)}</b></span> : null}
        {post.storyReply ? <span class="meta">Replied to <b>{nameOf(post.storyReply.fid)}</b>’s story{goneIn(post.ends, state.now) ? ` · ${goneIn(post.ends, state.now)}` : ""}</span> : null}
        <Link href={postHref(post.hash)}><PostText post={post} /></Link>
        <PollBars post={post} />
        <Pictures post={post} />
        <Cards post={post} profile={props.profile} />
        {waiting(post.hash) && state.offline ? <span class="meta">Sends when you're back online.</span> : <Actions post={post} />}
      </div>
    </article>
  );
}

/**
 * A post and its run, its author's own replies continuing it, as one: one picture, name and time, then each
 * post's words, pictures and cards, 12 apart. Always whole: no cut or Show more on a post in the feed. Each
 * post's words open the post, where each has its own Reply and Like. Under them, one Reply and Like for the
 * whole: Reply answers the run's last post, continuing the thread from its end; Like is the post's. Reply's
 * count is the replies to any of its posts but the run's own.
 */
export function RunRow({ post, run, below, picked }: { post: Post; run: Post[]; below?: boolean; picked?: boolean }) {
  const href = postHref(post.hash);
  // Each post in the run is a reply to the one before, so those don't count.
  const replies = Math.max(0, [post, ...run].reduce((sum, each) => sum + each.replies, 0) - run.length);
  return (
    <article class={`post run${below ? " below" : ""}${picked ? " picked" : ""}`}>
      <Who fid={post.fid} class="face" label={nameOf(post.fid)}><Avatar fid={post.fid} /></Who>
      <div class="body">
        <div class="line1"><Who fid={post.fid} class="name grow clip">{nameOf(post.fid)}</Who><span class="meta">{ago(post.time, state.now)}</span></div>
        <div class="run-parts">
          {[post, ...run].map((each) => (
            <div class="run-part">
              <Link href={href}><PostText post={each} /></Link>
              <PollBars post={each} />
              <Pictures post={each} />
              <Cards post={each} />
            </div>
          ))}
        </div>
        <Actions post={post} answers={run.at(-1) ?? post} replies={replies} />
      </div>
    </article>
  );
}

/**
 * Who's behind a stack's shown replies, up to FACES_MOST faces newest first, and how many replies, on the
 * stack's dotted line. In the feed they open `href`, the post; in a post's pane, `toggle` opens them in
 * place under it, and once `open` they say "Hide replies".
 */
export function Faces({ href, toggle, open, count, fids }: { href?: string; toggle?: () => void; open?: boolean; count: number; fids: number[] }) {
  const shown = fids.slice(0, FACES_MOST);
  const inside = (
    <>
      <span class="people">{shown.map((fid, index) => <span class="person" style={{ zIndex: shown.length - index }}><Avatar fid={fid} size={20} /></span>)}</span>
      {open ? "Hide replies" : repliesLabel(count)}
    </>
  );
  return toggle ? <button class="more faces" aria-expanded={!!open} onClick={toggle}>{inside}</button> : <Link class="more faces" href={href ?? ""}>{inside}</Link>;
}

/**
 * The post a pane was opened for, with its text from the gutter and its time spelled out. `above`: it's
 * a reply, under what it answers, so the line comes down into its picture.
 */
export function OpenedPost({ post, above }: { post: Post; above?: boolean }) {
  const cls = `opened${above ? " above" : ""}`;
  if (post.deleted) return <article class={cls}><span class="secondary">This post was deleted</span><span /></article>;
  return (
    <article class={cls}>
      <Who fid={post.fid} class="who">
        <Avatar fid={post.fid} />
        <span class="name">{nameOf(post.fid)}</span>
      </Who>
      <PostText post={post} />
      <PollBars post={post} />
      <Pictures post={post} />
      <Cards post={post} />
      <span class="meta">{stamp(post.time)}</span>
      <Actions post={post} opened />
    </article>
  );
}
