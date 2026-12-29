import assert from "node:assert/strict";
import { DatabaseSync } from "node:sqlite";
import { beforeEach, describe, test } from "node:test";
import { MIGRATIONS, SCHEMA } from "../src/server/migrations.ts";

/**
 * The triggers that keep what uses what, move the feed version, and fill in what a row leaves out, on
 * the real schema in SQLite.
 */

let db: DatabaseSync;
const run = (sql: string, ...values: (string | number | null)[]) => db.prepare(sql).run(...values);
const one = <T>(sql: string, ...values: (string | number | null)[]) => db.prepare(sql).get(...values) as T;
const uses = (id: string) => ({ ...one<{ uses: number; attached: number }>("SELECT uses, attached FROM media WHERE id = ?", id) });
const version = () => Number(one<{ value: string } | undefined>("SELECT value FROM settings WHERE key = 'version'")?.value ?? 0);
/** What versionTag does before it reads the version. */
const read = () => run("UPDATE settings SET value = CAST(value AS INTEGER) + 1 WHERE key = 'version' AND CAST(value AS INTEGER) % 2 = 1");

const image = (id: string, created = 1000) => run("INSERT INTO media (id, fid, kind, type, width, height, bytes, created) VALUES (?, 7, 'upload', 'image/png', 1, 1, 1, ?)", id, created);
const post = (hash: string, embeds: unknown[], parent: string | null = null) =>
  run("INSERT INTO posts (hash, fid, time, parent, text, mentions, embeds, received) VALUES (?, 7, 1000, ?, '', '[]', ?, 1000)", hash, parent, JSON.stringify(embeds));
const link = (url: string) => ({ kind: "link", url });
const picture = (id: string) => ({ kind: "image", id, url: `https://n.example/m/${id}` });

beforeEach(() => {
  db = new DatabaseSync(":memory:");
  for (const sql of [...SCHEMA, ...MIGRATIONS.flat()]) db.exec(sql);
  run("INSERT INTO members (fid, custody, joined, checked) VALUES (7, '0x', 1000, 1000)");
});

describe("what uses what", () => {
  test("a post's images and links follow it in, through a placeholder, and out", () => {
    image("a");
    post("p1", [picture("a"), link("https://x.example/")]);
    assert.deepEqual(uses("a"), { uses: 1, attached: 1 });
    assert.equal(one<{ n: number }>("SELECT COUNT(*) AS n FROM post_links WHERE post = 'p1'").n, 1);

    post("r1", [], "p1");
    run("UPDATE posts SET deleted = 1, embeds = '[]' WHERE hash = 'p1'");
    assert.deepEqual(uses("a"), { uses: 0, attached: 1 }, "a placeholder keeps nothing");
    assert.equal(one<{ n: number }>("SELECT COUNT(*) AS n FROM post_links").n, 0);
  });

  test("profile pictures count while a member points to them", () => {
    image("me");
    image("fc");
    run("UPDATE members SET avatar_media = 'me', farcaster_media = 'fc' WHERE fid = 7");
    assert.equal(uses("me").uses + uses("fc").uses, 2);
    run("UPDATE members SET avatar_media = NULL, checked = 2000 WHERE fid = 7");
    assert.equal(uses("me").uses, 0);
    run("DELETE FROM members WHERE fid = 7");
    assert.equal(uses("fc").uses, 0);
  });

  test("a link's preview picture counts once for each post that shows it", () => {
    for (const id of ["shot", "other"]) image(id);
    for (const hash of ["p1", "p2"]) post(hash, [link("https://x.example/")]);
    run("UPDATE post_links SET title = 'X', image = 'shot'");
    assert.deepEqual(uses("shot"), { uses: 2, attached: 1 });
    run("UPDATE post_links SET image = 'other' WHERE post = 'p2'");
    assert.deepEqual([uses("shot").uses, uses("other").uses], [1, 1], "a new picture takes the old one's place");
    run("DELETE FROM posts WHERE hash = 'p1'");
    assert.deepEqual(uses("shot"), { uses: 0, attached: 1 }, "and the last post lets it go");
  });

  test("the cleanup reads only unused images: used ones at once, never-used ones after a day", () => {
    image("used", 5000);
    image("fresh", 5000);
    image("stale", 1000);
    image("kept", 1000);
    post("p1", [picture("used"), picture("kept")]);
    run("DELETE FROM post_media WHERE media = 'used'");
    const due = db.prepare(`SELECT id FROM media WHERE uses = 0 AND attached = 1
      UNION SELECT id FROM media WHERE uses = 0 AND attached = 0 AND created < ?1
      UNION SELECT id FROM media WHERE fid = ?2 AND uses = 0 LIMIT 200`).all(2000, null) as { id: string }[];
    assert.deepEqual(due.map((row) => row.id).sort(), ["stale", "used"]);
  });
});

describe("the feed version", () => {
  test("moves with a change after a read, once however many rows change", () => {
    read();
    const start = version();
    for (let index = 0; index < 50; index++) post(`p${index}`, []);
    assert.equal(version(), start + 1, "fifty posts before anyone reads move it once");
    read();
    const seen = version();
    assert.notEqual(seen, start);
    run("DELETE FROM posts");
    assert.equal(version(), seen + 1);
    read();
    assert.notEqual(version(), seen);
  });

  test("likes and replies move it through their post, and previews and names on their own", () => {
    post("p1", [link("https://x.example/")]);
    const moves = (change: () => void) => {
      read();
      const before = version();
      change();
      return version() !== before;
    };
    assert.ok(moves(() => run("INSERT INTO likes (post, fid, time, message) VALUES ('p1', 7, 1000, '')")));
    assert.ok(moves(() => run("DELETE FROM likes WHERE post = 'p1' AND fid = 7")), "and so does taking a like back");
    assert.ok(moves(() => post("r1", [], "p1")));
    assert.ok(moves(() => run("UPDATE post_links SET title = 'X' WHERE post = 'p1'")), "a preview its author's app sent");
    assert.ok(moves(() => run("UPDATE members SET username = 'new' WHERE fid = 7")));
    assert.ok(!moves(() => run("UPDATE members SET username = 'new', checked = 3000 WHERE fid = 7")), "the hourly check, with nothing new");
    assert.ok(!moves(() => run("INSERT INTO mutes (fid, muted) VALUES (7, 8)")), "mutes are in the viewer's own tag");
  });
});

describe("a reply's root and a post's active time", () => {
  test("come from triggers for rows written without them", () => {
    const at = (hash: string, parent: string | null, time: number) =>
      run("INSERT INTO posts (hash, fid, time, parent, text, mentions, embeds, received) VALUES (?, 7, ?, ?, '', '[]', '[]', ?)", hash, time, parent, time);
    const row = (hash: string) => ({ ...one<{ root: string | null; active: number | null }>("SELECT root, active FROM posts WHERE hash = ?", hash) });
    at("p1", null, 1000);
    assert.deepEqual(row("p1"), { root: null, active: 1000 }, "a new post starts at its own time");
    at("r1", "p1", 1010);
    assert.deepEqual([row("r1"), row("p1").active], [{ root: "p1", active: null }, 1010]);
    at("r2", "r1", 1020);
    assert.deepEqual([row("r2"), row("p1").active], [{ root: "p1", active: null }, 1020], "a reply to a reply");
    run("DELETE FROM posts WHERE hash = 'r2'");
    assert.equal(row("p1").active, 1010, "a deleted reply stops counting");
  });
});

describe("a like's post author", () => {
  test("comes from its post when the like is written without it", () => {
    post("p1", []);
    const author = (fid: number) => one<{ post_fid: number | null }>("SELECT post_fid FROM likes WHERE post = 'p1' AND fid = ?", fid).post_fid;
    run("INSERT INTO likes (post, fid, time, message) VALUES ('p1', 9, 1000, '')");
    assert.equal(author(9), 7, "a like written without it");
    run("INSERT INTO likes (post, fid, time, message, post_fid) VALUES ('p1', 10, 1000, '', 7)");
    assert.equal(author(10), 7, "a like written with it");
  });
});
