/**
 * The database's tables, indexes and triggers. The Worker makes them on its first request (schema.ts),
 * so a deploy has no migration step. `SCHEMA` is what a new database starts with. To change it, add to
 * `MIGRATIONS`, below, which brings every database, new or not, up to date.
 *
 * A member's number is `fid` throughout, and times are Unix seconds. Triggers keep what can be worked
 * out from other rows (counts, what uses which picture, which reads have changed), so no write can forget to.
 */

const trigger = (name: string, when: string, ...body: string[]) => `CREATE TRIGGER ${name} ${when} BEGIN
      ${body.join(";\n      ")}; END`;

/**
 * Marks what the counter `key` in settings covers as changed, for the ETags of the reads that follow it
 * (store.ts, versionTag). It only goes from even to odd, and the next read moves it on to even, so a
 * thousand changes between two reads write it once.
 */
const moved = (key: string) => `INSERT INTO settings (key, value) VALUES ('${key}', '1')
  ON CONFLICT (key) DO UPDATE SET value = CAST(value AS INTEGER) + 1 WHERE CAST(value AS INTEGER) % 2 = 0`;

/** The same for `inbox`, which counts changes to feedback and errors. No read follows it now. */
const INBOX_MOVED = "UPDATE settings SET value = CAST(value AS INTEGER) + 1 WHERE key = 'inbox' AND CAST(value AS INTEGER) % 2 = 0";

/**
 * The same for the Activity of each member `which` names (`= x`, `IN (a, b)`, or `IN (SELECT …)`). Only a
 * member who has read Activity has a row in member_versions, so nobody else costs a write.
 */
const activityOf = (which: string) => `UPDATE member_versions SET activity = activity + 1 WHERE fid ${which} AND activity % 2 = 0`;

/**
 * The Activity of everyone it lists the post with hash `hash` for: its author, its parent's, whom it
 * mentions, and whose post it quotes. Separate statements, since one over a UNION reads its temporary
 * table too.
 */
const activityOfPost = (hash: string, fid: string, parentFid: string) => [
  activityOf(`IN (${fid}, ${parentFid})`),
  activityOf(`IN (SELECT fid FROM mentions WHERE post = ${hash})`),
  activityOf(`IN (SELECT quoted_fid FROM quotes WHERE post = ${hash})`),
];

/** Records that a member just did something the others can see, for the members list's order. */
const NOW_ACTIVE = [
  "UPDATE members SET active = NEW.time WHERE fid = NEW.fid AND (active IS NULL OR active < NEW.time)",
  moved("active"),
];

/** Counts one use more, or one fewer, of the picture `id`. `attached` stays 1 once anything has used it. */
const used = (id: string) => `UPDATE media SET uses = uses + 1, attached = 1 WHERE id = ${id}`;
const unused = (id: string) => `UPDATE media SET uses = uses - 1 WHERE id = ${id}`;

/** A member's name or picture changing, which feeds, Activity and stories all show. */
const NAME_OR_PICTURE_CHANGED = `AFTER UPDATE OF username, display_name, avatar_media, farcaster_media ON members
      WHEN OLD.username IS NOT NEW.username OR OLD.display_name IS NOT NEW.display_name
        OR OLD.avatar_media IS NOT NEW.avatar_media OR OLD.farcaster_media IS NOT NEW.farcaster_media`;

/** Lists a post's pictures and links from its embeds, and takes them off the lists. */
const LIST_EMBEDS = [
  `INSERT OR IGNORE INTO post_media (post, media) SELECT NEW.hash, json_extract(value, '$.id') FROM json_each(NEW.embeds) WHERE json_extract(value, '$.kind') = 'image'`,
  `INSERT OR IGNORE INTO post_links (post, url) SELECT NEW.hash, json_extract(value, '$.url') FROM json_each(NEW.embeds) WHERE json_extract(value, '$.kind') = 'link'`,
];
const UNLIST_EMBEDS = ["DELETE FROM post_media WHERE post = OLD.hash", "DELETE FROM post_links WHERE post = OLD.hash"];

/**
 * Takes a post that's going out of every feedback copy it's only the context of (depth isn't 0): its
 * text, its links, and its pictures, unless another post in the copy shows them.
 */
const LEAVE_FEEDBACK = [
  `DELETE FROM feedback_media WHERE rowid IN (
        SELECT m.rowid FROM feedback_posts c JOIN feedback f ON f.post = c.feedback, json_each(f.conversation) e, json_each(e.value, '$.pictures') p
          JOIN feedback_media m ON m.feedback = f.post AND m.media = p.value
        WHERE c.post = OLD.hash AND json_extract(e.value, '$.hash') = OLD.hash AND json_extract(e.value, '$.depth') != 0
          AND NOT EXISTS (SELECT 1 FROM json_each(f.conversation) o, json_each(o.value, '$.pictures') q
            WHERE q.value = p.value AND NOT (json_extract(o.value, '$.hash') = OLD.hash AND json_extract(o.value, '$.depth') != 0)))`,
  `UPDATE feedback SET conversation = (
        SELECT json_group_array(json(CASE WHEN json_extract(e.value, '$.hash') = OLD.hash AND json_extract(e.value, '$.depth') != 0
          THEN json_set(e.value, '$.text', '', '$.pictures', json('[]'), '$.links', json('[]'), '$.gone', json('true')) ELSE e.value END))
        FROM json_each(feedback.conversation) e)
      WHERE post IN (SELECT feedback FROM feedback_posts WHERE post = OLD.hash)`,
  "DELETE FROM feedback_posts WHERE post = OLD.hash",
];
const IN_FEEDBACK = "EXISTS (SELECT 1 FROM feedback_posts WHERE post = OLD.hash)";

/** What a new database starts with. */
export const SCHEMA: string[] = [
  // ---- The network ----

  // The admin's choices, the network's own keys and numbers, and the counters `moved` moves.
  // `joins_after` is the time from which feeds show who joined.
  "CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL)",
  "INSERT INTO settings (key, value) VALUES ('joins_after', '0'), ('inbox', '0'), ('profiles', '0')",

  // ---- Members ----

  // One row an account. `identity` is 'network' for every account opened here, and `custody` is empty:
  // both are for members from before networks kept their own accounts. `role` is what it was when they
  // joined; settings' `admin_fid` says who runs the network. `avatar_media` is the picture they uploaded,
  // and `farcaster_media` one copied in for an older member, shown when they have no other. `checked` isn't
  // used. `seen` is the time of the newest post they've had on screen, on any device, and `activity_seen`
  // the newest of Activity. `active` is when they last posted, liked, or spoke in the Lobby.
  `CREATE TABLE members (
      fid INTEGER PRIMARY KEY, identity TEXT NOT NULL DEFAULT 'farcaster', username TEXT,
      display_name TEXT NOT NULL DEFAULT '', bio TEXT NOT NULL DEFAULT '', avatar_media TEXT,
      role TEXT NOT NULL DEFAULT 'member', custody TEXT NOT NULL, joined INTEGER NOT NULL, checked INTEGER NOT NULL,
      farcaster_media TEXT, seen INTEGER NOT NULL DEFAULT 0, activity_seen INTEGER NOT NULL DEFAULT 0, active INTEGER)`,
  "CREATE INDEX members_by_joined ON members (joined)",
  // A username is one member's, whatever its case.
  "CREATE UNIQUE INDEX members_by_own_username ON members (username COLLATE NOCASE) WHERE identity = 'network'",
  "CREATE INDEX members_by_username ON members (username COLLATE NOCASE)",
  trigger("members_pictures_added", "AFTER INSERT ON members", used("NEW.avatar_media"), used("NEW.farcaster_media")),
  trigger("members_pictures_removed", "AFTER DELETE ON members", unused("OLD.avatar_media"), unused("OLD.farcaster_media")),
  trigger("members_avatar_changed", "AFTER UPDATE OF avatar_media ON members WHEN OLD.avatar_media IS NOT NEW.avatar_media",
    unused("OLD.avatar_media"), used("NEW.avatar_media")),
  trigger("members_farcaster_media_changed", "AFTER UPDATE OF farcaster_media ON members WHEN OLD.farcaster_media IS NOT NEW.farcaster_media",
    unused("OLD.farcaster_media"), used("NEW.farcaster_media")),
  // `version` is what feeds and threads follow, `people` what Activity and stories do, and `profiles`,
  // with bios and roles, only the members list.
  trigger("version_members_added", "AFTER INSERT ON members", moved("version")),
  trigger("version_members_removed", "AFTER DELETE ON members", moved("version")),
  trigger("version_members_changed", NAME_OR_PICTURE_CHANGED, moved("version")),
  trigger("people_added", "AFTER INSERT ON members", moved("people")),
  trigger("people_removed", "AFTER DELETE ON members", moved("people")),
  trigger("people_changed", NAME_OR_PICTURE_CHANGED, moved("people")),
  trigger("profiles_changed", "AFTER UPDATE OF bio, role ON members WHEN OLD.bio IS NOT NEW.bio OR OLD.role IS NOT NEW.role", moved("profiles")),

  // Each member's own counters, moved as `moved` moves the ones in settings: `activity`, and `stories` for
  // views of theirs. A row is made when they first read Activity or stories, and stays when they leave.
  "CREATE TABLE member_versions (fid INTEGER PRIMARY KEY, activity INTEGER NOT NULL DEFAULT 0, stories INTEGER NOT NULL DEFAULT 0)",

  // What each member did each day, by kind, for the daily limits (daily.ts).
  "CREATE TABLE daily_counts (fid INTEGER NOT NULL, day INTEGER NOT NULL, kind TEXT NOT NULL, count INTEGER NOT NULL, PRIMARY KEY (fid, day, kind))",

  // Whom each member has muted, and whom the admin removed, who can't come back until unblocked.
  "CREATE TABLE mutes (fid INTEGER NOT NULL, muted INTEGER NOT NULL, PRIMARY KEY (fid, muted))",
  "CREATE TABLE blocks (fid INTEGER PRIMARY KEY, username TEXT, blocked INTEGER NOT NULL, by INTEGER)",

  // ---- Ways in ----

  // Each member's devices. `how` a device came to be trusted: 'invite', the one that opened the account;
  // 'passkey', let in with one; 'admin', let in by a welcome-back link; or 'custody', approved by an older
  // member's address, which `custody` holds. `pq` is the SHA-256 of its ML-DSA-65 key, null for none.
  `CREATE TABLE device_keys (
      key TEXT PRIMARY KEY, fid INTEGER NOT NULL, custody TEXT NOT NULL, issued_at INTEGER NOT NULL,
      signature TEXT NOT NULL, added INTEGER NOT NULL, revoked INTEGER, how TEXT NOT NULL DEFAULT 'custody', pq TEXT)`,
  "CREATE INDEX device_keys_by_fid ON device_keys (fid)",

  // The keys that sign in and sign posts, each approved by a device key. `label` marks a browser a phone
  // signed in by a scan, which may do less. `name` is what any other device calls itself, and limits nothing.
  `CREATE TABLE network_keys (
      key TEXT PRIMARY KEY, fid INTEGER NOT NULL, device_key TEXT NOT NULL, issued INTEGER NOT NULL,
      signature TEXT NOT NULL, added INTEGER NOT NULL, revoked INTEGER, label TEXT, name TEXT, pq TEXT)`,
  "CREATE INDEX network_keys_by_fid ON network_keys (fid)",

  // The approval of each network key that signed a post, so an app can check a post back to its author's
  // device after the key itself is gone.
  `CREATE TABLE key_approvals (
      key TEXT PRIMARY KEY, fid INTEGER NOT NULL, device_key TEXT NOT NULL, issued INTEGER NOT NULL, signature TEXT NOT NULL)`,
  "CREATE INDEX key_approvals_by_fid ON key_approvals (fid)",

  // `token` is the SHA-256 of the session's token, so the database alone can't sign anyone in. `app` is
  // which app it last said it was (appversion.ts, appOf), null for the web app and scripts.
  "CREATE TABLE sessions (token TEXT PRIMARY KEY, fid INTEGER NOT NULL, network_key TEXT NOT NULL, expires INTEGER NOT NULL, app TEXT)",
  "CREATE INDEX sessions_by_fid ON sessions (fid)",
  "CREATE INDEX sessions_by_expires ON sessions (expires)",

  // Signatures and passkey challenges already used, until they'd be too old to use again.
  "CREATE TABLE used_signatures (signature TEXT PRIMARY KEY, expires INTEGER NOT NULL)",

  // Passkeys, for a new device. `id` is the credential's ID in base64url, `public_key` its P-256 key in
  // hex, and `synced` whether it said it's copied to the member's other devices.
  `CREATE TABLE passkeys (
      id TEXT PRIMARY KEY, fid INTEGER NOT NULL, public_key TEXT NOT NULL, sign_count INTEGER NOT NULL DEFAULT 0,
      synced INTEGER NOT NULL DEFAULT 0, label TEXT, added INTEGER NOT NULL, used INTEGER)`,
  "CREATE INDEX passkeys_by_fid ON passkeys (fid)",

  // A null `uses_left` or `expires` is no limit. `note` is who it's for, which only the admin sees, and
  // `used_by` who used it last. An older invite made for one account, with `for_fid`, opens nothing.
  `CREATE TABLE invites (
      code TEXT PRIMARY KEY, uses_left INTEGER, expires INTEGER, created INTEGER NOT NULL, created_by INTEGER NOT NULL,
      used INTEGER NOT NULL DEFAULT 0, revoked INTEGER, note TEXT, for_fid INTEGER, used_by INTEGER)`,

  // The link the admin made to let a member back in, gone once used. `code` is the SHA-256 of the link's.
  "CREATE TABLE welcome_back (code TEXT PRIMARY KEY, fid INTEGER NOT NULL, by INTEGER, created INTEGER NOT NULL, expires INTEGER NOT NULL)",
  "CREATE INDEX welcome_back_by_fid ON welcome_back (fid)",

  // ---- Posts ----

  // Posts, replies and stories. A deleted one with replies stays as a placeholder: `deleted` is set, and
  // what it said is cleared. `message` is the signed message as it came. `mentions`, `embeds` and `poll`
  // (a poll's options, null for any other post) are JSON.
  //
  // On a reply, `parent_fid` is its parent's author and `root` the post its conversation started from. On a
  // post, `active` is the time of the newest post in its conversation. `last_like_time` is its newest like
  // from anyone but its author. `story` is 1 for a story. `story_reply` and `story_reply_fid` are the story
  // a post answers and its author, and `ends` is when it goes, with every reply under it, as the story does.
  // `to_feedback` is 1 for a post sent to the admin as feedback, which others' feeds leave out.
  `CREATE TABLE posts (
      hash TEXT PRIMARY KEY, fid INTEGER NOT NULL, time INTEGER NOT NULL, parent TEXT, text TEXT NOT NULL,
      mentions TEXT NOT NULL, embeds TEXT NOT NULL, message TEXT, deleted INTEGER, received INTEGER NOT NULL,
      reply_count INTEGER NOT NULL DEFAULT 0, like_count INTEGER NOT NULL DEFAULT 0, parent_fid INTEGER, root TEXT, active INTEGER,
      story INTEGER NOT NULL DEFAULT 0, last_like_time INTEGER, story_reply TEXT, story_reply_fid INTEGER, ends INTEGER,
      to_feedback INTEGER NOT NULL DEFAULT 0, poll TEXT)`,
  "CREATE INDEX posts_by_parent_and_time ON posts (parent, time DESC, hash DESC)",
  "CREATE INDEX posts_by_fid ON posts (fid)",
  "CREATE INDEX posts_by_time ON posts (time)",
  // Replies to a member, for their Activity.
  "CREATE INDEX posts_by_parent_fid ON posts (parent_fid, time DESC, hash DESC) WHERE parent_fid IS NOT NULL",
  // The feed of posts and replies together, then a conversation, then the feed of conversations.
  "CREATE INDEX posts_newest ON posts (time DESC, hash DESC) WHERE deleted IS NULL",
  "CREATE INDEX posts_by_root ON posts (root, time DESC, hash DESC) WHERE root IS NOT NULL",
  "CREATE INDEX posts_by_active ON posts (active DESC, hash DESC) WHERE parent IS NULL",
  // Placeholders with nothing left under them, which each delete sweeps (deletion.ts).
  "CREATE INDEX posts_empty_placeholders ON posts (hash) WHERE deleted IS NOT NULL AND reply_count = 0",
  "CREATE INDEX posts_live_stories ON posts (time, hash) WHERE story = 1 AND deleted IS NULL",
  // Replies from @feedback itself, which nothing writes now.
  "CREATE INDEX posts_from_feedback ON posts (parent) WHERE fid = 0",
  // A member's liked posts, for their Activity, and the conversations they're in, for whoever muted them.
  "CREATE INDEX posts_by_fid_last_like ON posts (fid, last_like_time DESC, hash DESC) WHERE last_like_time IS NOT NULL AND deleted IS NULL",
  "CREATE INDEX posts_by_fid_and_root ON posts (fid, root, hash) WHERE root IS NOT NULL",
  "CREATE INDEX posts_live_stories_by_fid ON posts (fid, time) WHERE story = 1 AND deleted IS NULL",
  "CREATE INDEX posts_story_replies ON posts (story_reply_fid, time DESC, hash DESC) WHERE story_reply_fid IS NOT NULL AND deleted IS NULL",
  "CREATE INDEX posts_ending ON posts (ends) WHERE ends IS NOT NULL",
  "CREATE INDEX posts_to_feedback ON posts (fid, hash) WHERE to_feedback = 1",
  // The two tabs of a member's profile.
  `CREATE INDEX member_posts ON posts (fid, time DESC, hash DESC)
      WHERE parent IS NULL AND deleted IS NULL AND story = 0 AND ends IS NULL AND story_reply IS NULL`,
  `CREATE INDEX member_replies ON posts (fid, time DESC, hash DESC)
      WHERE parent IS NOT NULL AND deleted IS NULL AND story = 0 AND ends IS NULL AND story_reply IS NULL`,
  trigger("posts_reply_added", "AFTER INSERT ON posts WHEN NEW.parent IS NOT NULL",
    "UPDATE posts SET reply_count = reply_count + 1 WHERE hash = NEW.parent"),
  trigger("posts_embeds_removed", "AFTER DELETE ON posts", ...UNLIST_EMBEDS),
  // A post that becomes a placeholder keeps nothing.
  trigger("posts_embeds_changed", "AFTER UPDATE OF embeds ON posts WHEN OLD.embeds IS NOT NEW.embeds", ...UNLIST_EMBEDS, ...LIST_EMBEDS),
  trigger("posts_root", "AFTER INSERT ON posts WHEN NEW.parent IS NOT NULL AND NEW.root IS NULL",
    "UPDATE posts SET root = COALESCE((SELECT root FROM posts WHERE hash = NEW.parent), NEW.parent) WHERE hash = NEW.hash"),
  trigger("posts_active_reply", "AFTER INSERT ON posts WHEN NEW.parent IS NOT NULL",
    `UPDATE posts SET active = MAX(COALESCE(active, 0), NEW.time)
        WHERE hash = COALESCE(NEW.root, (SELECT root FROM posts WHERE hash = NEW.parent), NEW.parent)`),
  trigger("posts_active_removed", "AFTER DELETE ON posts WHEN OLD.root IS NOT NULL",
    "UPDATE posts SET active = MAX(time, COALESCE((SELECT MAX(r.time) FROM posts r WHERE r.root = OLD.root), 0)) WHERE hash = OLD.root"),
  // A placeholder goes with its last reply, and counts out of its own parent. SQLite won't run a trigger
  // inside itself, so one left with none under it that way goes in deletion.ts's sweep.
  trigger("posts_reply_removed", "AFTER DELETE ON posts WHEN OLD.parent IS NOT NULL",
    "UPDATE posts SET reply_count = reply_count - 1 WHERE hash = OLD.parent",
    `UPDATE posts SET reply_count = reply_count - 1
        WHERE hash = (SELECT parent FROM posts WHERE hash = OLD.parent AND deleted IS NOT NULL AND reply_count = 0)`,
    "DELETE FROM posts WHERE hash = OLD.parent AND deleted IS NOT NULL AND reply_count = 0"),
  trigger("feedback_post_deleted", `AFTER UPDATE OF deleted ON posts WHEN OLD.deleted IS NULL AND NEW.deleted IS NOT NULL AND ${IN_FEEDBACK}`, ...LEAVE_FEEDBACK),
  trigger("feedback_post_removed", `AFTER DELETE ON posts WHEN OLD.deleted IS NULL AND ${IN_FEEDBACK}`, ...LEAVE_FEEDBACK),
  // No feed or thread shows a story, so stories have a counter of their own. A like or a reply moves these
  // too, through the post's counts.
  trigger("version_posts_added", "AFTER INSERT ON posts WHEN NEW.story = 0", moved("version")),
  trigger("version_posts_changed", "AFTER UPDATE ON posts WHEN NEW.story = 0", moved("version")),
  trigger("version_posts_removed", "AFTER DELETE ON posts WHEN OLD.story = 0", moved("version")),
  trigger("stories_posts_added", "AFTER INSERT ON posts WHEN NEW.story = 1", moved("stories")),
  trigger("stories_posts_changed", "AFTER UPDATE ON posts WHEN NEW.story = 1", moved("stories")),
  trigger("stories_posts_removed", "AFTER DELETE ON posts WHEN OLD.story = 1", moved("stories")),
  trigger("posts_active_post", "AFTER INSERT ON posts WHEN NEW.parent IS NULL AND NEW.active IS NULL",
    "UPDATE posts SET active = NEW.time WHERE hash = NEW.hash"),
  trigger("posts_embeds_added", "AFTER INSERT ON posts WHEN NEW.embeds != '[]'", ...LIST_EMBEDS),
  trigger("activity_posts_added", "AFTER INSERT ON posts", activityOf("IN (NEW.fid, NEW.parent_fid, NEW.story_reply_fid)")),
  trigger("activity_posts_changed", `AFTER UPDATE OF deleted, text, embeds, like_count, reply_count ON posts
      WHEN OLD.deleted IS NOT NEW.deleted OR OLD.text IS NOT NEW.text OR OLD.embeds IS NOT NEW.embeds
        OR OLD.like_count IS NOT NEW.like_count OR OLD.reply_count IS NOT NEW.reply_count`,
    ...activityOfPost("NEW.hash", "NEW.fid", "NEW.parent_fid"), activityOf("= NEW.story_reply_fid")),
  trigger("activity_posts_removed", "AFTER DELETE ON posts",
    ...activityOfPost("OLD.hash", "OLD.fid", "OLD.parent_fid"), activityOf("= OLD.story_reply_fid")),
  trigger("active_posts", "AFTER INSERT ON posts", ...NOW_ACTIVE),

  // Whom each post mentions, and whose posts it quotes or links to, except its author's own, for their
  // Activity. `author` and `time` are the post's.
  "CREATE TABLE mentions (post TEXT NOT NULL, fid INTEGER NOT NULL, author INTEGER NOT NULL, time INTEGER NOT NULL, PRIMARY KEY (post, fid))",
  "CREATE INDEX mentions_by_fid ON mentions (fid, time DESC)",
  trigger("activity_mentions_added", "AFTER INSERT ON mentions", activityOf("= NEW.fid")),
  trigger("activity_mentions_removed", "AFTER DELETE ON mentions", activityOf("= OLD.fid")),
  `CREATE TABLE quotes (
      post TEXT NOT NULL, quoted TEXT NOT NULL, quoted_fid INTEGER NOT NULL, author INTEGER NOT NULL, time INTEGER NOT NULL,
      PRIMARY KEY (post, quoted))`,
  "CREATE INDEX quotes_by_quoted_fid ON quotes (quoted_fid, time DESC, post DESC)",
  "CREATE INDEX quotes_by_quoted ON quotes (quoted)",
  trigger("activity_quotes_added", "AFTER INSERT ON quotes", activityOf("= NEW.quoted_fid")),
  trigger("activity_quotes_removed", "AFTER DELETE ON quotes", activityOf("= OLD.quoted_fid")),

  // Hashes of deleted posts, so the same signed bytes can't add them again while they're still recent enough.
  "CREATE TABLE removed (hash TEXT PRIMARY KEY, fid INTEGER NOT NULL, removed INTEGER NOT NULL)",

  // Likes, one a member a post, each with the signed message it came in. `reaction` is 1 for a plain like
  // and another number for an emoji, and `post_fid` is the post's author.
  `CREATE TABLE likes (post TEXT NOT NULL, fid INTEGER NOT NULL, time INTEGER NOT NULL, message TEXT NOT NULL, post_fid INTEGER,
      reaction INTEGER NOT NULL DEFAULT 1, PRIMARY KEY (post, fid))`,
  "CREATE INDEX likes_by_fid ON likes (fid)",
  "CREATE INDEX likes_by_post_fid ON likes (post_fid, time DESC, post DESC, fid)",
  "CREATE INDEX likes_by_post_and_time ON likes (post, time, fid)",
  "CREATE INDEX emoji_counts ON likes (post, reaction) WHERE reaction != 1",
  trigger("likes_post_fid", "AFTER INSERT ON likes WHEN NEW.post_fid IS NULL",
    "UPDATE likes SET post_fid = (SELECT fid FROM posts WHERE hash = NEW.post) WHERE post = NEW.post AND fid = NEW.fid"),
  // The liker's Activity marks what they liked. The post's own count moves its author's.
  trigger("activity_likes_added", "AFTER INSERT ON likes", activityOf("= NEW.fid")),
  trigger("activity_likes_removed", "AFTER DELETE ON likes", activityOf("= OLD.fid")),
  trigger("likes_added", "AFTER INSERT ON likes", `UPDATE posts SET like_count = like_count + 1,
        last_like_time = CASE WHEN NEW.fid != fid AND (last_like_time IS NULL OR NEW.time > last_like_time) THEN NEW.time ELSE last_like_time END
        WHERE hash = NEW.post`),
  trigger("likes_removed", "AFTER DELETE ON likes", `UPDATE posts SET like_count = like_count - 1,
        last_like_time = CASE WHEN OLD.fid != fid AND OLD.time >= COALESCE(last_like_time, 0)
          THEN (SELECT l.time FROM likes l WHERE l.post = OLD.post AND l.fid != posts.fid ORDER BY l.time DESC LIMIT 1)
          ELSE last_like_time END
        WHERE hash = OLD.post`),
  // Another emoji is still the one like, so it changes what reads show without changing the count.
  trigger("reaction_changed", "AFTER UPDATE OF reaction ON likes WHEN OLD.reaction != NEW.reaction",
    `UPDATE posts SET last_like_time = CASE WHEN NEW.fid != fid AND (last_like_time IS NULL OR last_like_time < NEW.time)
        THEN NEW.time ELSE last_like_time END WHERE hash = NEW.post`,
    activityOf("= NEW.fid")),
  trigger("active_likes", "AFTER INSERT ON likes", ...NOW_ACTIVE),
  trigger("active_likes_changed", "AFTER UPDATE OF time ON likes", ...NOW_ACTIVE),

  // Votes, one a member a poll, each with its signed message. `choice` is the option's place, from 0, and
  // `post_fid` the poll's author.
  `CREATE TABLE votes (
      post TEXT NOT NULL, fid INTEGER NOT NULL, choice INTEGER NOT NULL, time INTEGER NOT NULL,
      message TEXT NOT NULL, post_fid INTEGER NOT NULL, PRIMARY KEY (post, fid))`,
  "CREATE INDEX votes_by_post_and_time ON votes (post, time, fid)",
  "CREATE INDEX votes_by_fid ON votes (fid)",
  trigger("version_votes_added", "AFTER INSERT ON votes", moved("version")),
  trigger("version_votes_changed", "AFTER UPDATE ON votes", moved("version")),
  trigger("version_votes_removed", "AFTER DELETE ON votes", moved("version")),

  // Who has watched each story.
  "CREATE TABLE story_views (post TEXT NOT NULL, fid INTEGER NOT NULL, time INTEGER NOT NULL, PRIMARY KEY (post, fid))",
  "CREATE INDEX story_views_by_fid ON story_views (fid, time)",
  trigger("stories_views_added", "AFTER INSERT ON story_views",
    "UPDATE member_versions SET stories = stories + 1 WHERE stories % 2 = 0 AND fid = (SELECT fid FROM posts WHERE hash = NEW.post)"),

  // ---- Pictures and links ----

  // Pictures in R2, by ID. `kind` is 'upload', 'preview' (a link's picture), or 'avatar' (one copied in for an
  // older member). `uses` counts what shows it, and `attached` is 1 once anything has: the hourly job
  // deletes a picture nothing uses, at once if something did, later if it was only uploaded. `thumbhash` is
  // the blur shown while it loads.
  //
  // A GIF is also made into a silent video (loops.ts). `loop_bytes` is its size, -1 for a GIF that doesn't
  // move, 0 for one to play as it is, and null until it's been tried. `loop_lease` is when the next try
  // may start, and `loop_tries` counts them.
  `CREATE TABLE media (
      id TEXT PRIMARY KEY, fid INTEGER, kind TEXT NOT NULL, type TEXT NOT NULL, width INTEGER NOT NULL, height INTEGER NOT NULL,
      bytes INTEGER NOT NULL, created INTEGER NOT NULL, attached INTEGER NOT NULL DEFAULT 0, uses INTEGER NOT NULL DEFAULT 0,
      thumbhash TEXT, loop_bytes INTEGER, loop_lease INTEGER NOT NULL DEFAULT 0, loop_tries INTEGER NOT NULL DEFAULT 0)`,
  "CREATE INDEX media_by_fid ON media (fid)",
  "CREATE INDEX media_unused ON media (attached, created) WHERE uses = 0",
  "CREATE INDEX pending_loops ON media (loop_lease) WHERE type = 'image/gif' AND loop_bytes IS NULL AND uses > 0 AND kind = 'upload'",
  trigger("loop_ready", "AFTER UPDATE OF loop_bytes ON media WHEN NEW.loop_bytes IS NOT NULL", moved("version")),

  // The pictures each post shows, and its links, each with the preview its author's app sent.
  "CREATE TABLE post_media (post TEXT NOT NULL, media TEXT NOT NULL, PRIMARY KEY (post, media))",
  trigger("post_media_added", "AFTER INSERT ON post_media", used("NEW.media")),
  trigger("post_media_removed", "AFTER DELETE ON post_media", unused("OLD.media")),
  "CREATE TABLE post_links (post TEXT NOT NULL, url TEXT NOT NULL, title TEXT, description TEXT, image TEXT, PRIMARY KEY (post, url))",
  trigger("post_links_image_removed", "AFTER DELETE ON post_links WHEN OLD.image IS NOT NULL", unused("OLD.image")),
  trigger("post_links_image_changed", "AFTER UPDATE OF image ON post_links WHEN OLD.image IS NOT NEW.image", unused("OLD.image"), used("NEW.image")),
  trigger("version_post_links_changed", "AFTER UPDATE ON post_links", moved("version")),
  trigger("activity_previews_changed", "AFTER UPDATE ON post_links",
    ...activityOfPost("NEW.post", "(SELECT fid FROM posts WHERE hash = NEW.post)", "(SELECT parent_fid FROM posts WHERE hash = NEW.post)")),

  // ---- The Lobby ----

  // Each line said, for a day. `reply` is the line it answers. A line with a `kind` is never shown, and
  // nothing writes one, or `detail`, now.
  `CREATE TABLE lobby (id INTEGER PRIMARY KEY AUTOINCREMENT, fid INTEGER NOT NULL, time INTEGER NOT NULL, text TEXT NOT NULL,
      reply INTEGER, kind TEXT, detail TEXT)`,
  "CREATE INDEX lobby_by_time ON lobby (time)",
  "CREATE INDEX lobby_by_fid ON lobby (fid)",
  "CREATE INDEX lobby_talk ON lobby (time, fid, kind)",
  trigger("active_lobby", "AFTER INSERT ON lobby", ...NOW_ACTIVE),

  // Who's in the Lobby: when each last had it open, when they last said they were typing (0 for not), and
  // when they left, null while they're there.
  "CREATE TABLE lobby_here (fid INTEGER PRIMARY KEY, seen INTEGER NOT NULL, typing INTEGER NOT NULL DEFAULT 0, left INTEGER)",
  "CREATE INDEX lobby_here_by_seen ON lobby_here (seen)",

  // When each member was last told of a conversation there, for the hourly limit.
  "CREATE TABLE lobby_alerts (fid INTEGER PRIMARY KEY, sent INTEGER NOT NULL)",

  // ---- Notifications ----

  // Where each device hears from the network: the relay and handle its notes go to, and the key they're
  // sealed with. `level` is 'digest', 'all', 'replies' or 'off'; `reports` and `requests` are the admin's own
  // switches, and `lobby` is 1 for Lobby alerts. `post_hour`, `post_count` and `post_fids` are the new posts of
  // the latest hour, for one notification that updates in place. `digest_slot` is the last summary time the
  // device was due at, in its time zone `tz`, and `digest_mark` the newest post that summary counted.
  // `cap_count` is how many new posts it has heard of on `cap_day` (pushcap.ts).
  `CREATE TABLE push_targets (
      network_key TEXT PRIMARY KEY, fid INTEGER NOT NULL, relay TEXT NOT NULL, handle TEXT NOT NULL, key TEXT NOT NULL,
      level TEXT NOT NULL DEFAULT 'all', requests INTEGER NOT NULL DEFAULT 1, reports INTEGER NOT NULL DEFAULT 1, added INTEGER NOT NULL,
      post_hour INTEGER NOT NULL DEFAULT 0, post_count INTEGER NOT NULL DEFAULT 0, post_fids TEXT NOT NULL DEFAULT '[]',
      tz TEXT NOT NULL DEFAULT 'UTC', digest_slot INTEGER NOT NULL DEFAULT 0, digest_mark INTEGER NOT NULL DEFAULT 0,
      cap_day INTEGER NOT NULL DEFAULT 0, cap_count INTEGER NOT NULL DEFAULT 0, lobby INTEGER NOT NULL DEFAULT 0)`,
  "CREATE INDEX push_targets_by_fid ON push_targets (fid)",
  "CREATE INDEX push_targets_by_level ON push_targets (level, fid)",
  "CREATE INDEX push_targets_by_handle ON push_targets (handle)",
  "CREATE INDEX push_targets_by_digest ON push_targets (level, tz, digest_slot)",
  "CREATE INDEX push_targets_by_lobby ON push_targets (lobby, fid)",

  // ---- For the admin ----

  // Reports of posts, open until `resolved`, and what the admin has done.
  `CREATE TABLE reports (
      id INTEGER PRIMARY KEY AUTOINCREMENT, post TEXT NOT NULL, post_fid INTEGER NOT NULL, fid INTEGER NOT NULL,
      note TEXT NOT NULL, created INTEGER NOT NULL, resolved INTEGER)`,
  "CREATE TABLE admin_log (id INTEGER PRIMARY KEY AUTOINCREMENT, time INTEGER NOT NULL, admin INTEGER, action TEXT NOT NULL, detail TEXT NOT NULL)",

  // One-time links from the app into the admin pages, and the browser sessions they start, both kept by
  // the SHA-256 of their token. They end with the network key that asked for them.
  "CREATE TABLE admin_links (token TEXT PRIMARY KEY, fid INTEGER NOT NULL, expires INTEGER NOT NULL, network_key TEXT)",
  "CREATE TABLE admin_sessions (token TEXT PRIMARY KEY, fid INTEGER NOT NULL, csrf TEXT NOT NULL, expires INTEGER NOT NULL, network_key TEXT)",

  // A copy of each post sent to @feedback, kept past the post itself (feedback.ts). `conversation` is JSON:
  // the post, those above it, and those they quote. `status` is 'new' or 'done', and `closed` when it was
  // done. `tag`, `note` and `reply` aren't used.
  `CREATE TABLE feedback (
      post TEXT PRIMARY KEY, fid INTEGER NOT NULL, time INTEGER NOT NULL, saved INTEGER NOT NULL,
      status TEXT NOT NULL DEFAULT 'new', tag TEXT, note TEXT NOT NULL DEFAULT '', closed INTEGER, conversation TEXT NOT NULL, reply TEXT)`,
  "CREATE INDEX feedback_by_saved ON feedback (saved DESC)",
  "CREATE INDEX feedback_by_fid ON feedback (fid, saved)",
  "CREATE INDEX feedback_by_status_saved ON feedback (status, saved DESC)",
  trigger("feedback_removed", "AFTER DELETE ON feedback", "DELETE FROM feedback_media WHERE feedback = OLD.post"),
  trigger("inbox_feedback_added", "AFTER INSERT ON feedback", INBOX_MOVED),
  trigger("inbox_feedback_removed", "AFTER DELETE ON feedback", INBOX_MOVED),
  trigger("feedback_posts_added", "AFTER INSERT ON feedback",
    `INSERT OR IGNORE INTO feedback_posts (post, feedback) SELECT json_extract(e.value, '$.hash'), NEW.post FROM json_each(NEW.conversation) e
        WHERE json_extract(e.value, '$.depth') != 0 AND NOT json_extract(e.value, '$.gone')`),
  trigger("feedback_posts_removed", "AFTER DELETE ON feedback", "DELETE FROM feedback_posts WHERE feedback = OLD.post"),

  // The pictures each copy shows, which stay while it does.
  "CREATE TABLE feedback_media (feedback TEXT NOT NULL, media TEXT NOT NULL, PRIMARY KEY (feedback, media))",
  trigger("feedback_media_added", "AFTER INSERT ON feedback_media", used("NEW.media")),
  trigger("feedback_media_removed", "AFTER DELETE ON feedback_media", unused("OLD.media")),

  // Which copies hold which other posts, those above and quoted, so when one is deleted it leaves them too.
  "CREATE TABLE feedback_posts (post TEXT NOT NULL, feedback TEXT NOT NULL, PRIMARY KEY (post, feedback))",
  "CREATE INDEX feedback_posts_by_feedback ON feedback_posts (feedback)",

  // Errors the apps showed (errors.ts). `done` is when one was marked done, null while it's new.
  `CREATE TABLE app_errors (
      id INTEGER PRIMARY KEY, fid INTEGER NOT NULL, time INTEGER NOT NULL, app TEXT NOT NULL DEFAULT '',
      request TEXT NOT NULL DEFAULT '', status INTEGER, message TEXT NOT NULL, done INTEGER)`,
  "CREATE INDEX app_errors_by_fid ON app_errors (fid, time)",
  "CREATE INDEX app_errors_new ON app_errors (id) WHERE done IS NULL",
  trigger("inbox_errors_added", "AFTER INSERT ON app_errors", INBOX_MOVED),
  trigger("inbox_errors_removed", "AFTER DELETE ON app_errors", INBOX_MOVED),

  // How fast the apps are, from members who chose to share it, and the call stacks behind hangs and
  // crashes (perf.ts). Neither says whose they are.
  `CREATE TABLE app_perf (
      id INTEGER PRIMARY KEY AUTOINCREMENT, time INTEGER NOT NULL, app TEXT NOT NULL, device TEXT NOT NULL,
      link TEXT NOT NULL, metric TEXT NOT NULL, ms INTEGER NOT NULL)`,
  "CREATE INDEX app_perf_time ON app_perf (time)",
  `CREATE TABLE app_perf_stacks (
      id INTEGER PRIMARY KEY AUTOINCREMENT, time INTEGER NOT NULL, app TEXT NOT NULL, device TEXT NOT NULL,
      kind TEXT NOT NULL, ms INTEGER NOT NULL, frames TEXT NOT NULL, images TEXT NOT NULL)`,
  "CREATE INDEX app_perf_stacks_time ON app_perf_stacks (time)",
];

/** The version of a database `SCHEMA` made. */
export const SCHEMA_VERSION = 60;

/** Changes since, each a list of statements run together. Add at the end, and never change one that has shipped. */
export const MIGRATIONS: string[][] = [
  // 61: Fatline accounts (fatline-account.ts). `fatline_account` is the ID the account service made for this
  // member on this network alone. The outbox holds what it hasn't been told yet: who joined, and who left.
  [
    "ALTER TABLE members ADD COLUMN fatline_account TEXT",
    "CREATE UNIQUE INDEX members_by_fatline_account ON members (fatline_account) WHERE fatline_account IS NOT NULL",
    "CREATE TABLE fatline_outbox (network_id TEXT NOT NULL, action TEXT NOT NULL, added INTEGER NOT NULL, PRIMARY KEY (network_id, action))",
  ],
  // 62: whether a device's app can show a `device` note (push.ts, notifyNewDevice).
  ["ALTER TABLE push_targets ADD COLUMN devices INTEGER NOT NULL DEFAULT 0"],
  // 63: Chats (chats.ts), end-to-end encrypted. `chat_keys` is the public key each device's messages are
  // sealed for. `chats` is who's in each, as a JSON array; its ID is their hash. A message's `body` is
  // sealed, and `wraps` its secret sealed for each device, by network key: nothing here opens either.
  // `sender` is how the key that signed it was approved, kept because the key itself may go.
  [
    "CREATE TABLE chat_keys (key TEXT PRIMARY KEY, fid INTEGER NOT NULL, public TEXT NOT NULL, issued INTEGER NOT NULL, signature TEXT NOT NULL)",
    "CREATE INDEX chat_keys_by_fid ON chat_keys (fid)",
    "CREATE TABLE chats (id TEXT PRIMARY KEY, members TEXT NOT NULL, created INTEGER NOT NULL)",
    "CREATE TABLE chat_members (fid INTEGER NOT NULL, chat TEXT NOT NULL, PRIMARY KEY (fid, chat)) WITHOUT ROWID",
    `CREATE TABLE chat_messages (
      seq INTEGER PRIMARY KEY AUTOINCREMENT, chat TEXT NOT NULL, id TEXT NOT NULL, fid INTEGER NOT NULL, key TEXT NOT NULL,
      time INTEGER NOT NULL, added INTEGER NOT NULL, secret TEXT NOT NULL, body TEXT NOT NULL, signature TEXT NOT NULL,
      sender TEXT NOT NULL, wraps TEXT NOT NULL)`,
    "CREATE UNIQUE INDEX chat_messages_by_id ON chat_messages (key, id)",
    "CREATE INDEX chat_messages_by_chat ON chat_messages (chat, seq)",
    "CREATE INDEX chat_messages_by_fid ON chat_messages (fid)",
    "CREATE INDEX chat_messages_by_added ON chat_messages (added)",
    "ALTER TABLE push_targets ADD COLUMN chats INTEGER NOT NULL DEFAULT 0",
  ],
  // 64: When a message goes, sooner than its 30 days where its chat deletes them. `chat_files` is the sealed
  // photos and voice messages in the bucket, whose keys are only in the messages, and `chat_backups` each
  // member's one sealed copy of their chats, whose `id` names it there. Each ID is a random one.
  [
    "ALTER TABLE chat_messages ADD COLUMN expires INTEGER NOT NULL DEFAULT 0",
    "UPDATE chat_messages SET expires = added + 2592000",
    "DROP INDEX chat_messages_by_added",
    "CREATE INDEX chat_messages_by_expires ON chat_messages (expires)",
    "CREATE TABLE chat_files (id TEXT PRIMARY KEY, fid INTEGER NOT NULL, expires INTEGER NOT NULL)",
    "CREATE INDEX chat_files_by_fid ON chat_files (fid)",
    "CREATE INDEX chat_files_by_expires ON chat_files (expires)",
    "CREATE TABLE chat_backups (fid INTEGER PRIMARY KEY, id TEXT NOT NULL, bytes INTEGER NOT NULL, made INTEGER NOT NULL)",
  ],
  // 65: What's in the bucket, for STORAGE_LIMIT_GB (storage.ts): each object's size, and their sum, which
  // triggers keep so checking it reads one row.
  [
    "CREATE TABLE stored (key TEXT PRIMARY KEY, bytes INTEGER NOT NULL)",
    "CREATE TABLE stored_total (one INTEGER PRIMARY KEY CHECK (one = 1), bytes INTEGER NOT NULL)",
    "INSERT INTO stored_total (one, bytes) VALUES (1, 0)",
    trigger("stored_added", "AFTER INSERT ON stored", "UPDATE stored_total SET bytes = bytes + NEW.bytes WHERE one = 1"),
    trigger("stored_changed", "AFTER UPDATE OF bytes ON stored", "UPDATE stored_total SET bytes = bytes + NEW.bytes - OLD.bytes WHERE one = 1"),
    trigger("stored_removed", "AFTER DELETE ON stored", "UPDATE stored_total SET bytes = bytes - OLD.bytes WHERE one = 1"),
  ],
];

/** The version of a database with everything in it. */
export const LATEST_VERSION = SCHEMA_VERSION + MIGRATIONS.length;
