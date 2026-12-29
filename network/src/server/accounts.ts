import { accountText, FIRST_MEMBER_NUMBER, INVITE_CODE } from "../protocol/approvals.ts";
import { fromHex, toHex } from "../protocol/protobuf.ts";
import { hidesText } from "../protocol/text.ts";
import { usernameKey, usernameProblem } from "../protocol/usernames.ts";
import { accountSignatureIsValid } from "../protocol/verify.ts";
import { base64url } from "../protocol/base64url.ts";
import { challengeIn, verifyMadePasskey } from "../protocol/webauthn.ts";
import { pqUpdateRequired } from "./appversion.ts";
import { isAdminCode } from "./env.ts";
import type { Context } from "./env.ts";
import { createOptions, joining, joinProofIn, openWith, requireOn, sendOutbox, readJoinPass } from "./fatline-account.ts";
import { badRequest, field, HttpError, json, notFound, readJSON, refused } from "./http.ts";
import { GOOD_CODE, newDevicePQ } from "./join.ts";
import { deadInvite } from "./members.ts";
import { bytesField, CHALLENGE_LIFE, challengeExpires, challengeKey, checked, expected, isOurs, mint, notOver, rpId, TOO_LATE } from "./passkeys.ts";
import { notifyJoined } from "./push.ts";
import { logStatement, settings } from "./store.ts";

/**
 * Accounts a network keeps itself. An account is a username, a passkey, and a device key. Opening one takes a
 * good invite: the device asks `POST /accounts/options` for a passkey challenge, makes the passkey, and sends
 * both with its signed account request to `POST /accounts`, so the account and its passkey are made in one
 * batch. From there the device approves a network key and signs in as any member's does (join.ts).
 */

/** How far a device's clock may be from the server's when it opens an account. */
const ACCOUNT_WINDOW = 10 * 60;

/** The number this batch took: `next_member` is bumped first, so one less than it is nobody else's. */
const NUMBER = "(SELECT CAST(value AS INTEGER) - 1 FROM settings WHERE key = 'next_member')";
const NAME_FREE = "NOT EXISTS (SELECT 1 FROM members WHERE username = ?3 COLLATE NOCASE)";
const KEY_NEW = "NOT EXISTS (SELECT 1 FROM device_keys WHERE key = ?4)";
/** The member this batch made, if it made one. */
const MADE = `EXISTS (SELECT 1 FROM members WHERE fid = ${NUMBER} AND joined = ?2 AND username = ?3)`;
/**
 * An invite that can open an account: good, and not an older one an admin locked to one account
 * (`for_fid`). Nothing makes those now, but old ones may still be live, and one of them never lets anyone in.
 */
const OPEN_INVITE = `${GOOD_CODE} AND for_fid IS NULL`;

const USERNAME_WORDS: Record<NonNullable<ReturnType<typeof usernameProblem>> | "taken", string> = {
  empty: "Pick a username.",
  "too-long": "A username is at most 20 characters.",
  characters: "A username is letters, numbers and hyphens.",
  hyphen: "A username starts and ends with a letter or a number.",
  reserved: "That username isn't available.",
  taken: "That username is taken.",
};

/**
 * POST /accounts/options: `{ invite, username }`. Checks the invite and username, writes nothing,
 * and answers WebAuthn create options for making the new account's passkey in one step with `POST /accounts`.
 * With `fatline: true` and the `deviceKey` that will join, they're for a Fatline passkey, with its `account`.
 */
export async function openAccountOptions(context: Context, request: Request) {
  const body = await readJSON(request);
  const fatlineKey = body.fatline === true ? field.hex(body, "deviceKey", 32) : null;
  if (fatlineKey) requireOn(context);
  else notOver(context, 409);
  const invite = field.optionalString(body, "invite", 128);
  if (invite === undefined || !INVITE_CODE.test(invite)) throw notFound("That invite code isn't valid.");
  const typed = field.optionalString(body, "username", 64);
  if (typed === undefined) throw badRequest("username should be text.");
  const username = usernameKey(typed);
  const trouble = usernameProblem(username);
  if (trouble) throw new HttpError(400, USERNAME_WORDS[trouble], `username-${trouble}`);

  if (!isAdminCode(context, invite)) {
    if (!(await context.db.prepare(`SELECT 1 FROM invites WHERE ${OPEN_INVITE}`).bind(invite, context.now).first())) {
      throw await deadInvite(context, invite);
    }
  }
  if (await context.db.prepare("SELECT 1 FROM members WHERE username = ? COLLATE NOCASE").bind(username).first()) {
    throw new HttpError(409, USERNAME_WORDS.taken, "username-taken");
  }

  if (fatlineKey) return json(await createOptions(context, fatlineKey, username));

  // Random user handle: sign-in looks up the member by passkey ID, so no member number is reserved while Face ID runs.
  const userId = new Uint8Array(16);
  crypto.getRandomValues(userId);
  return json({
    challenge: base64url(await mint(context, "open", `${invite} ${username}`)),
    rp: { id: rpId(context), name: (await settings(context)).name },
    user: { id: base64url(userId), name: username, displayName: username },
    pubKeyCredParams: [{ type: "public-key", alg: -7 }],
    authenticatorSelection: { residentKey: "required", userVerification: "required" },
    attestation: "none",
    timeout: CHALLENGE_LIFE * 1000,
  });
}

interface VerifiedPasskey {
  id: string;
  publicKey: string;
  signCount: number;
  synced: number;
  label: string | null;
  challenge: Uint8Array;
}

async function verifyPasskey(context: Context, raw: unknown, invite: string, username: string): Promise<VerifiedPasskey> {
  if (typeof raw !== "object" || raw === null || Array.isArray(raw)) throw badRequest("passkey should be a JSON object.");
  const body = raw as Record<string, unknown>;
  const clientDataJSON = bytesField(body, "clientDataJSON", 4096);
  const attestationObject = bytesField(body, "attestationObject", 16 * 1024);
  const label = field.optionalString(body, "label", 64)?.trim() || null;
  if (label && hidesText(label)) throw badRequest("label should be one line of text.");
  const challenge = challengeIn(clientDataJSON);
  if (!(await isOurs(context, challenge, "open", `${invite} ${username}`))) throw new HttpError(401, TOO_LATE, "passkey-refused");
  const made = checked(() => verifyMadePasskey({ clientDataJSON, attestationObject }, expected(context, challenge!)));
  const id = base64url(made.id);
  if (await context.db.prepare("SELECT 1 FROM passkeys WHERE id = ?").bind(id).first()) {
    throw new HttpError(409, "That passkey is already in use here.", "passkey-known");
  }
  return { id, publicKey: toHex(made.publicKey), signCount: made.signCount, synced: made.synced ? 1 : 0, label, challenge: challenge! };
}

/** Whether a join sent again is by the member the device belongs to: a join pass names who used their passkey, and anything else was made with the device's key. */
async function theirs(context: Context, body: Record<string, unknown>, deviceKey: string, fatlineAccount: string | null): Promise<boolean> {
  if (body.fatline === undefined) return true;
  const { joinPass } = joinProofIn(body);
  if (joinPass === undefined) return true;
  const account = await readJoinPass(context, joinPass, deviceKey);
  return account !== null && account.networkId === fatlineAccount;
}

/**
 * POST /accounts: `{ invite, username, deviceKey, issued, signature, passkey }`, the signature the device key's
 * over `accountText`. In place of `passkey`, `fatline` joins with a Fatline passkey (fatline-account.ts), and
 * an error after one was made has a `joinPass`, to try again with. Answers `{ fid, username, role }`, 201, or 200 to the device that opened that
 * account already and asks again. The whole of it is one batch, so two requests at once for a name,
 * or for an invite's last use, make one account.
 */
export async function openAccount(context: Context, request: Request) {
  await pqUpdateRequired(context, request);
  const body = await readJSON(request, 64 * 1024);
  const invite = field.optionalString(body, "invite", 128);
  if (invite === undefined || !INVITE_CODE.test(invite)) throw notFound("That invite code isn't valid.");
  const typed = field.optionalString(body, "username", 64);
  if (typed === undefined) throw badRequest("username should be text.");
  const deviceKey = field.hex(body, "deviceKey", 32);
  const issued = field.integer(body, "issued");
  const signature = field.hex(body, "signature", 64);

  const username = usernameKey(typed);
  const trouble = usernameProblem(username);
  if (trouble) throw new HttpError(400, USERNAME_WORDS[trouble], `username-${trouble}`);
  if (Math.abs(context.now - issued) > ACCOUNT_WINDOW) throw new HttpError(401, "Your device's clock is off. Check the time and try again.");
  if (!accountSignatureIsValid(context.host, username, fromHex(deviceKey)!, issued, signature)) {
    throw new HttpError(401, "That signature doesn't check out.");
  }

  const known = await context.db
    .prepare(`SELECT d.how, d.revoked, d.pq, m.fid, m.username, m.role, m.fatline_account, EXISTS (SELECT 1 FROM blocks b WHERE b.fid = d.fid) AS blocked
      FROM device_keys d LEFT JOIN members m ON m.fid = d.fid WHERE d.key = ?`)
    .bind(deviceKey).first<{ how: string; revoked: number | null; pq: string | null; fid: number | null; username: string | null; role: string | null; fatline_account: string | null; blocked: number }>();
  if (known) {
    // The same device asking again for the account it opened: the answer it may never have got. Its
    // signature shows it holds the key, so this tells nobody anything that isn't theirs. With another
    // username it's still that account, under the first: someone who never heard they were in tried another.
    // A browser keeps its device key between tries, so a passkey used there has to be that member's own: the
    // next person at a shared one brings theirs, and gets a new key.
    if (known.how === "invite" && known.revoked === null && known.fid !== null && (await theirs(context, body, deviceKey, known.fatline_account))) {
      return json({ fid: known.fid, username: known.username, role: known.role, ...(known.pq ? { pq: true } : {}) });
    }
    // The admin removed whoever had this device, which blocks them until the admin says otherwise.
    if (known.blocked) throw refused();
    // A member's device already, or one that was signed out: it needs a new key for this network. One
    // whose account is gone starts again: its old row goes in the batch.
    if (known.fid !== null) throw new HttpError(409, "This device needs a new key for this network.", "device-known");
  }

  const devicePqHash = newDevicePQ(context, body, (hash) => accountText(context.host, username, fromHex(deviceKey)!, issued, hash));

  const opening = { invite, username, deviceKey, issued, signature, devicePqHash };
  if (body.fatline !== undefined) {
    requireOn(context);
    if (body.passkey !== undefined) throw badRequest("Send passkey or fatline.");
    const { networkId, joinPass } = await openWith(context, joinProofIn(body), deviceKey, username);
    try {
      return await makeAccount(context, opening, { networkId });
    } catch (error) {
      // The passkey is on their device now, so another username or invite mustn't need a second one.
      if (joinPass && error instanceof HttpError) throw new HttpError(error.status, error.message, error.code, { ...error.extra, joinPass });
      throw error;
    }
  }
  notOver(context, 409);
  if (body.passkey === undefined) throw badRequest("Open your invite link in Safari to join.");
  return makeAccount(context, opening, { passkey: await verifyPasskey(context, body.passkey, invite, username) });
}

interface Opening {
  invite: string;
  username: string;
  deviceKey: string;
  issued: number;
  signature: string;
  devicePqHash: string | null;
}

/** Makes the account, its device and its way back in, one of this network's own passkeys or a Fatline account, in one batch. */
async function makeAccount(context: Context, opening: Opening, way: { passkey: VerifiedPasskey; networkId?: undefined } | { networkId: string; passkey?: undefined }) {
  const { invite, username, deviceKey, issued, signature, devicePqHash } = opening;
  const { passkey, networkId } = way;
  const already = () => new HttpError(409, "You're already in this network. Sign in with your Fatline passkey.", "fatline-linked");
  const isHere = () => context.db.prepare("SELECT 1 FROM members WHERE fatline_account = ?").bind(networkId!).first();

  // The admin code, until someone uses it: whoever opens an account with it runs the network.
  const claiming = isAdminCode(context, invite);
  if (!claiming) {
    if (!(await context.db.prepare(`SELECT 1 FROM invites WHERE ${OPEN_INVITE}`).bind(invite, context.now).first())) throw await deadInvite(context, invite);
  }
  if (networkId && (await isHere())) throw already();
  const db = context.db;
  const first = String(FIRST_MEMBER_NUMBER + 1);
  // ?5 is what may be used once: the passkey's challenge, or the Fatline account's ID here.
  const unused = passkey ? "NOT EXISTS (SELECT 1 FROM used_signatures WHERE signature = ?5)" : "NOT EXISTS (SELECT 1 FROM members WHERE fatline_account = ?5)";
  const fatline = passkey ? "NULL" : "?5";
  const memberBindings = [invite, context.now, username, deviceKey, passkey ? challengeKey(passkey.challenge) : networkId];
  const keeping = (own: VerifiedPasskey) => [
    db.prepare(`INSERT INTO used_signatures (signature, expires) SELECT ?4, ?5 WHERE ${MADE} ON CONFLICT (signature) DO NOTHING`)
      .bind(invite, context.now, username, challengeKey(own.challenge), challengeExpires(own.challenge)),
    // No ON CONFLICT: a passkey ID clash rolls back the whole batch rather than leaving an account without one.
    db.prepare(`INSERT INTO passkeys (id, fid, public_key, sign_count, synced, label, added)
        SELECT ?4, ${NUMBER}, ?5, ?6, ?7, ?8, ?2 WHERE ${MADE}`)
      .bind(invite, context.now, username, own.id, own.publicKey, own.signCount, own.synced, own.label),
  ];
  const statements = [
    // What a device kept from an account that has since gone, and wasn't blocked.
    db.prepare(`DELETE FROM device_keys WHERE key = ?1 AND NOT EXISTS (SELECT 1 FROM members WHERE fid = device_keys.fid)
      AND NOT EXISTS (SELECT 1 FROM blocks WHERE fid = device_keys.fid)`).bind(deviceKey),
    db.prepare(`INSERT INTO settings (key, value) VALUES ('next_member', ?1)
      ON CONFLICT (key) DO UPDATE SET value = CAST(CAST(value AS INTEGER) + 1 AS TEXT)`).bind(first),
    claiming
      ? db.prepare(`INSERT INTO members (fid, identity, username, role, custody, joined, checked, fatline_account)
          SELECT ${NUMBER}, 'network', ?3, 'admin', '', ?2, ?2, ${fatline}
          WHERE NOT EXISTS (SELECT 1 FROM settings WHERE key = 'admin_fid') AND ${NAME_FREE} AND ${KEY_NEW} AND ${unused}`)
        .bind(...memberBindings)
      : db.prepare(`INSERT INTO members (fid, identity, username, role, custody, joined, checked, fatline_account)
          SELECT ${NUMBER}, 'network', ?3, 'member', '', ?2, ?2, ${fatline}
          WHERE EXISTS (SELECT 1 FROM invites WHERE ${OPEN_INVITE}) AND ${NAME_FREE} AND ${KEY_NEW} AND ${unused}`)
        .bind(...memberBindings),
    db.prepare(`INSERT INTO device_keys (key, fid, custody, issued_at, signature, added, how, pq)
        SELECT ?4, ${NUMBER}, '', ?5, ?6, ?2, 'invite', ?7 WHERE ${MADE}`)
      .bind(invite, context.now, username, deviceKey, issued, signature, devicePqHash),
    claiming
      ? db.prepare(`INSERT INTO settings (key, value) SELECT 'admin_fid', CAST(${NUMBER} AS TEXT) WHERE ${MADE}
          ON CONFLICT (key) DO NOTHING`).bind(invite, context.now, username)
      : db.prepare(`UPDATE invites SET used = used + 1, uses_left = CASE WHEN uses_left IS NULL THEN NULL ELSE uses_left - 1 END, used_by = ${NUMBER}
          WHERE ${OPEN_INVITE} AND ${MADE}`).bind(invite, context.now, username),
    ...(passkey ? keeping(passkey) : joining(context, networkId)),
  ];
  try {
    await db.batch(statements);
  } catch (error) {
    if (passkey && (await db.prepare("SELECT 1 FROM passkeys WHERE id = ?").bind(passkey.id).first())) {
      throw new HttpError(409, "That passkey is already in use here.", "passkey-known");
    }
    throw error;
  }

  const made = await db.prepare("SELECT m.fid, m.username, m.role, d.pq FROM device_keys d JOIN members m ON m.fid = d.fid WHERE d.key = ? AND d.how = 'invite'")
    .bind(deviceKey).first<{ fid: number; username: string; role: string; pq: string | null }>();
  if (!made) {
    // Nothing was made: someone took the name, the challenge was already spent, or the invite's last use went in between.
    if (await db.prepare("SELECT 1 FROM members WHERE username = ? COLLATE NOCASE").bind(username).first()) {
      throw new HttpError(409, USERNAME_WORDS.taken, "username-taken");
    }
    if (networkId && (await isHere())) throw already();
    if (passkey && (await db.prepare("SELECT 1 FROM used_signatures WHERE signature = ?").bind(challengeKey(passkey.challenge)).first())) {
      throw new HttpError(401, TOO_LATE, "passkey-refused");
    }
    if (claiming) throw new HttpError(400, "That invite code isn't valid any more.");
    throw await deadInvite(context, invite);
  }
  if (claiming) context.adminFid = made.fid;
  await logStatement(context, claiming ? made.fid : null, claiming ? "claimed with the admin code" : "joined with code", claiming ? { fid: made.fid } : { fid: made.fid, code: invite }).run();
  if (networkId) context.waitUntil(sendOutbox(context));
  if (!claiming) notifyJoined(context, made.fid, made.username);
  return json({ fid: made.fid, username: made.username, role: made.role, ...(made.pq ? { pq: true } : {}) }, 201);
}
