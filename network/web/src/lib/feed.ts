import type { ActivityItem, ActivityPage, BrowserNote, FeedJoin, LinkPreview, Member, Post, Thread, ThreadsPage } from "../../../src/protocol/api.ts";
import { pollQuestion } from "./poll.ts";

/**
 * One row of the feed column, or of a post's pane, top to bottom. `above` and `below`: a line comes down
 * into it, and one leaves it. `last` ends its stack, so a rule follows.
 */
export type Row =
  | { kind: "post"; post: Post; above: boolean; below: boolean; /** The author to name when the line alone doesn't give enough context. */ replyingTo: number | null; last: boolean }
  /** A post and its run, its author's own replies continuing it, drawn as one. */
  | { kind: "run"; post: Post; run: Post[]; above: boolean; below: boolean; last: boolean }
  /**
   * Up to 5 faces and "N replies" for the replies behind the shown ones. In the feed they open
   * `opens`; in a post's pane they open in place under it, and `open` says "Hide replies".
   */
  | { kind: "faces"; opens: Post; count: number; fids: number[]; open: boolean; above: boolean; below: boolean; last: boolean }
  /** "Show more" at the end of replies opened in place, for the next IN_PLACE_PAGE of those under `of`. */
  | { kind: "next"; of: Post; above: boolean; below: boolean; last: boolean }
  /** "Show more", from a network before `behind` (threads=1), which never says how many. */
  | { kind: "more"; root: Post; above: boolean; below: boolean; last: boolean };

/** The most faces a row of them shows, as the network sends. */
export const FACES_MOST = 5;
/** How many replies a reply's faces open in place at a time, in a post's pane, before "Show more". */
export const IN_PLACE_PAGE = 10;

/** Whose faces show for the replies behind: each person once, newest first, up to FACES_MOST. */
function facesOf(behind: Post[]) {
  const fids: number[] = [];
  for (const reply of behind) if (!fids.includes(reply.fid) && fids.length < FACES_MOST) fids.push(reply.fid);
  return fids;
}

/** The posts a row shows, which a reply under it can answer: none for faces and "Show more". */
const postsOf = (row: Row): Post[] => (row.kind === "run" ? [row.post, ...row.run] : row.kind === "post" ? [row.post] : []);

/**
 * Whether the line joins a stack's row at `index` to the one above it. Under the stack's first row, and
 * into and out of faces and "Show more", which stand for the replies between, always. Between two posts
 * only when the lower answers the upper: two replies to the same post have no line between them, which would
 * read as the second answering the first.
 */
function joined(stack: Row[], index: number) {
  if (index <= 0 || index >= stack.length) return false;
  const upper = postsOf(stack[index - 1]!), lower = postsOf(stack[index]!);
  return index === 1 || !upper.length || !lower.length || upper.some((post) => post.hash === lower[0]!.parent);
}

/** Draws the line through a stack, from each post to the replies to it under it, and ends it with a rule. */
function lined(stack: Row[]): Row[] {
  return stack.map((row, index) => ({ ...row, above: joined(stack, index), below: joined(stack, index + 1), last: index === stack.length - 1 }));
}

/**
 * The feed's rows (docs/NETWORK.md, Conversations in the feed): each conversation as a stack. Its
 * post, as one with its run when it has one; up to 5 faces and "N replies" when replies are behind (or,
 * from a network that doesn't say how many, "Show more"); then its replies as full posts, oldest first.
 */
export function feedRows(page: ThreadsPage): Row[] {
  const rows: Row[] = [];
  for (const item of page.items) {
    const run = item.post.deleted ? [] : (item.run ?? []);
    const stack: Row[] = [run.length
      ? { kind: "run", post: item.post, run, above: false, below: false, last: false }
      : { kind: "post", post: item.post, above: false, below: false, replyingTo: null, last: false }];
    // No count ever shows from a network that doesn't send one.
    if (item.behind) {
      if (item.behind.count > 0) stack.push({ kind: "faces", opens: item.post, count: item.behind.count, fids: item.behind.fids.slice(0, FACES_MOST), open: false, above: false, below: false, last: false });
    } else if (item.more) stack.push({ kind: "more", root: item.post, above: false, below: false, last: false });
    for (const reply of item.replies) {
      stack.push({ kind: "post", post: reply, above: false, below: false, replyingTo: reply.parentFid !== item.post.fid ? reply.parentFid : null, last: false });
    }
    // A second reply can look like a new conversation when the line stops at its sibling.
    // Only add a name for a matching, visible parent. Preserve existing labels for other authors.
    for (const row of lined(stack)) {
      if (row.kind === "post" && !row.above && !row.post.deleted && row.post.parent && row.replyingTo === null) {
        const parent = row.post.parent === item.post.hash ? item.post : run.find((part) => part.hash === row.post.parent);
        if (parent && !parent.deleted && parent.fid === row.post.parentFid) row.replyingTo = parent.fid;
      }
      rows.push(row);
    }
  }
  return rows;
}

const oldestFirst = (a: Post, b: Post) => a.time - b.time || (a.hash < b.hash ? -1 : a.hash > b.hash ? 1 : 0);

/**
 * Under the post open in a pane, a stack for each reply to it, oldest first (docs/NETWORK.md, Conversations in
 * the feed): the reply, then everything under it when that's one or two replies; more, and the newest shows,
 * after its parent when that's another reply, with faces and "N replies" for the rest. Every reply is a full
 * post, with no "Replying to": the line says what each answers, joining a reply only to
 * the one it answers. `replies` can hold the whole conversation: only what's under `open` shows.
 *
 * The faces open in place: `opened` has, for each reply whose faces were clicked, how many pages of
 * IN_PLACE_PAGE show. Then the faces say "Hide replies", and everything under the reply follows them oldest
 * first, a page at a time, with "Show more" while some are left. It's what the pane already read, so nothing is
 * read again.
 */
export function replyStacks(open: Post, replies: Post[], opened: ReadonlyMap<string, number> = new Map()): Row[] {
  const children = new Map<string, Post[]>();
  const seen = new Set<string>([open.hash]);
  for (const reply of replies) {
    if (!reply.parent || seen.has(reply.hash)) continue;
    seen.add(reply.hash);
    children.set(reply.parent, [...(children.get(reply.parent) ?? []), reply]);
  }
  const under = (hash: string) => {
    const found: Post[] = [];
    for (const next = [...(children.get(hash) ?? [])]; next.length;) {
      const reply = next.pop()!;
      found.push(reply);
      next.push(...(children.get(reply.hash) ?? []));
    }
    return found.sort(oldestFirst);
  };
  const rows: Row[] = [];
  for (const top of (children.get(open.hash) ?? []).sort(oldestFirst)) {
    const all = under(top.hash);
    const newest = all.at(-1);
    const parent = newest && newest.parent !== top.hash ? all.find((each) => each.hash === newest.parent) : undefined;
    const shown = all.length <= 2 || !newest ? all : parent ? [parent, newest] : [newest];
    const behind = all.filter((each) => !shown.includes(each)).reverse();
    const pages = behind.length ? (opened.get(top.hash) ?? 0) : 0;
    const inPlace = all.slice(0, pages * IN_PLACE_PAGE);
    const stack: Row[] = [{ kind: "post", post: top, above: false, below: false, replyingTo: null, last: false }];
    if (behind.length) stack.push({ kind: "faces", opens: top, count: behind.length, fids: facesOf(behind), open: pages > 0, above: false, below: false, last: false });
    for (const post of pages ? inPlace : shown) stack.push({ kind: "post", post, above: false, below: false, replyingTo: null, last: false });
    if (pages && inPlace.length < all.length) stack.push({ kind: "next", of: top, above: false, below: false, last: false });
    // No "Replying to" where the line says what a reply answers, or it answers its stack's reply. Only
    // one opened in place under a reply it doesn't answer says whom.
    rows.push(...lined(stack).map((row, index): Row =>
      row.kind === "post" && index > 0 && !row.above && row.post.parent !== top.hash ? { ...row, replyingTo: row.post.parentFid } : row));
  }
  return rows;
}

/** "1 reply", "3 replies". */
export const repliesLabel = (count: number) => (count === 1 ? "1 reply" : `${count} replies`);

/** The post a reply's conversation started from, which its pane reads to show what it answers. Null for a post. */
export const conversationOf = (post: Post | null | undefined) => (post?.parent ? (post.root ?? post.parent) : null);

/** Above a reply in its pane: the conversation's post, `more` when the chain is longer, and what it answers. */
export type Above = { kind: "post"; post: Post } | { kind: "more" };

/**
 * What a reply answers, drawn above it in its pane on the line, as the iPhone's post screen does
 * (docs/NETWORK.md, Conversations in the feed): the conversation's post, then the parent. A longer chain shows
 * the post, "Show more", and the parent, until `whole` fills in the rest. Read from `conversation`, the post's
 * whole thread. Nothing for a post, or before the conversation is read. A link the conversation doesn't have,
 * past its first page of replies, leaves the post and what it did find.
 */
export function aboveReply(post: Post, conversation: Thread | null, whole = false): Above[] {
  if (!post.parent || !conversation) return [];
  const top = conversation.post;
  const byHash = new Map([top, ...conversation.replies].map((each) => [each.hash, each]));
  const chain: Post[] = [];
  for (let at = byHash.get(post.parent); at && !chain.includes(at); at = at.parent ? byHash.get(at.parent) : undefined) {
    chain.unshift(at);
    if (at.hash === top.hash) break;
  }
  if (chain[0]?.hash !== top.hash) chain.unshift(top);
  const shown: Above[] = chain.map((each) => ({ kind: "post", post: each }));
  return chain.length > 2 && !whole ? [shown[0]!, { kind: "more" }, shown.at(-1)!] : shown;
}

/**
 * One line of Activity: something about a post, a browser that was signed in to this account, or who
 * joined, newest first.
 */
export type ActivityLine = { at: number; item: ActivityItem } | { at: number; browser: BrowserNote } | { at: number; joins: FeedJoin[] };

/**
 * What Activity lists, newest first: its items, each at the time it happened (a like at its newest
 * like), the browsers signed in lately, each at the time a device approved it, and who joined, where
 * joins with nothing between them share a line ("ava and jules joined"), unless one is newer than
 * `seenAt` and the other isn't, so New never names someone seen before. `own` is this browser's key,
 * which it doesn't tell itself about.
 */
export function activityLines(page: ActivityPage, own: string, seenAt = Infinity): ActivityLine[] {
  const lines: ActivityLine[] = [
    ...page.items.map((item) => ({ at: item.kind === "like" ? item.time : item.post.time, item })),
    ...(page.browsers ?? []).filter((browser) => browser.key !== own).map((browser) => ({ at: browser.added, browser })),
    ...(page.joins ?? []).map((join) => ({ at: join.time, joins: [join] })),
  ];
  // Items arrive in order, and a sort keeps ties as they came.
  lines.sort((a, b) => b.at - a.at);
  return lines.reduce<ActivityLine[]>((shared, line) => {
    const last = shared.at(-1);
    if (last && "joins" in last && "joins" in line && last.at > seenAt === line.at > seenAt) last.joins.push(...line.joins);
    else shared.push(line);
    return shared;
  }, []);
}

/**
 * The newest thing Activity shows, by its time as `activityLines` places it: what `PUT /me/seen` says
 * was read, so the member's other devices count it read. 0 for nothing.
 */
export function newestActivity(page: ActivityPage): number {
  return Math.max(0, ...page.items.map((item) => (item.kind === "like" ? item.time : item.post.time)),
    ...(page.browsers ?? []).map((browser) => browser.added), ...(page.joins ?? []).map((join) => join.time));
}

/**
 * Where New ends after a read of Activity that says it was read up to `seen` on any device. It only
 * moves forward, and not while someone is reading Activity here (`reading`), so nothing moves under
 * them. Opening the page on Activity, showing its tab, or coming back to it after a while isn't reading yet, or
 * a tab left on Activity would show as new what the phone had read.
 */
export const seenAfterRead = (seenAt: number, seen: number | undefined, reading: boolean) =>
  reading ? seenAt : Math.max(seenAt, seen ?? 0);

/**
 * Members, the most recently active first, you among them, then those who haven't done anything yet by username,
 * as the iPhone's drawer and Members screen list them.
 */
export function byActivity(members: Member[]): Member[] {
  return [...members].sort((a, b) => {
    const x = a.active ?? null, y = b.active ?? null;
    if (x !== null && y !== null && x !== y) return y - x;
    if (x !== null && y === null) return -1;
    if (x === null && y !== null) return 1;
    return a.username.localeCompare(b.username);
  });
}

/**
 * "helen", "helen and theo", "helen, theo, and sana", and past the names it has, "helen, theo, and
 * 3 others", as the iPhone says it. `names` are the newest first, of `count` people.
 */
export function peopleNames(names: string[], count = names.length) {
  const total = Math.max(count, names.length);
  // Everyone by name when it has them all, or else two names and the rest as a number.
  const shown = total <= names.length ? names : names.slice(0, 2);
  const others = total - shown.length;
  const parts = others ? [...shown, others === 1 ? "1 other" : `${others} others`] : shown;
  return parts.length <= 2 ? parts.join(" and ") : `${parts.slice(0, -1).join(", ")}, and ${parts.at(-1)}`;
}

type Picture = Extract<Post["embeds"][number], { type: "image" }>;

/** A post's first picture: what a like's Activity row shows at its end, as on X and the iPhone. */
export const firstPicture = (post: Post) => post.embeds.find((embed): embed is Picture => embed.type === "image");

/**
 * Link cards, as the iPhone's `NetworkModel.LinkCard`. A picture at least this much wider than tall, and this
 * many pixels wide, goes across the top of the card. Narrower or smaller ones stay square beside the words.
 */
export const WIDE_SHAPE = 1.5;
export const WIDE_PIXELS = 400;

/** Whether a preview's picture goes across the top of its card. An older network sends no size: never. */
export const isWide = (preview: LinkPreview) =>
  Boolean(preview.image && preview.width && preview.height && preview.width >= WIDE_PIXELS && preview.width / preview.height >= WIDE_SHAPE);

const X_HOSTS = new Set(["x.com", "www.x.com", "mobile.x.com", "twitter.com", "www.twitter.com", "mobile.twitter.com"]);
const X_TITLE = /^(.+) \(@([A-Za-z0-9_]{1,15})\) on (?:X|Twitter)$/;

/** The handle and ID in a link to a post on X (`x.com/<handle>/status/<id>`, or twitter.com's), or null. */
export function xPostLink(url: string): { handle: string; id: string } | null {
  let parsed: URL;
  try {
    parsed = new URL(url);
  } catch {
    return null;
  }
  const path = /^\/([^/]+)\/status\/(\d+)/.exec(parsed.pathname);
  return X_HOSTS.has(parsed.host.toLowerCase()) && path ? { handle: path[1]!, id: path[2]! } : null;
}

/**
 * A link to a post on X, read from what X's own tags say: the title "Name (@handle) on X" and the post's
 * text as the description. Its picture is the author's, a square up to 400 pixels (`_400x400`), or else
 * the post's photo or a still of its video. Null for any other page.
 */
export function xPost(url: string, preview: LinkPreview): { name: string; handle: string; text: string | null; avatar: string | null; photo: string | null } | null {
  if (!xPostLink(url)) return null;
  const title = X_TITLE.exec(preview.title ?? "");
  if (!title) return null;
  const image = preview.image ?? null;
  const author = image !== null && preview.width !== undefined && preview.width === preview.height && preview.width <= WIDE_PIXELS;
  // Without a size, from an older network, a picture is taken as the author's.
  const unsized = preview.width === undefined || preview.height === undefined;
  return {
    name: title[1]!, handle: title[2]!, text: preview.description ?? null,
    avatar: author || unsized ? image : null, photo: author || unsized ? null : image,
  };
}

/** Whether a link embed shows as a card with the page's own words, which needs a title (`Cards`). */
export const hasCard = (embed: Post["embeds"][number]): embed is Extract<Post["embeds"][number], { type: "link" }> =>
  embed.type === "link" && embed.post === undefined && Boolean(embed.preview?.title);

/**
 * What's left of `text` without the link at its end, when a card under the text says that link, and
 * whether the card is a quote's. Null when the end is no such link.
 */
function withoutEndLink(text: string, post: Post, host: string): { text: string; quote: boolean } | null {
  const end = /(?:^|\s)(\S+)\s*$/.exec(text);
  if (!end) return null;
  const rest = text.slice(0, end.index).trimEnd();
  const link = end[1]!;
  const quoted = /^https:\/\/([^\s/]+)\/p\/(0x[0-9a-fA-F]{40})$/.exec(link);
  if (quoted) {
    const here = quoted[1]!.toLowerCase() === host.toLowerCase();
    const [url, hash] = [link.toLowerCase(), quoted[2]!.toLowerCase()];
    const carded = post.embeds.some((embed) =>
      embed.type === "post" ? here && embed.hash.toLowerCase() === hash : embed.type === "link" && embed.post !== undefined && embed.url.toLowerCase() === url);
    if (carded) return { text: rest, quote: true };
  }
  // An app may send `https://` for an address typed without it.
  const carded = post.embeds.some((embed) => hasCard(embed) && (embed.url === link || embed.url === `https://${link}`));
  return carded ? { text: rest, quote: false } : null;
}

/**
 * A post's text as it shows: without the links at its end that a card under it says, as on X.
 * - **A link to a post on this network,** `host`, with a quote's card or "This post was deleted", as on
 *   the iPhone. One the network sent no post for stays, as a network before quotes does. A link with
 *   another host goes only when the network sent a post for that very link, as one that moved does for
 *   the address it had before (docs/NETWORK.md, A network that moves).
 * - **A link to a page,** with the card its author's app made. One with no card stays, since the link
 *   is then all there is.
 * A link in the middle stays.
 */
export function shownText(post: Post, host: string) {
  if (post.poll) return pollQuestion(post.text);
  let text = post.text;
  for (let cut = withoutEndLink(text, post, host); cut; cut = withoutEndLink(text, post, host)) text = cut.text;
  return text;
}

/**
 * The words an Activity row shows for a post, as the iPhone does: its text as it shows, or for one
 * without, that it quotes a post, or its link. Empty for a post that's only pictures, since its
 * pictures show.
 */
export function postLine(post: Post, host: string) {
  const text = shownText(post, host);
  if (text.trim()) return text;
  // Only links, each with a card: a quote says so, and a page's link falls to its label below.
  for (let rest = post.text, cut = withoutEndLink(rest, post, host); cut; rest = cut.text, cut = withoutEndLink(rest, post, host)) {
    if (cut.quote) return "Quoted post";
  }
  const link = post.embeds.find((embed) => embed.type === "link");
  if (link) return linkLabel(link.url);
  if (firstPicture(post)) return "";
  if (post.embeds.some((embed) => embed.type === "post")) return "Quoted post";
  return post.parent ? "Reply" : "Post";
}

/** A link as a few words: its host without "www.", and its path. */
export function linkLabel(url: string) {
  try {
    const { host, pathname } = new URL(url);
    return host.replace(/^www\./i, "") + (pathname === "/" ? "" : pathname);
  } catch {
    return url;
  }
}
