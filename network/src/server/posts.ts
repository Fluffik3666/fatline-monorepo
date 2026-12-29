import { joinMentions, MAX_POLL_OPTIONS, STORY_SECONDS } from "../protocol/text.ts";
import { postLinkHosts } from "./env.ts";
import type { Context, Viewer } from "./env.ts";
import type { BrowserNote, FeedJoin } from "../protocol/api.ts";
import { cursorFor, readCursor } from "./cursor.ts";
import { badRequest, json, readJSON, notFound } from "./http.ts";
import { ownPostHash } from "./links.ts";
import { mediaFor, mediaLinks } from "./media.ts";
import type { StoredEmbed } from "./messages.ts";
import { networkOrigin } from "../protocol/approvals.ts";
import { displayUsername, FEEDBACK_FID } from "./identity.ts";
import { KEEPS, settings, storiesOn, usernames, versionTag, versionTagInfo, versionTagWith, viewerMutes } from "./store.ts";
import { RecentThreads } from "./recent-threads.ts";

/** Reading posts: the feed, a post with its replies, and activity. */

const PAGE = 50;

export interface PostRow {
  hash: string;
  fid: number;
  time: number;
  parent: string | null;
  parent_fid: number | null;
  /** The conversation's post, for a reply. */
  root: string | null;
  text: string;
  mentions: string;
  embeds: string;
  message: string | null;
  deleted: number | null;
  replies: number;
  likes: number;
  liked: number | null;
  emoji?: string | null;
  /** 1 for a story (stories.ts). */
  story: number;
  /** For a reply to a story: the story's hash and author, kept after the story goes. */
  story_reply: string | null;
  story_reply_fid: number | null;
  /** When a reply to a story, or a reply under one, goes with the story (migrations.ts, posts_ending). */
  ends: number | null;
  /** A poll's options, a JSON array of strings; null for any other post (migrations.ts, posts.poll). */
  poll: string | null;
  /** The viewer's vote on a poll, its option from 0; null for no vote, and for a post that isn't a poll. */
  voted: number | null;
}

// Counts are kept on each post (see schema.ts), so reading one doesn't read its replies and likes.
// `extra` adds columns, after the ones a PostRow has.
const selectFor = (extra = "") => `SELECT p.hash, p.fid, p.time, p.parent, p.parent_fid, COALESCE(p.root, p.parent) AS root, p.text, p.mentions, p.embeds, p.message, p.deleted,
  p.reply_count AS replies, p.like_count AS likes, p.story, p.story_reply, p.story_reply_fid, p.ends,
  (SELECT l.reaction FROM likes l WHERE l.post = p.hash AND l.fid = ?1) AS liked, p.poll,
  CASE WHEN p.like_count > 0 THEN (SELECT json_group_object(reaction, n) FROM
    (SELECT reaction, count(*) n FROM likes INDEXED BY emoji_counts WHERE post = p.hash AND reaction != 1 GROUP BY reaction)) END AS emoji,
  CASE WHEN p.poll IS NULL THEN NULL ELSE (SELECT v.choice FROM votes v WHERE v.post = p.hash AND v.fid = ?1) END AS voted${extra}
  FROM posts p`;

/**
 * Quiet feedback (docs/NETWORK.md, Feedback): a post sent to feedback (posts.to_feedback: not a reply,
 * its text started with @feedback, with Feedback on) is in its author's feed and the admin's, and nobody
 * else's. Feeds only: it still opens by its hash, from a mention, a quote, a link or a notification, and
 * Activity has it as before. The admin is the account that runs the network, in an app or a browser.
 */
const seesAllFeedback = (context: Context, viewer: Viewer) => viewer.fid === context.adminFid;
/**
 * Part of a feed's version tag: the admin's has them all, anyone else's their own. Never nothing, so no answer
 * an older server kept, which left none out, is taken for one of these.
 */
const toFeedbackTag = (all: boolean) => (all ? "+all" : "+own");
/** A post that isn't one of those, or is the viewer's own, `?1`. */
const OWN_OR_NOT_TO_FEEDBACK = "(p.to_feedback = 0 OR p.fid = ?1)";
/**
 * A reply whose conversation isn't under someone else's, for a feed that lists replies on their own.
 * posts_to_feedback holds only those posts, so they're read once as a list, not looked up reply by reply.
 */
const NOT_UNDER_TO_FEEDBACK = `(p.parent IS NULL OR COALESCE(p.root, p.parent) NOT IN
  (SELECT h.hash FROM posts h INDEXED BY posts_to_feedback WHERE h.to_feedback = 1 AND h.fid != ?1))`;

export const NOT_MUTED = "p.fid NOT IN (SELECT muted FROM mutes WHERE fid = ?1)";
/** A post, or a reply to someone the viewer hasn't muted. */
const TO_NOBODY_MUTED = "(p.parent_fid IS NULL OR p.parent_fid NOT IN (SELECT muted FROM mutes WHERE fid = ?1))";

/**
 * Posts whose hash is in `?2`, a JSON array. D1 takes at most 100 values in a statement, so a list
 * is one value however long it gets.
 */
const HASH_IN_LIST = "p.hash IN (SELECT value FROM json_each(?2))";

/** The statement `selectPosts` runs, for a batch. */
function postsStatement(context: Context, viewer: Viewer, rest: string, params: unknown[]) {
  return context.db.prepare(`${selectFor()} ${rest}`).bind(viewer.fid, ...params);
}

/** Posts by `rest`, a statement's WHERE and what follows it. */
export async function selectPosts(context: Context, viewer: Viewer, rest: string, params: unknown[]) {
  return (await postsStatement(context, viewer, rest, params).all<PostRow>()).results;
}

/**
 * The post an embed quotes: a quote's, or the one a link to a post on this network names, which shows
 * as a quote too, so a post that pasted the link reads like one that quoted it.
 */
export function quotedBy(embed: StoredEmbed, hosts: readonly string[]): string | null {
  if (embed.kind === "post") return embed.hash;
  return embed.kind === "link" ? ownPostHash(embed.url, hosts) : null;
}

/** A vote as `votesFor` reads it: whose, for which option, when, and whether the viewer muted them. */
export interface VoteRow {
  post: string;
  fid: number;
  choice: number;
  time: number;
  muted: number;
}

/**
 * A poll's `counts` and `fids` from its options and its votes. Everyone's votes are counted; `fids`
 * names up to 4 for each option, newest vote first and the higher FID first among equal times, without
 * anyone the viewer muted. A vote for a place the options don't have is ignored.
 */
export function pollTally(options: readonly string[], votes: readonly Pick<VoteRow, "fid" | "choice" | "time" | "muted">[]) {
  const counts = options.map(() => 0);
  const fids: number[][] = options.map(() => []);
  for (const vote of [...votes].sort((a, b) => b.time - a.time || b.fid - a.fid)) {
    if (vote.choice < 0 || vote.choice >= options.length) continue;
    counts[vote.choice]!++;
    if (!vote.muted && fids[vote.choice]!.length < MAX_FACES_PER_OPTION) fids[vote.choice]!.push(vote.fid);
  }
  return { counts, fids };
}

/** How many voters' FIDs a poll names on each option; who voted has the rest. */
const MAX_FACES_PER_OPTION = 4;

/** Every vote on the polls in `hashes`, for one statement; `?1` is the viewer, whose mutes mark the rows. */
const votesFor = (context: Context, viewer: Viewer, hashes: string[]) => context.db
  .prepare(`SELECT v.post, v.fid, v.choice, v.time, v.fid IN (SELECT muted FROM mutes WHERE fid = ?1) AS muted
    FROM json_each(?2) j JOIN votes v INDEXED BY votes_by_post_and_time ON v.post = j.value`)
  .bind(viewer.fid, JSON.stringify(hashes))
  .all<VoteRow>();

/**
 * Turns rows into Posts, with quoted posts filled in. A nested post, such as a quoted one, comes without
 * embeds, or with only its pictures when `pictures` is set, as quoted posts and the post a reply
 * answers in activity do. A poll comes with its `poll`, but not nested, in a story, or with `noPolls`
 * (Activity's items): there it's its text.
 */
export async function postsJSON(context: Context, viewer: Viewer, rows: PostRow[], options: { nested?: boolean; pictures?: boolean; stories?: boolean; noPolls?: boolean; profileSince?: number } = {}) {
  if (rows.length === 0) return [];
  const kept = (embeds: StoredEmbed[]) =>
    options.nested ? (options.pictures ? embeds.filter((embed) => embed.kind === "image") : []) : embeds;
  const quoted = new Map<string, unknown>();
  // Most replies have no embeds. Gather lookup keys once, only on rows that do.
  const hashes = new Set<string>();
  const imageIds: string[] = [];
  const previews: string[] = [];
  const expand = !options.nested && !options.stories;
  const hosts = postLinkHosts(context);
  const embedsByRow = rows.map((row) => {
    if (row.deleted !== null || row.embeds === "[]") return [];
    const embeds = kept(JSON.parse(row.embeds) as StoredEmbed[]);
    let hasLink = false;
    for (const embed of embeds) {
      if (embed.kind === "image") imageIds.push(embed.id);
      if (!expand) continue;
      if (embed.kind === "link") hasLink = true;
      const hash = quotedBy(embed, hosts);
      if (hash) hashes.add(hash);
    }
    if (hasLink) previews.push(row.hash);
    return embeds;
  });

  const needsNames = !options.stories && rows.some((row) => row.deleted === null && row.mentions !== "[]");
  // The polls' votes are read only when a row is a poll, so a page without one costs what it did.
  const polls = options.nested || options.stories || options.noPolls ? [] : rows.filter((row) => row.deleted === null && row.poll !== null && row.poll !== undefined);
  const votes = new Map<string, VoteRow[]>();
  // Quoted posts, the names and pictures, and the polls' votes need nothing from each other, so they're read at once.
  const [names, { images, own }] = await Promise.all([
    needsNames ? usernames(context) : new Map<number, string>(),
    mediaFor(context, imageIds, previews),
    hashes.size > 0
      ? (async () => {
          const params: unknown[] = [JSON.stringify([...hashes])];
          let where = `WHERE p.deleted IS NULL AND ${HASH_IN_LIST}`;
          if (options.profileSince !== undefined) {
            where += ` AND ${PROFILE_VISIBLE}`;
            params.push(options.profileSince);
          }
          const quotedRows = await selectPosts(context, viewer, where, params);
          const built = await postsJSON(context, viewer, quotedRows, { nested: true, pictures: true });
          quotedRows.forEach((row, index) => quoted.set(row.hash, built[index]));
        })()
      : undefined,
    polls.length > 0
      ? (async () => {
          for (const vote of (await votesFor(context, viewer, polls.map((row) => row.hash))).results) {
            const list = votes.get(vote.post);
            if (list) list.push(vote);
            else votes.set(vote.post, [vote]);
          }
        })()
      : undefined,
  ]);
  const needsLinks = images.size > 0 || [...own.values()].some((preview) => Boolean(preview.image));
  const links = needsLinks ? await mediaLinks(context) : null;

  return rows.map((row, index) => {
    const base = { hash: row.hash, fid: row.fid, time: row.time, parent: row.parent, parentFid: row.parent_fid, root: row.root, replies: row.replies };
    if (row.deleted !== null) return { ...base, text: "", mentions: [], embeds: [], likes: 0, liked: false, deleted: true };
    const mentions = row.mentions === "[]" ? [] : JSON.parse(row.mentions) as { fid: number; position: number }[];
    const embeds = !embedsByRow[index]!.length ? [] : embedsByRow[index]!.flatMap((embed): Record<string, unknown>[] => {
      if (embed.kind === "post") return [{ type: "post", hash: embed.hash, post: quoted.get(embed.hash) ?? null }];
      if (embed.kind === "image") {
        const image = images.get(embed.id);
        return image && links
          ? [{
              type: "image",
              url: embed.url,
              width: image.width,
              height: image.height,
              src: links.link(embed.id, image.type === "image/gif" ? "poster" : "display"),
              ...(image.type === "image/gif" && image.loop_bytes !== -1 ? {
                loop: image.loop_bytes && image.loop_bytes > 0
                  ? { url: links.link(embed.id, "loop"), bytes: image.loop_bytes }
                  : { bytes: image.bytes },
              } : {}),
              full: links.link(embed.id, "original"),
              ...(image.thumbhash ? { thumbhash: image.thumbhash } : {}),
            }]
          : [];
      }
      // A link to a post here comes with that post, or null once it's gone, and no preview: the page
      // behind it shows nothing from the post.
      const linked = ownPostHash(embed.url, hosts);
      if (linked) return [{ type: "link", url: embed.url, post: quoted.get(linked) ?? null }];
      // The preview the author's app sent, if any.
      const found = own.get(`${row.hash} ${embed.url}`);
      const preview = found && (found.title || found.description || found.image)
        ? {
            ...(found.title ? { title: found.title } : {}),
            ...(found.description ? { description: found.description } : {}),
            ...(found.image && links ? { image: links.link(found.image, "display") } : {}),
            ...(found.image && links && found.width && found.height ? { width: found.width, height: found.height } : {}),
          }
        : null;
      return [{ type: "link", url: embed.url, preview }];
    });
    return {
      ...base,
      text: mentions.length === 0 ? row.text : joinMentions({ text: row.text, fids: mentions.map((mention) => mention.fid), positions: mentions.map((mention) => mention.position) }, names),
      mentions: mentions.length === 0 ? [] : [...new Set(mentions.map((mention) => mention.fid))].map((fid) => ({ fid, username: displayUsername(fid, names.get(fid) ?? null) })),
      embeds,
      likes: row.likes,
      liked: !!row.liked,
      ...(row.liked && row.liked !== 1 ? { reaction: row.liked } : {}),
      ...(row.emoji && row.emoji !== "{}" ? { reactions: JSON.parse(row.emoji) as Record<string, number> } : {}),
      deleted: false,
      // FEEDBACK_FID's own replies have none: nobody signed them.
      ...(row.message === null ? {} : { message: row.message }),
      ...(row.story ? { story: true } : {}),
      // A reply to a story names it outside its embeds, so older apps read a plain post (docs/NETWORK.md, Stories).
      ...(row.story_reply !== null && row.story_reply_fid !== null ? { storyReply: { fid: row.story_reply_fid, hash: row.story_reply } } : {}),
      // A reply to a story, and each reply under it, goes when the story does: apps show when, and hide it then.
      ...(row.ends !== null ? { ends: row.ends } : {}),
      // A poll's options with who chose what; `voted` is the viewer's own, and the shared copy of a feed
      // holds null there, laid over for each viewer (withPostLikes).
      ...(polls.includes(row)
        ? (() => {
            const options = (JSON.parse(row.poll!) as string[]).slice(0, MAX_POLL_OPTIONS);
            return { poll: { options, ...pollTally(options, votes.get(row.hash) ?? []), voted: row.voted ?? null } };
          })()
        : {}),
    };
  });
}

/** Search uses feed visibility for both matches and locally bookmarked hashes. Queries
 * stay out of request URLs, shared feed caches and server-side bookmark storage. */
export async function searchPosts(context: Context, viewer: Viewer, request: Request) {
  const { q = "", author, media, hashes, cursor } = await readJSON(request);
  if (typeof q !== "string" || q.length > 256 || (author != null && (!Number.isSafeInteger(author) || Number(author) < 0))
    || (media != null && typeof media !== "boolean") || (cursor != null && typeof cursor !== "string"))
    throw badRequest("Check the search filters.");
  const words = [...new Set(q.trim().split(/\s+/).filter(Boolean))];
  if (words.length > 12) throw badRequest("Search for up to 12 words.");
  const after = readCursor(cursor ?? null);
  const filters = ["p.deleted IS NULL", "p.story = 0", "(p.ends IS NULL OR p.ends > ?)", NOT_MUTED, TO_NOBODY_MUTED];
  const args: unknown[] = [context.now];
  if (!seesAllFeedback(context, viewer)) filters.push(OWN_OR_NOT_TO_FEEDBACK, NOT_UNDER_TO_FEEDBACK);
  if (author != null) { filters.push("p.fid = ?"); args.push(author); }
  if (media) filters.push("EXISTS (SELECT 1 FROM post_media m WHERE m.post = p.hash)");
  if (hashes != null) {
    if (!Array.isArray(hashes) || hashes.length > PAGE || !hashes.every(h => typeof h === "string" && /^0x[a-f0-9]{40}$/.test(h)))
      throw badRequest("Check the saved posts.");
    filters.push("p.hash IN (SELECT value FROM json_each(?))");
    args.push(JSON.stringify(hashes));
  }
  for (const word of words) { filters.push("instr(lower(p.text), lower(?)) > 0"); args.push(word); }
  if (after) { filters.push("(p.time, p.hash) < (?, ?)"); args.push(after.time, after.hash); }
  const rows = await selectPosts(context, viewer,
    `WHERE ${filters.join(" AND ")} ORDER BY p.time DESC, p.hash DESC LIMIT ${PAGE + 1}`, args);
  const page = rows.slice(0, PAGE);
  if (Array.isArray(hashes)) page.sort((a, b) => hashes.indexOf(a.hash) - hashes.indexOf(b.hash));
  return json({ posts: await postsJSON(context, viewer, page), next: rows.length > PAGE ? cursorFor(page.at(-1)!) : null });
}

/**
 * A profile excludes feedback and story conversations even for their authors. Check the same rule
 * for a quote or a pasted post link. An ancestor can be a deleted placeholder or an old story reply
 * without ends. Walk by primary key, even through placeholders. ?1 is the viewer, ?3 the cutoff.
 */
const PROFILE_VISIBLE = `p.deleted IS NULL AND p.story = 0 AND p.ends IS NULL AND p.story_reply IS NULL
  AND p.time >= ?3 AND p.to_feedback = 0 AND p.fid != ${FEEDBACK_FID} AND ${NOT_MUTED} AND ${TO_NOBODY_MUTED}
  AND (p.parent IS NULL OR NOT EXISTS (
    WITH RECURSIVE ancestors(hash) AS (
      SELECT p.parent UNION SELECT a.parent FROM ancestors JOIN posts a ON a.hash = ancestors.hash WHERE a.parent IS NOT NULL
    )
    SELECT 1 FROM ancestors JOIN posts a ON a.hash = ancestors.hash
    WHERE a.to_feedback = 1 OR a.story = 1 OR a.story_reply IS NOT NULL OR a.ends IS NOT NULL
      OR a.fid = ${FEEDBACK_FID} OR a.fid IN (SELECT muted FROM mutes WHERE fid = ?1)
  ))`;

/** A member's posts or replies in the order they wrote them. No shared cache or Home state. */
export async function memberHistory(context: Context, viewer: Viewer, fid: number, request: Request) {
  const params = new URL(request.url).searchParams;
  const kind = params.get("kind") ?? "posts";
  if ((kind !== "posts" && kind !== "replies") || params.getAll("kind").length > 1 || params.getAll("cursor").length > 1) {
    throw badRequest("Choose posts or replies and at most one cursor.");
  }
  const cursor = readCursor(params.get("cursor"));
  const keep = KEEPS[(await settings(context)).retention];
  const since = keep === null ? 0 : context.now - keep;
  const replies = kind === "replies";
  const rows = await selectPosts(context, viewer,
    `INDEXED BY ${replies ? "member_replies" : "member_posts"}
      WHERE p.fid = ?2 AND p.parent IS ${replies ? "NOT " : ""}NULL AND ${PROFILE_VISIBLE}
      ${cursor ? "AND (p.time, p.hash) < (?4, ?5)" : ""}
      ORDER BY p.time DESC, p.hash DESC LIMIT ${PAGE + 1}`,
    [fid, since, ...(cursor ? [cursor.time, cursor.hash] : [])]);
  const page = rows.slice(0, PAGE);
  return json({
    posts: await postsJSON(context, viewer, page, { profileSince: since }),
    next: rows.length > PAGE ? cursorFor(page.at(-1)!) : null,
  });
}

type BuiltPost = Awaited<ReturnType<typeof postsJSON>>[number];
type SkeletonFeed = { posts: BuiltPost[]; joins: FeedJoin[]; next: string | null };
type SkeletonItem = {
  post: BuiltPost;
  replies: BuiltPost[];
  more: boolean;
  /** `threads=2` only: the post's author's own replies continuing it, and the replies behind the shown ones. */
  run?: BuiltPost[];
  behind?: { count: number; fids: number[] };
};
type SkeletonThreads = { items: SkeletonItem[]; joins: FeedJoin[]; next: string | null };

const EMPTY_LIKES: ReadonlyMap<string, number> = new Map();
const EMPTY_VOTES: ReadonlyMap<string, number> = new Map();

const skeletonKey = (context: Context, sharedTag: string) => new Request(`${networkOrigin(context.host)}/__skeleton/${sharedTag}`);

async function readSkeleton<T>(context: Context, sharedTag: string): Promise<T | null> {
  const cache = typeof caches === "undefined" ? undefined : caches.default;
  const kept = await cache?.match(skeletonKey(context, sharedTag));
  if (!kept) return null;
  return (await kept.json()) as T;
}

function writeSkeleton(context: Context, sharedTag: string, skeleton: unknown) {
  const cache = typeof caches === "undefined" ? undefined : caches.default;
  if (!cache) return;
  context.waitUntil(
    cache.put(skeletonKey(context, sharedTag), new Response(JSON.stringify(skeleton), {
      headers: { "content-type": "application/json", "cache-control": "max-age=3600" },
    })),
  );
}

function withPostLikes(post: BuiltPost, liked: ReadonlyMap<string, number>, voted: ReadonlyMap<string, number>): BuiltPost {
  if (post.deleted) return post;
  const embeds = post.embeds.map((embed) =>
    embed.post && typeof embed.post === "object"
      ? { ...embed, post: withPostLikes(embed.post as BuiltPost, liked, voted) }
      : embed,
  );
  // The viewer's own vote, `null` in the shared copy.
  const type = liked.get(post.hash);
  return { ...post, embeds, liked: type !== undefined, reaction: type === 1 ? undefined : type, ...("poll" in post && post.poll ? { poll: { ...post.poll, voted: voted.get(post.hash) ?? null } } : {}) };
}

/** The hashes of the polls among `posts`, whose `voted` is the viewer's to lay over. */
const pollHashes = (posts: readonly BuiltPost[]) => posts.flatMap((post) => ("poll" in post && post.poll ? [post.hash] : []));

function collectPostHashes(posts: readonly BuiltPost[]): string[] {
  const hashes = new Set<string>();
  for (const post of posts) {
    if (post.deleted) continue;
    hashes.add(post.hash);
    for (const embed of post.embeds) {
      const quoted = embed.post as BuiltPost | null | undefined;
      if (quoted && typeof quoted === "object" && !quoted.deleted) hashes.add(quoted.hash);
    }
  }
  return [...hashes];
}

/** The option the viewer chose in each of the polls in `hashes`, by hash; nothing is read for none. */
async function votedByViewer(context: Context, fid: number, hashes: string[]): Promise<Map<string, number>> {
  if (hashes.length === 0) return new Map();
  const { results } = await context.db
    .prepare("SELECT post, choice FROM votes WHERE post IN (SELECT value FROM json_each(?2)) AND fid = ?1")
    .bind(fid, JSON.stringify(hashes))
    .all<{ post: string; choice: number }>();
  return new Map(results.map((row) => [row.post, row.choice]));
}

async function likedByViewer(context: Context, fid: number, hashes: string[]): Promise<Map<string, number>> {
  if (hashes.length === 0) return new Map();
  const { results } = await context.db
    .prepare("SELECT post, reaction FROM likes WHERE post IN (SELECT value FROM json_each(?2)) AND fid = ?1")
    .bind(fid, JSON.stringify(hashes))
    .all<{ post: string; reaction: number }>();
  return new Map(results.map((row) => [row.post, row.reaction]));
}

/**
 * GET /feed. Deleted posts stay out of the feed, even with replies, and so do posts sent to feedback
 * that aren't the viewer's, unless the viewer is the admin (seesAllFeedback). With `replies=1` replies are in it
 * too, each naming whom it answers in `parentFid`, except replies to someone the viewer muted. An app
 * asks for them once it can show whom a reply answers; one that doesn't ask gets posts alone, as before.
 */
export async function feed(context: Context, viewer: Viewer, request: Request) {
  const parameters = new URL(request.url).searchParams;
  const cursorText = parameters.get("cursor");
  const cursor = readCursor(cursorText);
  // threads=2, or threads=1 with stacks=2: iPhone asks the second way, so an older network, which ignores
  // stacks, answers with threads=1's stacks rather than a flat feed.
  const threads = parameters.get("threads");
  const stacked = threads === "2" || (threads === "1" && parameters.get("stacks") === "2");
  if (threads === "1" || stacked) return threadedFeed(context, viewer, cursor, cursorText, request, stacked ? 2 : 1);
  const replies = parameters.get("replies") === "1";
  // The admin's feed has every post sent to feedback, so it's theirs alone, and so is that of a member with one of their own.
  const all = seesAllFeedback(context, viewer);
  // Nothing changed since the device last read this page: one row read, not the whole feed.
  const { tag, sharedTag } = await versionTagInfo(
    context,
    viewer.fid,
    `feed${replies ? "+replies" : ""}${toFeedbackTag(all)}/${cursorText ?? ""}`,
    { withShared: !replies && !all, ownFeedback: !replies && !all },
  );
  if (matchesTag(request, tag)) return notModified(tag);
  return cachedRead(context, tag, async () => {
    if (!replies && sharedTag) {
      const hit = await readSkeleton<SkeletonFeed>(context, sharedTag);
      if (hit) {
        const [liked, voted] = await Promise.all([
          likedByViewer(context, viewer.fid, collectPostHashes(hit.posts)),
          votedByViewer(context, viewer.fid, pollHashes(hit.posts)),
        ]);
        return liked.size === 0 && voted.size === 0 ? hit : { ...hit, posts: hit.posts.map((post) => withPostLikes(post, liked, voted)) };
      }
    }
    const rows = await selectPosts(
      context,
      viewer,
      `WHERE ${replies ? TO_NOBODY_MUTED : "p.parent IS NULL"} AND p.story = 0 AND p.deleted IS NULL AND ${NOT_MUTED}
        ${all ? "" : `AND ${OWN_OR_NOT_TO_FEEDBACK}${replies ? ` AND ${NOT_UNDER_TO_FEEDBACK}` : ""}`}
        ${cursor ? "AND (p.time < ?2 OR (p.time = ?2 AND p.hash < ?3))" : ""}
        ORDER BY p.time DESC, p.hash DESC LIMIT ${PAGE + 1}`,
      cursor ? [cursor.time, cursor.hash] : [],
    );
    const page = rows.slice(0, PAGE);
    const more = rows.length > PAGE;
    // Who joined is in Activity now (`joins=1`). Older apps still read the list here, so it stays, empty.
    const answer: SkeletonFeed = { posts: await postsJSON(context, viewer, page), joins: [], next: more ? cursorFor(page.at(-1)!) : null };
    if (!replies && sharedTag) {
      writeSkeleton(context, sharedTag, { ...answer, posts: answer.posts.map((post) => withPostLikes(post, EMPTY_LIKES, EMPTY_VOTES)) });
    }
    return answer;
  });
}

/**
 * Who joined between an Activity page's oldest item and the one before it, newest first, for its
 * "sam joined" lines: on the first page everyone newer than its last item, and on the last page
 * everyone back to `joins_after` (migrations.ts), so each join is on one page. Not the viewer, nor
 * anyone they muted. Someone who left or was removed has no row, so their join goes too.
 */
async function joinsFor(context: Context, viewer: Viewer, before: number | null, after: number | null) {
  const { results } = await context.db
    .prepare(`SELECT fid, username, avatar_media, farcaster_media, joined FROM members
      WHERE joined > MAX(COALESCE(?2, 0), COALESCE((SELECT CAST(value AS INTEGER) FROM settings WHERE key = 'joins_after'), 0))
        ${before === null ? "" : "AND joined <= ?3"}
        AND fid != ?1 AND fid NOT IN (SELECT muted FROM mutes WHERE fid = ?1)
      ORDER BY joined DESC, fid DESC LIMIT ${PAGE}`)
    .bind(viewer.fid, after, ...(before === null ? [] : [before]))
    .all<{ fid: number; username: string | null; avatar_media: string | null; farcaster_media: string | null; joined: number }>();
  if (results.length === 0) return [];
  const links = await mediaLinks(context);
  return results.map((row) => {
    // Their own picture, or else the one an older deploy copied in (store.ts, MemberRow).
    const avatar = row.avatar_media ?? row.farcaster_media;
    return { fid: row.fid, username: displayUsername(row.fid, row.username), avatar: avatar ? links.link(avatar, "thumb") : null, time: row.joined };
  });
}

/**
 * The replies the viewer, `?1`, doesn't see in the conversations whose posts are in `?2`, a JSON array:
 * those by someone they muted, and every reply under one, however deep. Read from those people's own
 * posts, so a viewer who muted no one reads nothing for it.
 */
const GONE_UNDER = `WITH RECURSIVE gone(hash) AS (
    SELECT p.hash FROM mutes m CROSS JOIN posts p INDEXED BY posts_by_fid_and_root
      WHERE m.fid = ?1 AND p.fid = m.muted AND p.root IN (SELECT value FROM json_each(?2))
    UNION
    SELECT c.hash FROM gone g JOIN posts c ON c.parent = g.hash)
  SELECT hash FROM gone`;

/** The statement `goneUnderMuted` runs, for a batch, or null when the viewer leaves nothing out. */
function goneStatement(context: Context, viewer: Viewer, roots: string[]): D1PreparedStatement | null {
  if (roots.length === 0) return null;
  const mutes = viewerMutes(context, viewer.fid);
  const hasMutes = mutes === undefined ? true : mutes !== "";
  if (!hasMutes) return null;
  return context.db.prepare(GONE_UNDER).bind(viewer.fid, JSON.stringify(roots));
}

const goneHashes = (rows: { hash: string }[]) => rows.map((row) => row.hash);

async function goneUnderMuted(context: Context, viewer: Viewer, roots: string[]) {
  const statement = goneStatement(context, viewer, roots);
  return statement ? goneHashes((await statement.all<{ hash: string }>()).results) : [];
}

/**
 * Leaves out `gone` as the statement's parameter `param`, or nothing when it's empty, so a reader who
 * muted no one in these conversations pays nothing for it.
 */
const NOT_GONE = (gone: string[], param: number) => (gone.length > 0 ? `AND p.hash NOT IN (SELECT value FROM json_each(?${param}))` : "");

/** A reply the viewer can see: not deleted, not by someone they muted, not to someone they muted. */
const VISIBLE = `p.deleted IS NULL AND ${NOT_MUTED} AND ${TO_NOBODY_MUTED}`;

/**
 * GET /feed?threads=1. One item per conversation, newest first: the post (its placeholder if it was
 * deleted while it had replies), then its newest reply the viewer can see, after that reply's parent
 * when the parent is another reply, and whether other replies they could see are behind them.
 * docs/NETWORK.md, Conversations in the feed, has the rules.
 *
 * GET /feed?threads=2 answers the same way with fuller stacks: the author's own replies continuing the post
 * come as `run`; one or two other replies all show; past two, the newest shows (with its parent when that's
 * another reply) and `behind` says how many others there are and whose, for faces and "N replies". Older apps
 * ask for 1.
 *
 * Posts come in order of `active`, their conversation's newest post, which triggers keep (migrations.ts),
 * so a long thread costs one row. Within a page, items go by what the viewer can see, so a reply from
 * someone they muted doesn't move a conversation up past others.
 */
async function threadedFeed(
  context: Context,
  viewer: Viewer,
  cursor: { time: number; hash: string } | null,
  cursorText: string | null,
  request: Request,
  version: 1 | 2,
) {
  // As in `feed`: the admin's is theirs alone, and so is that of a member with a post of their own sent to feedback.
  const all = seesAllFeedback(context, viewer);
  const { tag, sharedTag } = await versionTagInfo(
    context,
    viewer.fid,
    `feed+threads${version === 2 ? "2" : ""}${toFeedbackTag(all)}/${cursorText ?? ""}`,
    { withShared: !all, ownFeedback: !all },
  );
  if (matchesTag(request, tag)) return notModified(tag);
  return cachedRead(context, tag, async () => {
    if (sharedTag) {
      const hit = await readSkeleton<SkeletonThreads>(context, sharedTag);
      if (hit) {
        const allPosts = hit.items.flatMap((item) => [item.post, ...(item.run ?? []), ...item.replies]);
        const [liked, voted] = await Promise.all([
          likedByViewer(context, viewer.fid, collectPostHashes(allPosts)),
          votedByViewer(context, viewer.fid, pollHashes(allPosts)),
        ]);
        return liked.size === 0 && voted.size === 0 ? hit : { ...hit, items: hit.items.map((item) => itemWithLikes(item, liked, voted)) };
      }
    }
    const { results: found } = await context.db
      // Named, or SQLite takes the parent index for parent IS NULL and sorts every post. Whole posts, so
      // the page's aren't read again with their replies.
      .prepare(`${selectFor(", p.active, p.reply_count")} INDEXED BY posts_by_active WHERE p.parent IS NULL AND p.story = 0 AND ${NOT_MUTED}
        ${all ? "" : `AND ${OWN_OR_NOT_TO_FEEDBACK}`}
        ${cursor ? "AND (p.active < ?2 OR (p.active = ?2 AND p.hash < ?3))" : ""} ORDER BY p.active DESC, p.hash DESC LIMIT ${PAGE + 1}`)
      .bind(viewer.fid, ...(cursor ? [cursor.time, cursor.hash] : []))
      .all<PostRow & { active: number; reply_count: number }>();
    const page = found.slice(0, PAGE);
    const more = found.length > PAGE;
    const next = more ? cursorFor({ time: page.at(-1)!.active, hash: page.at(-1)!.hash }) : null;
    // Who joined is in Activity now (`joins=1`). Older apps still read the list here, so it stays, empty.
    const joins: FeedJoin[] = [];
    if (page.length === 0) {
      const empty: SkeletonThreads = { items: [], joins, next };
      if (sharedTag) writeSkeleton(context, sharedTag, empty);
      return empty;
    }

    // The page's posts are built while their replies are read: names, pictures and quoted posts need only
    // the page, so neither waits on the other. Caught here so a failure isn't unhandled before the await.
    const shownBuilt = postsJSON(context, viewer, page);
    shownBuilt.catch(() => {});

    // Not replies under someone they muted, however deep.
    const asked = page.filter((row) => row.reply_count > 0).map((row) => row.hash);
    const stacks = version === 2
      ? await stacksV2(context, viewer, page, asked)
      : await stacksV1(context, viewer, asked, await goneUnderMuted(context, viewer, asked));

    // The replies the stacks show, read now; a page with none reads nothing more.
    const replies = page.flatMap((row) => {
      const stack = stacks.get(row.hash);
      return stack ? [...stack.run, ...stack.shown] : [];
    });
    const replyRows = replies.length > 0 ? await selectPosts(context, viewer, `WHERE ${HASH_IN_LIST}`, [JSON.stringify(replies)]) : [];
    const [builtShown, builtReplies] = await Promise.all([shownBuilt, postsJSON(context, viewer, replyRows)]);
    const rows = [...page, ...replyRows];
    const built = [...builtShown, ...builtReplies];
    const posts = new Map(rows.map((row, index) => [row.hash, built[index]!]));

    const items = page.flatMap((row) => {
      const post = posts.get(row.hash);
      const stack = stacks.get(row.hash);
      const replies = (stack?.shown ?? []).map((hash) => posts.get(hash)).filter((each): each is BuiltPost => each !== undefined);
      const run = (stack?.run ?? []).map((hash) => posts.get(hash)).filter((each): each is BuiltPost => each !== undefined);
      // A placeholder with nothing under it the viewer can see stays out, as a deleted post does.
      if (!post || (replies.length === 0 && row.deleted !== null)) return [];
      const item: SkeletonItem = { post, replies, more: (stack?.behind.count ?? 0) > 0 };
      if (version === 2) Object.assign(item, { run, behind: stack?.behind ?? { count: 0, fids: [] } });
      return [{ time: stack?.time ?? row.time, item }];
    });
    items.sort((a, b) => b.time - a.time);
    const answer: SkeletonThreads = { items: items.map((entry) => entry.item), joins, next };
    if (sharedTag) writeSkeleton(context, sharedTag, { ...answer, items: answer.items.map((item) => itemWithLikes(item, EMPTY_LIKES, EMPTY_VOTES)) });
    return answer;
  });
}

function itemWithLikes(item: SkeletonItem, liked: ReadonlyMap<string, number>, voted: ReadonlyMap<string, number>): SkeletonItem {
  return {
    ...item,
    post: withPostLikes(item.post, liked, voted),
    replies: item.replies.map((reply) => withPostLikes(reply, liked, voted)),
    ...(item.run ? { run: item.run.map((each) => withPostLikes(each, liked, voted)) } : {}),
  };
}

/** What a conversation shows under its post: hashes, oldest first, and the time it goes by in the feed. */
type Stack = { run: string[]; shown: string[]; behind: { count: number; fids: number[] }; time: number };

const newestFirst = (a: { time: number; hash: string }, b: { time: number; hash: string }) => b.time - a.time || (b.hash > a.hash ? 1 : -1);
const oldestFirst = (a: { time: number; hash: string }, b: { time: number; hash: string }) => -newestFirst(a, b);

/**
 * `threads=1`: the newest 3 replies the viewer can see in each conversation that has any, the newest
 * and enough to know whether any are left once it and its parent show.
 */
async function stacksV1(context: Context, viewer: Viewer, asked: string[], gone: string[]) {
  const { results: recent } = asked.length > 0
    ? await context.db
      .prepare(`SELECT t.value AS root, x.hash, x.parent, x.time FROM json_each(?2) t
        JOIN posts x ON x.hash IN (SELECT p.hash FROM posts p WHERE p.root = t.value AND ${VISIBLE} ${NOT_GONE(gone, 3)}
          ORDER BY p.time DESC, p.hash DESC LIMIT 3)`)
      .bind(viewer.fid, JSON.stringify(asked), ...(gone.length > 0 ? [JSON.stringify(gone)] : []))
      .all<{ root: string; hash: string; parent: string; time: number }>()
    : { results: [] };
  const stacks = new Map<string, Stack>();
  for (const root of asked) {
    const [reply, ...rest] = recent.filter((row) => row.root === root).sort(newestFirst);
    if (!reply) continue;
    const others = rest.some((row) => row.hash !== reply.parent);
    stacks.set(root, {
      run: [],
      shown: [...(reply.parent !== root ? [reply.parent] : []), reply.hash],
      behind: { count: others ? 1 : 0, fids: [] },
      time: reply.time,
    });
  }
  return stacks;
}

/** The most of the author's own replies a conversation's run carries, and of faces behind its replies. */
const RUN_MOST = 20;
type StackReply = { hash: string; parent: string; fid: number; time: number };
const FACES_MOST = 5;

/**
 * `threads=2`: every reply the viewer can see in each conversation, for the run, an exact count behind,
 * and whose they are. One statement reads them all by `posts_by_root`, and the viewer's mutes, which
 * versionTag read already, filter them here: in SQL each mute check costs a row per reply. cost.test.ts
 * holds its budget.
 */
async function stacksV2(context: Context, viewer: Viewer, page: { hash: string; fid: number; time: number; deleted: number | null }[], asked: string[]) {
  if (asked.length === 0) return new Map<string, Stack>();
  // The replies, what's gone under a mute or feedback (`goneUnderMuted`), and the mutes, read at once: the
  // gone ones are left out here rather than in SQL, so the replies' read doesn't wait on theirs.
  // json_each enumerates the requested roots in order. Return the slot instead of repeating a
  // 42-byte root hash and omit that same hash again for replies directly to the root.
  const [{ results }, gone, listed] = await Promise.all([
    context.db
      .prepare(`SELECT t.key AS slot, p.hash, NULLIF(p.parent, p.root) AS parent, p.fid, p.parent_fid, p.time FROM json_each(?1) t
        JOIN posts p INDEXED BY posts_by_root ON p.root = t.value WHERE p.deleted IS NULL`)
      .bind(JSON.stringify(asked))
      .all<{ slot: number; hash: string; parent: string | null; fid: number; parent_fid: number | null; time: number }>(),
    goneUnderMuted(context, viewer, asked),
    (async () => viewerMutes(context, viewer.fid)
      ?? (await context.db.prepare("SELECT group_concat(muted) AS muted FROM mutes WHERE fid = ?1").bind(viewer.fid).first<{ muted: string | null }>())?.muted
      ?? "")(),
  ]);
  const left = new Set(gone);
  const muted = new Set(listed.split(",").filter(Boolean).map(Number));
  const byRoot = new Map<string, StackReply[]>();
  for (const reply of results) {
    if (left.has(reply.hash) || muted.has(reply.fid) || (reply.parent_fid !== null && muted.has(reply.parent_fid))) continue;
    const root = asked[reply.slot]!;
    const group = byRoot.get(root);
    const item = { hash: reply.hash, parent: reply.parent ?? root, fid: reply.fid, time: reply.time };
    if (group) group.push(item);
    else byRoot.set(root, [item]);
  }
  const stacks = new Map<string, Stack>();
  for (const root of page) {
    const replies = (byRoot.get(root.hash) ?? []).sort(oldestFirst);
    if (replies.length === 0) continue;
    stacks.set(root.hash, stackV2(root, replies));
  }
  return stacks;
}

/**
 * One conversation's stack for `threads=2` (docs/NETWORK.md, Conversations in the feed): the run, the author's
 * oldest reply to the post, then to that, and so on; then the other replies: all of them when there are
 * one or two, else the newest, after its parent when that's another reply, with the rest behind.
 * `replies` are the visible ones, oldest first.
 */
export function stackV2(
  root: { hash: string; fid: number; time: number; deleted: number | null },
  replies: StackReply[],
): Stack {
  const run: typeof replies = [];
  if (root.deleted === null) {
    let at = root.hash;
    while (run.length < RUN_MOST) {
      const next = replies.find((reply) => reply.parent === at && reply.fid === root.fid);
      if (!next) break;
      run.push(next);
      at = next.hash;
    }
  }
  const inRun = new Set(run.map((reply) => reply.hash));
  const rest = run.length ? replies.filter((reply) => !inRun.has(reply.hash)) : replies;
  const newest = rest.at(-1);
  const time = Math.max(root.time, run.at(-1)?.time ?? 0, newest?.time ?? 0);
  if (!newest) return { run: run.map((reply) => reply.hash), shown: [], behind: { count: 0, fids: [] }, time };
  // The newest never answers something that isn't shown: a reply it answers comes with it, even a
  // deleted one, whose placeholder isn't among the visible.
  const parentIsReply = newest.parent !== root.hash && !inRun.has(newest.parent);
  const parentShown = !parentIsReply || rest.some((reply) => reply.hash === newest.parent);
  const shown = rest.length <= 2 && parentShown
    ? rest.map((reply) => reply.hash)
    : [...(parentIsReply ? [newest.parent] : []), newest.hash];
  // A missing parent is a placeholder, never a visible row. Once the faces are full the remaining
  // replies affect only the count, which we already know from the length.
  const count = rest.length - shown.length + (parentShown ? 0 : 1);
  const fids: number[] = [];
  for (let i = rest.length - 1; count > 0 && i >= 0 && fids.length < FACES_MOST; i--) {
    const reply = rest[i];
    if (!shown.includes(reply.hash) && !fids.includes(reply.fid)) fids.push(reply.fid);
  }
  return { run: run.map((reply) => reply.hash), shown, behind: { count, fids }, time };
}

/** Compression at the edge can weaken our tag. For a conditional GET the same
 * opaque tag still identifies the same page for this viewer. */
export function matchesTag(request: Request | undefined, tag: string): boolean {
  const sent = request?.headers.get("if-none-match");
  return sent === tag || sent === `W/${tag}`;
}

export const notModified = (tag: string) => new Response(null, { status: 304, headers: { etag: tag, "cache-control": "no-store" } });

/** GET /posts/{hash}. */
/**
 * Replies come this many to a page, newest page first, oldest first within it, so an app that reads
 * one page shows the latest replies, as people expect. `next` goes back to older ones.
 */
const REPLIES_PAGE = 200;
const recentThreads = new RecentThreads();

export function resetRecentThreadsForTests() {
  recentThreads.clear();
}

export async function thread(context: Context, viewer: Viewer, hash: string, request: Request) {
  const cursorText = new URL(request.url).searchParams.get("cursor");
  const cursor = readCursor(cursorText);
  const tag = await versionTag(context, viewer.fid, `thread/${hash}/${cursorText ?? ""}`);
  if (matchesTag(request, tag)) return notModified(tag);
  return cachedRead(context, tag, async () => {
    // A post comes with its whole conversation, replies to replies too; a reply with the replies to it.
    // Not those by someone the viewer muted, or anything under one.
    const repliesTo = (under: string, gone: string[]) => {
      const params: unknown[] = [hash, ...(gone.length > 0 ? [JSON.stringify(gone)] : [])];
      const at = params.length + 2;
      return postsStatement(
        context,
        viewer,
        `WHERE ${under} AND ${NOT_MUTED} ${NOT_GONE(gone, 3)} ${cursor ? `AND (p.time < ?${at} OR (p.time = ?${at} AND p.hash < ?${at + 1}))` : ""}
          ORDER BY p.time DESC, p.hash DESC LIMIT ${REPLIES_PAGE + 1}`,
        [...params, ...(cursor ? [cursor.time, cursor.hash] : [])],
      );
    };
    // The post, and in the same round trip what its replies need if it's a conversation's post, as nearly
    // every post opened is: the replies themselves when the viewer leaves nothing out, else what they
    // leave out under it. A reply opened, whose conversation is another's, reads its own after.
    const guessed = goneStatement(context, viewer, [hash]);
    const [found, alongside] = await context.db.batch([postsStatement(context, viewer, "WHERE p.hash = ?2", [hash]), guessed ?? repliesTo("p.root = ?2", [])]);
    const [row] = found!.results as PostRow[];
    // A story has no page of its own: it's read with GET /stories, and only while it's live.
    if (!row || row.story) throw notFound("That post isn't here.");
    const under = row.parent === null ? "p.root = ?2" : "p.parent = ?2";
    const conversation = row.root ?? row.hash;
    let replies: PostRow[];
    if (!guessed && row.parent === null) {
      replies = alongside!.results as PostRow[];
    } else {
      const gone = guessed && conversation === hash
        ? goneHashes(alongside!.results as { hash: string }[])
        : await goneUnderMuted(context, viewer, [conversation]);
      replies = (await repliesTo(under, gone).all<PostRow>()).results;
    }
    const page = replies.slice(0, REPLIES_PAGE);
    const next = replies.length > REPLIES_PAGE ? cursorFor(page.at(-1)!) : null;
    const [post, ...rest] = await postsJSON(context, viewer, [row, ...page.reverse()]);
    return { post, replies: rest, next };
  }, recentThreads);
}

/**
 * An answer built once per version and kept in Cloudflare's cache under its tag, so a device that
 * polls without If-None-Match also costs a row while nothing has changed. The tag names the viewer,
 * and nothing serves the cache's addresses, so no one gets another member's answer.
 */
export async function cachedRead(context: Context, tag: string, build: () => Promise<unknown>, recent?: RecentThreads): Promise<Response> {
  const cache = typeof caches === "undefined" ? undefined : caches.default;
  const url = `${networkOrigin(context.host)}/__answers/${tag.replaceAll('"', "")}`;
  const headers = { "content-type": "application/json", "cache-control": "no-store", "x-content-type-options": "nosniff", etag: tag };
  const hit = recent?.get(url, context.now);
  if (hit) return new Response(hit, { headers });
  const key = new Request(url);
  const kept = await cache?.match(key);
  if (kept) return new Response(kept.body, { headers });
  const text = JSON.stringify(await build());
  const body = recent ? recent.encode(url, text, context.now) : text;
  if (cache) context.waitUntil(cache.put(key, new Response(body, { headers: { "content-type": "application/json", "cache-control": "max-age=3600" } })));
  return new Response(body, { headers });
}

type ActivityRow = { kind: "reply" | "mention" | "like" | "quote" | "storyReply"; hash: string; time: number; quoted?: string };

/** A like by someone other than the viewer, `?1`, and not by someone they muted. */
const LIKED_BY_OTHERS = (like: string) => `${like}.fid != ?1 AND ${like}.fid NOT IN (SELECT muted FROM mutes WHERE fid = ?1)`;

/** How many of a post's newest likers a like item names. */
const LIKERS = 3;

/**
 * Who liked each of `hashes`, newest first, sorted here rather than by D1, which counts a sort's rows
 * as read. When the viewer has muted nobody, only the newest LIKERS per post are fetched and total
 * non-self likes come from `post.likes - post.liked`.
 */
async function likersOf(context: Context, viewer: Viewer, hashes: string[], hasMutes: boolean) {
  const likers = new Map<string, number[]>();
  if (hashes.length === 0) return likers;
  const likeRows = hasMutes
    ? await context.db
      .prepare(`SELECT l.post, l.fid, l.time FROM likes l WHERE l.post IN (SELECT value FROM json_each(?2)) AND ${LIKED_BY_OTHERS("l")}`)
      .bind(viewer.fid, JSON.stringify(hashes))
      .all<{ post: string; fid: number; time: number }>()
    : await context.db
      .prepare(`SELECT j.value AS post, l.fid, l.time FROM json_each(?2) j
        JOIN likes l ON l.rowid IN (
          SELECT l2.rowid FROM likes l2 INDEXED BY likes_by_post_and_time
          WHERE l2.post = j.value AND l2.fid != ?1
          ORDER BY l2.time DESC, l2.fid DESC LIMIT ${LIKERS}
        )`)
      .bind(viewer.fid, JSON.stringify(hashes))
      .all<{ post: string; fid: number; time: number }>();
  for (const row of likeRows.results.sort((a, b) => b.time - a.time || b.fid - a.fid)) {
    const fids = likers.get(row.post);
    if (fids) fids.push(row.fid);
    else likers.set(row.post, [row.fid]);
  }
  return likers;
}

/**
 * GET /activity: replies to your posts and mentions of you, newest first. With `likes=1`, likes on your
 * posts too, one item a post, placed by its newest like, without your own likes or those of people you
 * muted. With `quotes=1`, posts and replies that quote yours, each with your post it quotes. An app asks
 * for each once it can show them; one that doesn't ask gets replies and mentions, as before. With
 * `joins=1`, who joined in the stretch the page covers (`joinsFor`), beside the items.
 */
export async function activity(context: Context, viewer: Viewer, request: Request) {
  const parameters = new URL(request.url).searchParams;
  const cursorText = parameters.get("cursor");
  const cursor = readCursor(cursorText);
  const likes = parameters.get("likes") === "1";
  const quotes = parameters.get("quotes") === "1";
  // Likes on stories come only to an app that asks with `stories=1`, on a network that has them. Elsewhere
  // they're left out, which matters once the admin turns stories off with some still live.
  // Asked only when the app asks for either, so other reads look nothing up (index.ts, asksStories).
  const stories = (parameters.get("stories") === "1" || parameters.get("storyreplies") === "1") && (await storiesOn(context));
  const storyLikes = stories && parameters.get("stories") === "1";
  // Replies to your stories, as their own kind, only to an app that asks with `storyreplies=1`.
  const storyReplies = stories && parameters.get("storyreplies") === "1";
  // The browsers the member's devices signed in lately, with the first page, for an app that asks.
  const withBrowsers = parameters.get("browsers") === "1" && cursorText === null;
  const withJoins = parameters.get("joins") === "1";
  const what = `activity${likes ? "+likes" : ""}${quotes ? "+quotes" : ""}${storyLikes ? "+stories" : ""}${storyReplies ? "+storyreplies" : ""}${withBrowsers ? "+browsers" : ""}${withJoins ? "+joins" : ""}/${cursorText ?? ""}`;
  const options = { scope: "activity", browsers: withBrowsers } as const;
  // The first page says how far the member has read Activity on any device (PUT /me/seen), read in the
  // same round trip as the tag, which moves with it.
  let activitySeen: number | undefined;
  const snapshot = context.sessionVersion;
  if (cursorText === null && snapshot?.scope === "activity" && snapshot.fid === viewer.fid) activitySeen = snapshot.seen;
  const { tag, mutes } = cursorText === null && activitySeen === undefined
    ? await versionTagWith<{ activity_seen: number }>(context, viewer.fid,
      context.db.prepare("SELECT activity_seen FROM members WHERE fid = ?").bind(viewer.fid),
      (row) => `${what}/seen=${(activitySeen = row?.activity_seen ?? 0)}`, options)
    : await versionTagInfo(context, viewer.fid, activitySeen === undefined ? what : `${what}/seen=${activitySeen}`, options);
  if (matchesTag(request, tag)) return notModified(tag);
  return cachedRead(context, tag, async () => {
    const hasMutes = mutes !== "";
    // Replies to you and mentions of you, each read newest first by its own index and stopped at a page,
    // then merged in the order a single list would have. The lists go to D1 in one batch, one round trip.
    const params = [viewer.fid, ...(cursor ? [cursor.time, cursor.hash] : [])];
    const lists = [
      context.db.prepare(`SELECT 'reply' AS kind, hash, time FROM posts WHERE parent_fid = ?1 AND fid != ?1 AND deleted IS NULL
          AND fid NOT IN (SELECT muted FROM mutes WHERE fid = ?1) ${cursor ? "AND (time < ?2 OR (time = ?2 AND hash < ?3))" : ""}
        ORDER BY time DESC, hash DESC LIMIT ${PAGE + 1}`),
      context.db.prepare(`SELECT 'mention' AS kind, post AS hash, time FROM mentions WHERE fid = ?1
          AND author NOT IN (SELECT muted FROM mutes WHERE fid = ?1) ${cursor ? "AND (time < ?2 OR (time = ?2 AND post < ?3))" : ""}
        ORDER BY time DESC, post DESC LIMIT ${PAGE + 1}`),
      // Likes on your posts: when you've muted nobody, read liked posts straight from posts_by_fid_last_like;
      // when you have mutes, read likes so muted likers' timestamps are excluded.
      ...(likes
        ? [hasMutes
            ? context.db.prepare(`SELECT 'like' AS kind, l.post AS hash, l.time FROM likes l WHERE l.post_fid = ?1 AND ${LIKED_BY_OTHERS("l")}
                ${!storyLikes ? "AND NOT EXISTS (SELECT 1 FROM posts s WHERE s.hash = l.post AND s.story = 1)" : ""}
                AND (l.time, l.fid) = (SELECT n.time, n.fid FROM likes n WHERE n.post = l.post AND ${LIKED_BY_OTHERS("n")}
                  ORDER BY n.time DESC, n.fid DESC LIMIT 1)
                ${cursor ? "AND (l.time < ?2 OR (l.time = ?2 AND l.post < ?3))" : ""}
              ORDER BY l.time DESC, l.post DESC LIMIT ${PAGE + 1}`)
            : context.db.prepare(`SELECT 'like' AS kind, p.hash AS hash, p.last_like_time AS time
                FROM posts p INDEXED BY posts_by_fid_last_like
                WHERE p.fid = ?1 AND p.last_like_time IS NOT NULL AND p.deleted IS NULL
                  ${!storyLikes ? "AND p.story = 0" : ""}
                  ${cursor ? "AND (p.last_like_time < ?2 OR (p.last_like_time = ?2 AND p.hash < ?3))" : ""}
                ORDER BY p.last_like_time DESC, p.hash DESC LIMIT ${PAGE + 1}`)]
        : []),
      // Posts and replies quoting yours, by their own index. Quoting yourself never counts (messages.ts).
      ...(quotes
        ? [context.db.prepare(`SELECT 'quote' AS kind, post AS hash, time, quoted FROM quotes WHERE quoted_fid = ?1
            AND author NOT IN (SELECT muted FROM mutes WHERE fid = ?1) ${cursor ? "AND (time < ?2 OR (time = ?2 AND post < ?3))" : ""}
          ORDER BY time DESC, post DESC LIMIT ${PAGE + 1}`)]
        : []),
      // Replies to your stories, by posts_story_replies. They stay once the story goes, without it.
      ...(storyReplies
        ? [context.db.prepare(`SELECT 'storyReply' AS kind, hash, time, story_reply AS quoted FROM posts INDEXED BY posts_story_replies
            WHERE story_reply_fid = ?1 AND deleted IS NULL AND fid != ?1
            AND fid NOT IN (SELECT muted FROM mutes WHERE fid = ?1) ${cursor ? "AND (time < ?2 OR (time = ?2 AND hash < ?3))" : ""}
          ORDER BY time DESC, hash DESC LIMIT ${PAGE + 1}`)]
        : []),
    ];
    const read = await context.db.batch<ActivityRow>(lists.map((list) => list.bind(...params)));
    const newest = (a: ActivityRow, b: ActivityRow) =>
      b.time - a.time || (b.hash > a.hash ? 1 : b.hash < a.hash ? -1 : 0) || (b.kind > a.kind ? 1 : b.kind < a.kind ? -1 : 0);
    const items = { results: read.flatMap((list) => list.results).sort(newest).slice(0, PAGE + 1) };
    const page = items.results.slice(0, PAGE);
    // A reply that also mentions or quotes you shows once, as a reply, and a post that quotes and mentions
    // you, as a quote. A liked post is always yours, so it's never one of those.
    const seen = new Set<string>();
    const unique = page.filter((item) => !seen.has(item.hash) && seen.add(item.hash));
    const hashes = unique.map((item) => item.hash);
    const rows = hashes.length
      ? await selectPosts(context, viewer, `WHERE ${HASH_IN_LIST}`, [JSON.stringify(hashes)])
      : [];
    // A reply comes with the post it answers, so an app can quote it, and a quote with your post it
    // quotes: its pictures, for a thumbnail, and none of its other embeds.
    const quotedOf = new Map(unique.flatMap((item) => ((item.kind === "quote" || item.kind === "storyReply") && item.quoted ? [[item.hash, item.quoted] as const] : [])));
    const parentHashes = [...new Set([...rows.flatMap((row) => (row.parent ? [row.parent] : [])), ...quotedOf.values()])];
    const likedHashes = unique.flatMap((item) => (item.kind === "like" ? [item.hash] : []));
    // The posts, the posts above them, the likers, and who joined, and browsers beside the
    // items need nothing from each other, so they're read at once.
    const [posts, [parentRows, parentPosts], likers, joins, browserNotes, names] = await Promise.all([
      postsJSON(context, viewer, rows, { noPolls: true }),
      (async () => {
        // A story only while it's live: a reply to one keeps its place without it once it ends.
        const above = parentHashes.length
          ? (await selectPosts(context, viewer, `WHERE ${HASH_IN_LIST}`, [JSON.stringify(parentHashes)]))
            .filter((row) => !row.story || (row.deleted === null && row.time > context.now - STORY_SECONDS))
          : [];
        return [above, await postsJSON(context, viewer, above, { nested: true, pictures: true })] as const;
      })(),
      likersOf(context, viewer, likedHashes, hasMutes),
      withJoins ? joinsFor(context, viewer, cursor?.time ?? null, items.results.length > PAGE ? page.at(-1)!.time : null) : undefined,
      withBrowsers ? browsers(context, viewer) : undefined,
      likedHashes.length ? usernames(context) : new Map<number, string>(),
    ]);
    const byHash = new Map(rows.map((row, index) => [row.hash, posts[index]]));
    const parents = new Map(parentRows.map((row, index) => [row.hash, parentPosts[index]]));
    const parentOf = new Map(rows.map((row) => {
      const above = quotedOf.get(row.hash) ?? row.parent;
      return [row.hash, above ? (parents.get(above) ?? null) : null];
    }));
    return {
      items: unique.flatMap((item): Record<string, unknown>[] => {
        const post = byHash.get(item.hash);
        if (!post) return [];
        const parent = parentOf.get(item.hash) ?? null;
        if (item.kind !== "like") return [{ kind: item.kind, post, parent }];
        // Deleted, or every like taken back, since the page was read.
        const fids = likers.get(item.hash) ?? [];
        if (post.deleted || fids.length === 0) return [];
        // The receipt for a post that said @feedback comes from FEEDBACK_FID, which no member is, named feedback.
        const people = fids.slice(0, LIKERS).map((fid) => ({ fid, username: displayUsername(fid, names.get(fid) ?? null) }));
        const count = hasMutes ? fids.length : Math.max(fids.length, post.likes - (post.liked ? 1 : 0));
        return [{ kind: item.kind, post, parent, likers: people, count, time: item.time }];
      }),
      next: items.results.length > PAGE ? cursorFor(page.at(-1)!) : null,
      ...(withJoins ? { joins } : {}),
      ...(withBrowsers ? { browsers: browserNotes } : {}),
      ...(activitySeen === undefined ? {} : { seen: activitySeen }),
    };
  });
}

/** How long a browser's sign-in stays in Activity: as long as the session it made could last. */
const BROWSER_NOTE_SECONDS = 30 * 24 * 60 * 60;

/**
 * The member's keys that were approved with a name, which is what a browser's are, newest first: the
 * line "Chrome on Mac signed in" on every device. One that was signed out since stays, with when, so
 * a browser can't sign in, read, and leave no trace. The asking browser's own key is among them.
 */
async function browsers(context: Context, viewer: Viewer): Promise<BrowserNote[]> {
  const { results } = await context.db
    .prepare(`SELECT key, label, added, revoked FROM network_keys
      WHERE fid = ?1 AND label IS NOT NULL AND added > ?2 ORDER BY added DESC, key LIMIT 10`)
    .bind(viewer.fid, context.now - BROWSER_NOTE_SECONDS)
    .all<{ key: string; label: string; added: number; revoked: number | null }>();
  return results.map((row) => ({ key: row.key, label: row.label, added: row.added, ended: row.revoked }));
}
