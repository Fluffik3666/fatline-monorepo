import type { Context, Viewer } from "./env.ts";
import { peopleLimit, personCursorFor, readPersonCursor } from "./cursor.ts";
import { json, notFound } from "./http.ts";
import { mediaLinks } from "./media.ts";
import { buildFaces, FACE_COLUMNS, faceOf } from "./stories.ts";
import type { FaceColumns } from "./stories.ts";

/**
 * GET /posts/{hash}/votes: everyone who voted in a poll and for which option, newest vote first, a page at
 * a time (`limit`, up to 100), without anyone the viewer muted. Votes are public, so any member may ask about
 * any poll they can read. Not cached, as the likers are not: it's read when a member opens the list.
 */
export async function voters(context: Context, viewer: Viewer, hash: string, request: Request) {
  const parameters = new URL(request.url).searchParams;
  const cursor = readPersonCursor(parameters.get("cursor"));
  const size = peopleLimit(parameters.get("limit"));
  const db = context.db;
  // The post, and a page of its voters with their faces, in one round trip.
  const [[postResult, votesResult], links] = await Promise.all([
    db.batch([
      db.prepare("SELECT poll, deleted FROM posts WHERE hash = ?").bind(hash),
      // Newest first straight off the index, so D1 sorts nothing and reads one page.
      db.prepare(`SELECT v.fid, v.choice, v.time, ${FACE_COLUMNS} FROM votes v INDEXED BY votes_by_post_and_time LEFT JOIN members m ON m.fid = v.fid
        WHERE v.post = ?2 AND v.fid NOT IN (SELECT muted FROM mutes WHERE fid = ?1)
        ${cursor ? "AND (v.time < ?3 OR (v.time = ?3 AND v.fid < ?4))" : ""}
        ORDER BY v.time DESC, v.fid DESC LIMIT ${size + 1}`)
        .bind(viewer.fid, hash, ...(cursor ? [cursor.time, cursor.fid] : [])),
    ]),
    mediaLinks(context),
  ]);
  const post = (postResult!.results as { poll: string | null; deleted: number | null }[])[0];
  if (!post || post.poll === null || post.deleted !== null) throw notFound("That post isn't here.");
  const results = votesResult!.results as ({ fid: number; choice: number; time: number } & FaceColumns)[];
  const page = results.slice(0, size);
  const named = buildFaces(page.flatMap((row) => faceOf(row.fid, row)), links);
  // Someone who left has no member row, and no name to show.
  const people = page.flatMap((row) => {
    const face = named.get(row.fid);
    return face ? [{ fid: row.fid, username: face.username, avatar: face.avatar, option: row.choice, time: row.time }] : [];
  });
  return json({ voters: people, next: results.length > size ? personCursorFor(page.at(-1)!) : null });
}
