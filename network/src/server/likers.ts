import type { Context, Viewer } from "./env.ts";
import { peopleLimit, personCursorFor, readPersonCursor } from "./cursor.ts";
import { json, notFound } from "./http.ts";
import { FEEDBACK_FID, FEEDBACK_NAME } from "./identity.ts";
import { mediaLinks } from "./media.ts";
import { buildFaces, FACE_COLUMNS, faceOf } from "./stories.ts";
import type { FaceColumns } from "./stories.ts";

/**
 * GET /posts/{hash}/likes: everyone who liked a post, newest first, a page at a time (`limit`, up to 100),
 * without anyone the viewer muted. Any member may ask about any post they can read, since its count
 * already shows. A story's likers stay its author's, in its views. Not cached: it's read when a
 * member opens the list, and a cached copy would have to clear on every like and unlike.
 */
export async function likers(context: Context, viewer: Viewer, hash: string, request: Request) {
  const parameters = new URL(request.url).searchParams;
  const cursor = readPersonCursor(parameters.get("cursor"));
  // An opened post's "Liked by helen, mika, and 4 others" asks for 3.
  const size = peopleLimit(parameters.get("limit"));
  const db = context.db;
  // The post, and a page of its likers with their faces, in one round trip.
  const [[postResult, likesResult], links] = await Promise.all([
    db.batch([
      db.prepare("SELECT fid, story, deleted FROM posts WHERE hash = ?").bind(hash),
      // Newest first straight off the index, so D1 sorts nothing and reads one page.
      db.prepare(`SELECT l.fid, l.time, l.reaction, ${FACE_COLUMNS} FROM likes l INDEXED BY likes_by_post_and_time LEFT JOIN members m ON m.fid = l.fid
        WHERE l.post = ?2 AND l.fid NOT IN (SELECT muted FROM mutes WHERE fid = ?1)
        ${cursor ? "AND (l.time < ?3 OR (l.time = ?3 AND l.fid < ?4))" : ""}
        ORDER BY l.time DESC, l.fid DESC LIMIT ${size + 1}`)
        .bind(viewer.fid, hash, ...(cursor ? [cursor.time, cursor.fid] : [])),
    ]),
    mediaLinks(context),
  ]);
  const post = (postResult!.results as { fid: number; story: number; deleted: number | null }[])[0];
  if (!post || post.story || post.deleted !== null) throw notFound("That post isn't here.");
  const results = likesResult!.results as ({ fid: number; time: number; reaction: number } & FaceColumns)[];
  const page = results.slice(0, size);
  const named = buildFaces(page.flatMap((row) => faceOf(row.fid, row)), links);
  // Someone who left has no member row, and no name to show. Feedback, which likes every post saved as
  // feedback, has none either, and is named as Activity names it.
  const people = page.flatMap((row) => {
    if (row.fid === FEEDBACK_FID) return [{ fid: row.fid, username: FEEDBACK_NAME, avatar: null, time: row.time }];
    const face = named.get(row.fid);
    return face ? [{ fid: row.fid, username: face.username, avatar: face.avatar, time: row.time, ...(row.reaction === 1 ? {} : { reaction: row.reaction }) }] : [];
  });
  return json({ likers: people, next: results.length > size ? personCursorFor(page.at(-1)!) : null });
}
