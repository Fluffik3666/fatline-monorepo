import { INVITE_CODE } from "../protocol/approvals.ts";
import { pokeLobby } from "./lobby.ts";
import { MAX_CHARACTERS, MAX_PICTURES } from "../protocol/text.ts";
import { checkDaily, countDaily } from "./daily.ts";
import { removalStatements } from "./deletion.ts";
import { diagnosticsOn, fatlineAccountOn, isAdminCode, oldPasskeysOff, pqRequiredOn, setUpRequiredOn } from "./env.ts";
import { sendOutbox } from "./fatline-account.ts";
import { nameTicket } from "./usernames.ts";
import type { Context, Viewer } from "./env.ts";
import { badRequest, decodePart, field, HttpError, json, noContent, notFound, problem, readJSON, sha256Hex, TEXT } from "./http.ts";
import { iconLinks } from "./icon.ts";
import { collect, makeSizesAhead, mediaLinks, ownAvatar } from "./media.ts";
import { notifyReport } from "./push.ts";
import { cachedRead, memberHistory, matchesTag, notModified } from "./posts.ts";
import { GOOD_CODE } from "./join.ts";
import { invalidateUsernames, lobbyOn, memberJSON, memberRow, primeSettings, settings, storiesOn, versionTagInfo } from "./store.ts";
import type { MemberRow } from "./store.ts";


/**
 * A good code's invite, as the invite page and `GET /invites/{code}` show it, or null. An older one an
 * admin locked to one account (`for_fid`) is as good as dead: it opens no account
 * (accounts.ts), so it's never shown as one that could.
 */
export async function liveInvite(context: Context, code: string) {
  return context.db
    .prepare(`SELECT i.uses_left, i.expires, m.username AS invited_by
      FROM invites i LEFT JOIN members m ON m.fid = i.created_by
      WHERE i.code IN (SELECT code FROM invites WHERE ${GOOD_CODE}) AND i.for_fid IS NULL`)
    .bind(code, context.now)
    .first<{ uses_left: number | null; expires: number | null; invited_by: string | null }>();
}

/**
 * What an invite's answer adds, since every live invite opens an account: `accounts`, which older iPhone builds
 * read to ask for a username, a `ticket` for asking which names are free (usernames.ts), and whether a
 * Fatline passkey works here.
 */
async function opensAccounts(context: Context): Promise<{ accounts: true; ticket: string; fatlineAccount?: true; oldPasskeysOff?: true }> {
  return { accounts: true, ticket: await nameTicket(context), ...(fatlineAccountOn(context.env) ? { fatlineAccount: true } : {}), ...(oldPasskeysOff(context.env) ? { oldPasskeysOff: true } : {}) };
}

/**
 * Why a code can't let anyone in, as the app words it: full (a code for many, every use spent), used
 * (a code for one), expired, or not a code at all (revoked ones too).
 */
export async function deadInvite(context: Context, code: string) {
  const row = await context.db.prepare("SELECT uses_left, expires, revoked, used FROM invites WHERE code = ?").bind(code)
    .first<{ uses_left: number | null; expires: number | null; revoked: number | null; used: number }>();
  if (row && row.revoked === null && row.uses_left === 0) return problem(row.used > 1 ? "invite-full" : "invite-used");
  if (row && row.revoked === null && row.expires !== null && row.expires <= context.now) return problem("invite-expired");
  return notFound("That invite code isn't valid.");
}

/**
 * GET /invites/{code}: what a valid code opens, before joining: the network's name and picture, and who
 * made the code. `escaped` is the code as it is in the path.
 */
export async function invite(context: Context, escaped: string) {
  const code = decodePart(escaped);
  if (code === null || !INVITE_CODE.test(code)) throw notFound("That invite code isn't valid.");
  // The admin code, until someone joins with it: an invite from nobody yet, for anyone.
  if (isAdminCode(context, code)) {
    return json({
      name: (await settings(context)).name, ...(await iconLinks(context)), invitedBy: null, expires: null,
      ...(await opensAccounts(context)),
    });
  }
  const row = await liveInvite(context, code);
  if (!row) throw await deadInvite(context, code);
  return json({
    name: (await settings(context)).name, ...(await iconLinks(context)), invitedBy: row.invited_by, expires: row.expires,
    ...(await opensAccounts(context)),
  });
}

const NO_LINKS = { link: () => "", path: () => "" };

/** GET /network. */
export async function network(context: Context, viewer: Viewer, request?: Request) {
  const batchResults = await context.db.batch([
    context.db.prepare("SELECT key, value FROM settings"),
    context.db.prepare("SELECT * FROM members WHERE fid = ?").bind(viewer.fid),
  ]);
  primeSettings(context, batchResults[0]!.results as { key: string; value: string }[]);
  const current = await settings(context);
  const [stories, lobby] = await Promise.all([storiesOn(context), lobbyOn(context)]);
  const you = (batchResults[1]!.results as MemberRow[])[0]!;
  const [{ icon, iconDark }, links] = await Promise.all([
    iconLinks(context),
    you.avatar_media || you.farcaster_media ? mediaLinks(context) : Promise.resolve(NO_LINKS),
  ]);
  const fatline = fatlineAccountOn(context.env);
  const body = {
    // A network deployed without a bucket takes no pictures until it has one.
    // `iconDark`: the picture for dark mode, where the admin gave one, which apps show in place of `icon` on a dark screen.
    name: current.name, icon, iconDark, retention: current.retention, maxPictures: context.env.MEDIA ? MAX_PICTURES : 0,
    maxCharacters: MAX_CHARACTERS, feedback: current.feedback,
    screenshots: current.screenshots,
    // Only a network that takes stories says so; apps show them only then.
    ...(stories ? { stories: true } : {}),
    // Every network takes polls (docs/NETWORK.md, Polls); an app offers one only where this is said.
    polls: true,
    memberPosts: true,
    reactions: true,
    // The Lobby, where it's open, and that it can send Lobby alerts (docs/NETWORK.md, Notifications).
    ...(lobby ? { lobby: true, lobbyAlerts: true } : {}),
    ...(lobby && context.env.LOBBY_HUB ? { lobbyLive: true } : {}),
    // End-to-end encrypted chats, which every network takes (docs/NETWORK.md, Chats).
    chats: true,
    // Apps check it before offering to approve a browser.
    web: true,
    // The app offers Share Diagnostics only on a network that keeps them.
    ...(diagnosticsOn(context.env) ? { diagnostics: true } : {}),
    ...(pqRequiredOn(context.env) ? { pqRequired: true } : {}),
    ...(fatline ? { fatlineAccount: true } : {}),
    // Over for the whole network, or for this member, whose Fatline passkey took their place (passkeys.ts).
    ...(oldPasskeysOff(context.env) || (fatline && you.fatline_account !== null) ? { oldPasskeysOff: true } : {}),
    // Not to a browser a phone signed in, which can't set one up: the phone asks.
    ...(setUpRequiredOn(context.env) && you.fatline_account === null && !viewer.browser ? { setUpRequired: true } : {}),
    you: { ...memberJSON(context, you, false, links), ...(fatline ? { fatlineLinked: you.fatline_account !== null } : {}) },
  };
  const text = JSON.stringify(body);
  const tag = `"${(await sha256Hex(text)).slice(0, 32)}"`;
  if (matchesTag(request, tag)) return notModified(tag);
  return new Response(text, {
    headers: { "content-type": "application/json", "cache-control": "no-store", "x-content-type-options": "nosniff", etag: tag },
  });
}

/** GET /members/{fid}/posts. Only current members have a profile. */
export async function memberPosts(context: Context, viewer: Viewer, fidText: string, request: Request) {
  const fid = memberFid(fidText);
  if (!(await memberRow(context, fid))) throw problem("no-member");
  return memberHistory(context, viewer, fid, request);
}

/** GET /members. */
export async function members(context: Context, viewer: Viewer, request?: Request) {
  const { tag, mutes } = await versionTagInfo(context, viewer.fid, `members/${context.adminFid ?? ""}`, { scope: "people" });
  if (matchesTag(request, tag)) return notModified(tag);
  return cachedRead(context, tag, async () => {
    const rows = await context.db.prepare("SELECT * FROM members ORDER BY joined, fid").all<MemberRow>();
    const muted = new Set(mutes ? mutes.split(",").map(Number) : []);
    const links = rows.results.some((row) => row.avatar_media || row.farcaster_media) ? await mediaLinks(context) : NO_LINKS;
    return { members: rows.results.map((row) => ({ ...memberJSON(context, row, muted.has(row.fid), links), active: row.active })) };
  });
}

/**
 * GET /keys/{key}: how a network key that signed a post here was approved, so an app can check the post
 * back to a device the network let in: the device key's approval of the network key, and the network's
 * word on the device key, with how it came in. Kept for a key once it signs a post, past its being
 * revoked or dropped, while its author is a member.
 */
export async function keyApproval(context: Context, key: string) {
  const row = await context.db
    .prepare(`SELECT a.fid, a.key, a.issued, a.signature, a.device_key, d.issued_at, d.signature AS device_signature, d.how
      FROM key_approvals a JOIN device_keys d ON d.key = a.device_key AND d.fid = a.fid WHERE a.key = ?`)
    .bind(key)
    .first<{ fid: number; key: string; issued: number; signature: string; device_key: string; issued_at: number; device_signature: string; how: string }>();
  if (!row) throw problem("no-key");
  return json({
    fid: row.fid, key: row.key, issued: row.issued, signature: row.signature,
    deviceKey: row.device_key, deviceApproval: { issuedAt: row.issued_at, signature: row.device_signature },
    // How the network took the device key: "invite", "passkey", "admin" (a welcome-back link), or
    // "custody", an older member's custody address approval. Apps check none of
    // them against anyone else. `deviceApproval` stays in the answer: it's every device's approval, and older
    // iPhone builds need it (NetworkKeyApproval).
    how: row.how,
  });
}

/** PATCH /me. */
export async function updateProfile(context: Context, viewer: Viewer, request: Request) {
  const body = await readJSON(request);
  const displayName = field.text(body, "displayName", TEXT.displayName);
  const bio = field.text(body, "bio", TEXT.bio);
  // An uploaded picture's ID, or "farcaster" (a kept token) for the picture an older deploy copied in
  // (`farcaster_media`), or none where there's none: the way back from one they uploaded.
  const avatar = field.optionalString(body, "avatar", 100);
  if (avatar !== undefined && avatar !== "farcaster" && !(await ownAvatar(context, viewer.fid, avatar))) throw badRequest("That image isn't on this network.");

  const before = await memberRow(context, viewer.fid);
  const statements = [];
  if (displayName !== undefined) statements.push(context.db.prepare("UPDATE members SET display_name = ? WHERE fid = ?").bind(displayName.trim(), viewer.fid));
  if (bio !== undefined) statements.push(context.db.prepare("UPDATE members SET bio = ? WHERE fid = ?").bind(bio.trim(), viewer.fid));
  if (avatar === "farcaster") statements.push(context.db.prepare("UPDATE members SET avatar_media = NULL WHERE fid = ?").bind(viewer.fid));
  if (avatar !== undefined && avatar !== "farcaster") {
    statements.push(context.db.prepare("UPDATE members SET avatar_media = ? WHERE fid = ?").bind(avatar, viewer.fid));
  }
  if (statements.length) await context.db.batch(statements);
  // Everyone sees a member's picture small.
  if (avatar !== undefined && avatar !== "farcaster") makeSizesAhead(context, [avatar], "thumb");
  // A picture that was replaced goes.
  if (avatar !== undefined && before?.avatar_media) await collect(context);
  return json(memberJSON(context, (await memberRow(context, viewer.fid))!, false, await mediaLinks(context)));
}

function memberFid(text: string) {
  const fid = Number(text);
  if (!Number.isSafeInteger(fid) || fid < 1) throw problem("no-member");
  return fid;
}

/** PUT /mutes/{fid}. */
export async function mute(context: Context, viewer: Viewer, fidText: string) {
  const fid = memberFid(fidText);
  if (fid === viewer.fid) throw badRequest("You can't mute yourself.");
  if (!(await memberRow(context, fid))) throw problem("no-member");
  await context.db.prepare("INSERT INTO mutes (fid, muted) VALUES (?, ?) ON CONFLICT DO NOTHING").bind(viewer.fid, fid).run();
  return noContent();
}

/** DELETE /mutes/{fid}. */
export async function unmute(context: Context, viewer: Viewer, fidText: string) {
  await context.db.prepare("DELETE FROM mutes WHERE fid = ? AND muted = ?").bind(viewer.fid, memberFid(fidText)).run();
  return noContent();
}

/** POST /reports. */
export async function report(context: Context, viewer: Viewer, request: Request) {
  const body = await readJSON(request);
  const post = field.hex(body, "post", 20);
  const note = field.text(body, "note", TEXT.note) ?? "";
  await checkDaily(context, viewer.fid, "reports", "That's 20 reports today. The admin will see the ones you sent.");
  const row = await context.db.prepare("SELECT fid, parent, root FROM posts WHERE hash = ? AND deleted IS NULL").bind(post)
    .first<{ fid: number; parent: string | null; root: string | null }>();
  if (!row) throw notFound("That post isn't here.");
  await context.db.batch([
    context.db.prepare("INSERT INTO reports (post, post_fid, fid, note, created) VALUES (?, ?, ?, ?, ?)").bind(post, row.fid, viewer.fid, note.trim(), context.now),
    countDaily(context, viewer.fid, "reports"),
  ]);
  notifyReport(context, { fid: viewer.fid, post, thread: row.root ?? row.parent ?? post, note: note.trim() });
  return noContent();
}

/** POST /leave. Everything of yours goes, as when the admin removes someone, but an invite lets you in again. */
export async function leave(context: Context, viewer: Viewer) {
  if (viewer.fid === context.adminFid) throw new HttpError(403, "The person who runs this network can't leave it.");
  const row = await memberRow(context, viewer.fid);
  await context.db.batch(removalStatements(context, viewer.fid, { block: false, by: null, username: row?.username ?? null }));
  context.waitUntil(pokeLobby(context));
  context.waitUntil(sendOutbox(context));
  invalidateUsernames(context);
  await collect(context, viewer.fid);
  return noContent();
}
