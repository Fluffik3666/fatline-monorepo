import { joinMentions } from "../protocol/text.ts";
import { postLinkHosts } from "./env.ts";
import type { Context } from "./env.ts";
import { displayUsername, FEEDBACK_FID, FEEDBACK_NAME } from "./identity.ts";
import { ownPostHash } from "./links.ts";
import type { StoredEmbed } from "./messages.ts";
import { settings, usernames } from "./store.ts";

/**
 * Feedback (docs/NETWORK.md, Feedback). With the admin's setting on, a post or reply whose text says
 * @feedback is copied for the admin: it, every post above it, the posts they quote or link to, and their pictures.
 * FEEDBACK_FID likes it, as the receipt. The copy outlives the post: retention, its author deleting
 * it, or their leaving take the post and the like, not the copy. No page or app lists the copies: an agent
 * with the Cloudflare account reads `feedback` and marks each `done` (client/feedback.ts). The
 * posts above it and those it quotes are other members', so when one of them goes, it goes from the
 * copy too, with its pictures (migrations.ts, feedback_posts).
 *
 * The admin answers with an ordinary signed reply from an app. Under a post that started with @feedback,
 * it's in the author's feed and the admin's, like the post (posts.ts, to_feedback).
 */

/** The FID the receipt's like comes from, and its name (identity.ts). */
export { FEEDBACK_FID, FEEDBACK_NAME };

/**
 * @feedback as plain text, starting the post: a post written to send feedback, not one that mentions it on the
 * way. It isn't a member, so an app leaves it in the text. A member who happened to be named feedback would be
 * a real mention, which takes the name out of the text, so it can't match.
 */
const FEEDBACK_TEXT = /^\s*@feedback(?![A-Za-z0-9_-])/i;
/** Copies a day per member. Past that, a post with @feedback is an ordinary post: no copy, no like. */
export const DAILY_SAVES = 20;
/** The most posts above one that are copied with it, from its parent up. */
const MOST_ABOVE = 20;
const DAY = 24 * 60 * 60;

export const saysFeedback = (text: string) => FEEDBACK_TEXT.test(text);

/** One post in a copy, as it read when saved. `depth` is 0 for the post, 1 for its parent and up, -1 for a quoted post. */
export interface SavedPost {
  hash: string;
  fid: number;
  username: string;
  time: number;
  text: string;
  depth: number;
  pictures: string[];
  links: string[];
  /** A placeholder: deleted, with replies still under it. */
  gone: boolean;
}

interface Row {
  hash: string;
  fid: number;
  time: number;
  text: string;
  mentions: string;
  embeds: string;
  deleted: number | null;
  depth: number;
}

/**
 * Copies a post that says @feedback, when the setting is on and its author hasn't used the day's
 * copies, and likes it as FEEDBACK_FID. Answers whether it saved one. Called once the post is in.
 */
export async function saveFeedback(context: Context, post: { hash: string; fid: number }): Promise<boolean> {
  if (!(await settings(context)).feedback) return false;
  const db = context.db;
  const today = await db.prepare("SELECT COUNT(*) AS n FROM feedback WHERE fid = ? AND saved > ?").bind(post.fid, context.now - DAY)
    .first<{ n: number }>();
  if ((today?.n ?? 0) >= DAILY_SAVES) return false;

  // The post and each one above it, in one read.
  const chain = await db
    .prepare(`WITH RECURSIVE chain (hash, depth) AS (
        SELECT ?1, 0
        UNION ALL SELECT p.parent, c.depth + 1 FROM chain c JOIN posts p ON p.hash = c.hash WHERE p.parent IS NOT NULL AND c.depth < ${MOST_ABOVE})
      SELECT p.hash, p.fid, p.time, p.text, p.mentions, p.embeds, p.deleted, c.depth FROM chain c JOIN posts p ON p.hash = c.hash ORDER BY c.depth`)
    .bind(post.hash)
    .all<Row>();
  const rows = chain.results;
  if (rows[0]?.hash !== post.hash || rows[0].deleted !== null) return false;
  const embedsOf = (row: Row) => (row.deleted === null ? (JSON.parse(row.embeds) as StoredEmbed[]) : []);
  const inChain = new Set(rows.map((row) => row.hash));
  // Quoted posts, and posts here that a link points to, which apps show as quotes.
  const quotedOf = (embed: StoredEmbed) =>
    embed.kind === "post" ? [embed.hash] : embed.kind === "link" ? [ownPostHash(embed.url, postLinkHosts(context))].filter((hash) => hash !== null) : [];
  const quotedHashes = [...new Set(rows.flatMap((row) => embedsOf(row).flatMap(quotedOf)))].filter((hash) => !inChain.has(hash));
  if (quotedHashes.length) {
    const quoted = await db
      .prepare(`SELECT hash, fid, time, text, mentions, embeds, deleted, -1 AS depth FROM posts
        WHERE hash IN (SELECT value FROM json_each(?)) AND deleted IS NULL ORDER BY time`)
      .bind(JSON.stringify(quotedHashes))
      .all<Row>();
    rows.push(...quoted.results);
  }

  const names = await usernames(context);
  const name = (fid: number) => displayUsername(fid, names.get(fid) ?? null);
  const posts: SavedPost[] = rows.map((row) => {
    const mentions = JSON.parse(row.mentions) as { fid: number; position: number }[];
    const embeds = embedsOf(row);
    return {
      hash: row.hash,
      fid: row.fid,
      username: name(row.fid),
      time: row.time,
      text: row.deleted === null
        ? joinMentions({ text: row.text, fids: mentions.map((mention) => mention.fid), positions: mentions.map((mention) => mention.position) }, names)
        : "",
      depth: row.depth,
      pictures: embeds.flatMap((embed) => (embed.kind === "image" ? [embed.id] : [])),
      links: embeds.flatMap((embed) => (embed.kind === "link" ? [embed.url] : [])),
      gone: row.deleted !== null,
    };
  });
  const pictures = [...new Set(posts.flatMap((saved) => saved.pictures))];

  // The pictures count the copy as a use (migrations.ts), so the cleanup leaves them while it's kept.
  const written = await db.batch([
    db.prepare("INSERT INTO feedback (post, fid, time, saved, conversation) VALUES (?1, ?2, ?3, ?4, ?5) ON CONFLICT (post) DO NOTHING")
      .bind(post.hash, post.fid, rows[0].time, context.now, JSON.stringify(posts)),
    db.prepare(`INSERT OR IGNORE INTO feedback_media (feedback, media)
        SELECT ?1, id FROM media WHERE id IN (SELECT value FROM json_each(?2)) AND EXISTS (SELECT 1 FROM feedback WHERE post = ?1)`)
      .bind(post.hash, JSON.stringify(pictures)),
    // The receipt. It has no signed message: no member made it, and apps don't check likes.
    db.prepare(`INSERT INTO likes (post, fid, time, message, post_fid) SELECT ?1, ?2, ?3, '', ?4
        WHERE EXISTS (SELECT 1 FROM posts WHERE hash = ?1 AND deleted IS NULL) ON CONFLICT DO NOTHING`)
      .bind(post.hash, FEEDBACK_FID, context.now, post.fid),
  ]);
  return written[0]!.meta.changes > 0;
}
