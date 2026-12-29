import { deviceText } from "../protocol/approvals.ts";
import { fromHex } from "../protocol/protobuf.ts";
import { hidesText } from "../protocol/text.ts";
import { deviceSignatureIsValid } from "../protocol/verify.ts";
import { challengeIn } from "../protocol/webauthn.ts";
import { pqUpdateRequired } from "./appversion.ts";
import { fatlineAccountOn, oldPasskeysOff } from "./env.ts";
import type { Context, Viewer } from "./env.ts";
import { badRequest, base64url, field, fromBase64url, HttpError, json, noContent, notFound, readJSON, sha256Hex } from "./http.ts";
import { displayUsername } from "./identity.ts";
import { bearer, liveDevices, MAX_DEVICES, newDevicePQ } from "./join.ts";
import { bytesField, REFUSED, TOO_LATE } from "./passkeys.ts";
import { notifyNewDevice } from "./push.ts";
import { sameBytes, seal } from "./seal.ts";
import { memberRow, settings } from "./store.ts";

/**
 * The Fatline passkey: one for every network on fatline.tech (docs/NETWORK.md, Fatline passkeys). It belongs
 * to the account service, which this network reaches over the `ACCOUNT` binding and which checks every
 * answer. The network learns one thing, an ID made for this member on this network alone
 * (`members.fatline_account`), and never stores or logs the passkey's own ID or its user handle, which are
 * the same everywhere.
 *
 * Everything the network can check itself, it checks before asking, so a bad request spends no pass and
 * no challenge.
 */

/** What the account service answers with about whoever used their passkey: their ID here, and what they're usually called. */
export interface Account {
  networkId: string;
  name: string;
}

type Purpose = "signin" | "join" | "link";
interface Made { clientDataJSON: string; attestationObject: string; label?: string }
interface Used { id: string; clientDataJSON: string; authenticatorData: string; signature: string }

/** The account service's `Networks` entrypoint. Its device keys have no `0x`. An error's message is one of its codes. */
export interface AccountNetworks {
  createOptions(deviceKey: string, username: string): Promise<Record<string, unknown>>;
  create(deviceKey: string, account: string, username: string, made: Made): Promise<Account>;
  getOptions(deviceKey: string, purpose: Purpose): Promise<Record<string, unknown>>;
  use(deviceKey: string, purpose: Purpose, used: Used): Promise<Account>;
  redeem(deviceKey: string, pass: string, purpose: Purpose): Promise<Account>;
  joined(networkId: string, name: string): Promise<void>;
  /** They left at `since`: a passkey used after that still counts for joining again. */
  left(networkId: string, since: number): Promise<void>;
}

const JOIN_PASS_LIFE = 10 * 60;
/** How long a `joined` the account service hasn't taken is worth retrying: it needs the passkey used within a day. */
const JOINED_LIFE = 24 * 60 * 60;
const PASS = /^[A-Za-z0-9_-]{22}$/;
const ACCOUNT_ID = /^[A-Za-z0-9_-]{22}$/;

const bare = (deviceKey: string) => deviceKey.replace(/^0x/, "");

export function requireOn(context: Context) {
  if (!fatlineAccountOn(context.env)) throw new HttpError(404, "This network doesn't use Fatline passkeys.", "fatline-account-off");
}

/** Asks the account service, and puts its codes in this network's words. Anything but a code is an outage. */
async function ask<Result>(context: Context, run: (account: AccountNetworks) => Promise<Result>): Promise<Result> {
  try {
    return await run(context.env.ACCOUNT!);
  } catch (error) {
    const code = error instanceof Error ? error.message : "";
    if (code === "too-late") throw new HttpError(401, TOO_LATE, "passkey-refused");
    if (code === "refused") throw new HttpError(401, REFUSED, "passkey-refused");
    if (code === "unknown") throw new HttpError(401, REFUSED, "fatline-unknown");
    if (code === "copied") throw new HttpError(401, "That passkey was copied. Remove it and make a new one.", "passkey-copied");
    if (code === "made") throw new HttpError(409, "Your passkey is ready. Sign in with it.", "fatline-made");
    console.error("the account service failed", code);
    throw new HttpError(503, "Signing in with your Fatline passkey isn't working right now. Try again in a minute.", "fatline-account-down");
  }
}

function objectField(body: Record<string, unknown>, name: string): Record<string, unknown> {
  const value = body[name];
  if (typeof value !== "object" || value === null || Array.isArray(value)) throw badRequest(`${name} should be a JSON object.`);
  return value as Record<string, unknown>;
}

/** A passkey's answer from `get`, with nothing else the sender put beside it. */
function usedIn(body: Record<string, unknown>) {
  const passkey = objectField(body, "passkey");
  const clientDataJSON = bytesField(passkey, "clientDataJSON", 4096);
  const used: Used = {
    id: base64url(bytesField(passkey, "id", 1023)),
    clientDataJSON: base64url(clientDataJSON),
    authenticatorData: base64url(bytesField(passkey, "authenticatorData", 1024)),
    signature: base64url(bytesField(passkey, "signature", 256)),
  };
  const challenge = challengeIn(clientDataJSON);
  if (!challenge) throw new HttpError(401, TOO_LATE, "passkey-refused");
  return { used, challenge: base64url(challenge) };
}

/** The passkey's answer or the app's pass, whichever was sent: what a device key signs with it, and how to ask who it's for. */
function proofIn(body: Record<string, unknown>, purpose: Purpose) {
  if ((body.passkey === undefined) === (body.pass === undefined)) throw badRequest("Send a passkey or a pass.");
  if (body.pass !== undefined) {
    const pass = body.pass;
    if (typeof pass !== "string" || !PASS.test(pass)) throw new HttpError(401, TOO_LATE, "passkey-refused");
    return { request: pass, who: (context: Context, deviceKey: string) => ask(context, (account) => account.redeem(bare(deviceKey), pass, purpose)) };
  }
  const { used, challenge } = usedIn(body);
  return { request: challenge, who: (context: Context, deviceKey: string) => ask(context, (account) => account.use(bare(deviceKey), purpose, used)) };
}

// MARK: Joining, for accounts.ts

/** What a page needs to make a Fatline passkey for someone joining as `username`. Writes nothing. */
export const createOptions = (context: Context, deviceKey: string, username: string) =>
  ask(context, (account) => account.createOptions(bare(deviceKey), username));

/**
 * `POST /accounts`' `fatline`: `{ account, made, madeFor? }`, a Fatline passkey just made and the username it was
 * made with, when that's not the one wanted now, or `{ joinPass }`, from one
 * already used here. Reads it only; `openWith` asks the account service.
 */
export function joinProofIn(body: Record<string, unknown>) {
  const sent = objectField(body, "fatline");
  if ((sent.made === undefined) === (sent.joinPass === undefined)) throw badRequest("fatline should have made or joinPass.");
  if (sent.joinPass !== undefined) return { joinPass: sent.joinPass };
  const made = objectField(sent, "made");
  if (typeof sent.account !== "string" || !ACCOUNT_ID.test(sent.account)) throw badRequest("fatline.account isn't an account.");
  const madeFor = field.optionalString(sent, "madeFor", 64);
  const label = field.optionalString(made, "label", 64)?.trim() || undefined;
  if (label && hidesText(label)) throw badRequest("label should be one line of text.");
  return {
    account: sent.account,
    madeFor,
    made: {
      clientDataJSON: base64url(bytesField(made, "clientDataJSON", 4096)),
      attestationObject: base64url(bytesField(made, "attestationObject", 16 * 1024)),
      ...(label ? { label } : {}),
    } satisfies Made,
  };
}

/** Who is joining with `proof`, and for a passkey just made, a join pass in case the username or the invite doesn't work out. */
export async function openWith(context: Context, proof: ReturnType<typeof joinProofIn>, deviceKey: string, username: string): Promise<{ networkId: string; joinPass?: string }> {
  if (proof.made) {
    const { account: id, made, madeFor = username } = proof;
    const account = await ask(context, (service) => service.create(bare(deviceKey), id, madeFor, made));
    return { networkId: account.networkId, joinPass: await makeJoinPass(context, account, deviceKey) };
  }
  const account = await readJoinPass(context, proof.joinPass, deviceKey);
  if (!account) throw new HttpError(401, TOO_LATE, "join-pass-expired");
  return { networkId: account.networkId };
}

const joinPassSeal = (context: Context, body: Uint8Array) => seal(context, "fatline join pass", body);

/**
 * Says for ten minutes that whoever holds `deviceKey` used this account's passkey here, so a username that's
 * taken costs no second Face ID. The network keeps nothing: it's sealed, and good only from that device.
 */
async function makeJoinPass(context: Context, account: Account, deviceKey: string): Promise<string> {
  const body = new TextEncoder().encode(JSON.stringify([account.networkId, account.name, deviceKey, context.now + JOIN_PASS_LIFE]));
  return `${base64url(body)}.${base64url(await joinPassSeal(context, body))}`;
}

export async function readJoinPass(context: Context, pass: unknown, deviceKey: string): Promise<Account | null> {
  const parts = typeof pass === "string" && pass.length <= 1024 ? pass.split(".") : [];
  const body = parts.length === 2 ? fromBase64url(parts[0]!) : null;
  const mac = parts.length === 2 ? fromBase64url(parts[1]!) : null;
  if (!body || !mac || !sameBytes(mac, await joinPassSeal(context, body))) return null;
  const [networkId, name, forKey, expires] = JSON.parse(new TextDecoder().decode(body)) as [string, string, string, number];
  return forKey === deviceKey && expires >= context.now ? { networkId, name } : null;
}

// MARK: Routes

/** POST /fatline-account/options: `{ deviceKey, purpose }`. What a page needs to use a Fatline passkey here, as WebAuthn's `get` takes it. */
export async function options(context: Context, request: Request) {
  requireOn(context);
  const body = await readJSON(request);
  const deviceKey = field.hex(body, "deviceKey", 32);
  const purpose = body.purpose;
  if (purpose !== "signin" && purpose !== "join" && purpose !== "link") throw badRequest("purpose should be signin, join or link.");
  return json(await ask(context, (account) => account.getOptions(bare(deviceKey), purpose)));
}

/** A new device and proof of whose it is: what it sent, checked as far as the network can, then who the account service says it is. */
async function newDevice(context: Context, request: Request, purpose: "signin" | "join") {
  requireOn(context);
  await pqUpdateRequired(context, request);
  const body = await readJSON(request, 64 * 1024);
  const deviceKey = field.hex(body, "deviceKey", 32);
  const signature = field.hex(body, "deviceSignature", 64);
  const proof = proofIn(body, purpose);
  const key = fromHex(deviceKey)!;
  if (!deviceSignatureIsValid(context.host, key, proof.request, signature)) throw new HttpError(401, "That signature doesn't check out.", "device-refused");
  const known = await context.db.prepare("SELECT fid, revoked, pq FROM device_keys WHERE key = ?").bind(deviceKey)
    .first<{ fid: number; revoked: number | null; pq: string | null }>();
  if (known && known.revoked !== null) throw deviceKnown();
  const pq = known ? known.pq : newDevicePQ(context, body, (hash) => deviceText(context.host, key, proof.request, hash));
  const account = await proof.who(context, deviceKey);
  return { deviceKey, signature, known, pq, account };
}

const deviceKnown = () => new HttpError(409, "This device needs a new key for this network.", "device-known");

/** Lets the device in as the member with this account, or answers null when nobody here has it. */
async function letIn(context: Context, { deviceKey, signature, known, pq, account }: Awaited<ReturnType<typeof newDevice>>) {
  const member = await context.db.prepare("SELECT fid, username FROM members WHERE fatline_account = ?").bind(account.networkId)
    .first<{ fid: number; username: string | null }>();
  if (!member) return null;
  if (known && known.fid !== member.fid) throw deviceKnown();
  if (!known) {
    // The admin is never shut out by the device limit, since only the admin could let them back in.
    if (member.fid !== context.adminFid && (await liveDevices(context, member.fid)) >= MAX_DEVICES) {
      throw new HttpError(429, "This account has too many devices on this network. The admin can sign you out everywhere, so you can start again.");
    }
    // Only while the account is still theirs: signing out everywhere takes it, and wins over a sign-in already under way.
    const { meta } = await context.db.prepare(`INSERT INTO device_keys (key, fid, custody, issued_at, signature, added, how, pq)
        SELECT ?1, fid, '', ?2, ?3, ?2, 'fatline', ?4 FROM members WHERE fid = ?5 AND fatline_account = ?6
          AND NOT EXISTS (SELECT 1 FROM blocks WHERE blocks.fid = members.fid) ON CONFLICT (key) DO NOTHING`)
      .bind(deviceKey, context.now, signature, pq, member.fid, account.networkId).run();
    if (meta.changes === 0) throw new HttpError(401, TOO_LATE, "sign-in-refused");
    notifyNewDevice(context, member.fid);
  }
  // Again each time, so one the service missed, or a network renamed since, comes right.
  context.waitUntil(tellJoined(context, account.networkId));
  return { fid: member.fid, username: displayUsername(member.fid, member.username), role: context.adminFid === member.fid ? "admin" : "member", ...(pq !== null ? { pq: true } : {}) };
}

/**
 * POST /fatline-account/check: `{ passkey | pass, deviceKey, deviceSignature }`, from someone with an invite and
 * a Fatline passkey. A member already is signed in: `{ signedIn: { fid, username, role } }`. Anyone else gets
 * `{ name, joinPass }`, and opens an account with it (`POST /accounts`).
 */
export async function check(context: Context, request: Request) {
  const device = await newDevice(context, request, "join");
  const signedIn = await letIn(context, device);
  if (signedIn) return json({ signedIn });
  return json({ name: device.account.name, joinPass: await makeJoinPass(context, device.account, device.deviceKey) });
}

/**
 * POST /fatline-account/signin: `{ passkey | pass, deviceKey, deviceSignature }`, the signature the device key's
 * own over `deviceText` with the challenge or the pass as its request. Answers `{ fid, username, role }`, as
 * `/passkeys/signin` does, and the device joins as any does.
 */
export async function signIn(context: Context, request: Request) {
  const device = await newDevice(context, request, "signin");
  const signedIn = await letIn(context, device);
  if (signedIn) return json(signedIn);
  const { networkId } = device.account;
  // On their list but not here: the list is behind. As of just before this, so the passkey they used now can still join.
  context.waitUntil(context.env.ACCOUNT!.left(networkId, context.now - 1).catch(() => {}));
  const { name } = await settings(context);
  // A member from before may not have set theirs up yet, and an invite would make them a second account.
  const words = oldPasskeysOff(context.env) ? `That passkey isn't in ${name} yet. Open your invite link.` : `That passkey isn't set up in ${name} yet. Use your older one, or open your invite link.`;
  throw new HttpError(401, words, "fatline-not-member");
}

/** What a member's new Fatline passkey is saved as: their username here, or a stand-in for the few with none. */
const passkeyName = (fid: number, username?: string | null) => username ?? `member-${fid}`;

const alreadyLinked = () => new HttpError(409, "Your Fatline passkey is already set up here.", "fatline-linked");

/** The live device key behind the member's session, which signs them in here, or a 401. */
async function ownDevice(context: Context, viewer: Viewer): Promise<string> {
  const device = await context.db.prepare(`SELECT d.key FROM network_keys n JOIN device_keys d ON d.key = n.device_key AND d.fid = n.fid
      WHERE n.key = ? AND n.fid = ? AND n.revoked IS NULL AND d.revoked IS NULL`).bind(viewer.networkKey, viewer.fid).first<{ key: string }>();
  if (!device) throw new HttpError(401, "Sign in to this network again.");
  return device.key;
}

/**
 * POST /fatline-account/link/options: for a signed-in member with no Fatline passkey, back by a welcome-back
 * link: what a page needs to make one with their username here, with its `account`. Writes nothing.
 */
export async function linkOptions(context: Context, viewer: Viewer) {
  requireOn(context);
  if (viewer.browser) throw new HttpError(403, "Use Fatline on your phone to set up your passkey.", "forbidden");
  const member = await memberRow(context, viewer.fid);
  if (member?.fatline_account != null) throw alreadyLinked();
  return json(await createOptions(context, await ownDevice(context, viewer), passkeyName(viewer.fid, member?.username)));
}

/**
 * POST /fatline-account/link: `{ passkey | pass | fatline }`, from a signed-in member, for the key of the device
 * they're on. `fatline` is one just made, as `POST /accounts` takes it, and an error after that has a `joinPass`
 * to try again with. Their Fatline passkey signs them in here from then on. It never replaces one they have.
 */
export async function link(context: Context, viewer: Viewer, request: Request) {
  requireOn(context);
  if (viewer.browser) throw new HttpError(403, "Use Fatline on your phone to set up your passkey.", "forbidden");
  const token = bearer(request);
  if (!token) throw new HttpError(401, "Sign in to this network again.");
  const body = await readJSON(request, 64 * 1024);
  if (body.fatline !== undefined && (body.passkey !== undefined || body.pass !== undefined)) throw badRequest("Send a passkey, a pass or fatline.");
  const making = body.fatline === undefined ? null : joinProofIn(body);
  const using = making ? null : proofIn(body, "link");
  const member = await memberRow(context, viewer.fid);
  if (member?.fatline_account != null) throw alreadyLinked();
  const deviceKey = await ownDevice(context, viewer);
  if (using) {
    const { networkId } = await using.who(context, deviceKey);
    return linkAs(context, viewer, networkId, deviceKey, token);
  }
  const { networkId, joinPass } = await openWith(context, making!, deviceKey, passkeyName(viewer.fid, member?.username));
  try {
    return await linkAs(context, viewer, networkId, deviceKey, token);
  } catch (error) {
    // The passkey is on their device now, so trying again mustn't need a second one.
    if (joinPass && error instanceof HttpError) throw new HttpError(error.status, error.message, error.code, { ...error.extra, joinPass });
    throw error;
  }
}

/** Puts the account on the member, if they still have none and the session and device it came from are still good. */
async function linkAs(context: Context, viewer: Viewer, networkId: string, deviceKey: string, token: string) {
  // The session and its device again in the write: signing out everywhere wins over a link already under way.
  const [set] = await context.db.batch([
    context.db.prepare(`UPDATE members SET fatline_account = ?1 WHERE fid = ?2 AND fatline_account IS NULL
        AND NOT EXISTS (SELECT 1 FROM members WHERE fatline_account = ?1)
        AND EXISTS (SELECT 1 FROM sessions s JOIN network_keys n ON n.key = s.network_key JOIN device_keys d ON d.key = n.device_key
          WHERE s.token = ?3 AND s.fid = ?2 AND s.expires > ?4 AND n.fid = ?2 AND n.key = ?5 AND n.revoked IS NULL AND n.label IS NULL
            AND d.key = ?6 AND d.revoked IS NULL)`)
      .bind(networkId, viewer.fid, await sha256Hex(token), context.now, viewer.networkKey, deviceKey),
    ...joining(context, networkId),
  ]);
  if (set!.meta.changes === 0) {
    if ((await memberRow(context, viewer.fid))?.fatline_account != null) throw alreadyLinked();
    if (await context.db.prepare("SELECT 1 FROM members WHERE fatline_account = ?").bind(networkId).first()) {
      throw new HttpError(409, "That Fatline passkey belongs to someone else here.", "fatline-linked");
    }
    throw new HttpError(401, "Sign in to this network again.");
  }
  context.waitUntil(sendOutbox(context));
  return json({ fatlineLinked: true });
}

/**
 * DELETE /fatline-account/link: takes the Fatline passkey off the member's account here, so one that someone
 * else set up on their phone can go, and theirs can take its place. Devices it let in stay signed in.
 */
export async function unlink(context: Context, viewer: Viewer) {
  requireOn(context);
  if (viewer.browser) throw new HttpError(403, "Use Fatline on your phone to change your passkey.", "forbidden");
  const results = await context.db.batch(unlinking(context, viewer.fid));
  if (results.at(-1)!.meta.changes === 0) throw notFound("No Fatline passkey is set up here.");
  context.waitUntil(sendOutbox(context));
  return noContent();
}

// MARK: Telling the account service who is here

/** Says `networkId` joined, for the batch that made them a member or linked them: nothing if it didn't. */
export function joining(context: Context, networkId: string): D1PreparedStatement[] {
  const here = "EXISTS (SELECT 1 FROM members WHERE fatline_account = ?1)";
  return [
    context.db.prepare(`DELETE FROM fatline_outbox WHERE network_id = ?1 AND action = 'left' AND ${here}`).bind(networkId),
    context.db.prepare(`INSERT INTO fatline_outbox (network_id, action, added) SELECT ?1, 'joined', ?2 WHERE ${here}
        ON CONFLICT (network_id, action) DO UPDATE SET added = excluded.added`).bind(networkId, context.now),
  ];
}

/** Takes a member's Fatline account off them, and says they left. Runs before anything deletes the member. */
export function unlinking(context: Context, fid: number): D1PreparedStatement[] {
  const db = context.db;
  return [
    db.prepare("DELETE FROM fatline_outbox WHERE action = 'joined' AND network_id = (SELECT fatline_account FROM members WHERE fid = ?)").bind(fid),
    db.prepare(`INSERT INTO fatline_outbox (network_id, action, added) SELECT fatline_account, 'left', ? FROM members
        WHERE fid = ? AND fatline_account IS NOT NULL ON CONFLICT (network_id, action) DO UPDATE SET added = excluded.added`).bind(context.now, fid),
    db.prepare("UPDATE members SET fatline_account = NULL WHERE fid = ? AND fatline_account IS NOT NULL").bind(fid),
  ];
}

const tellJoined = async (context: Context, networkId: string) =>
  context.env.ACCOUNT!.joined(networkId, (await settings(context)).name).catch(() => {});

/**
 * Tells the account service who joined and left since it last heard, right after each and again every hour
 * until it has. It goes on with FATLINE_ACCOUNT off, so someone who leaves then still goes from their list.
 */
export async function sendOutbox(context: Context, sweep = false) {
  const account = context.env.ACCOUNT;
  if (!account) return;
  const { db } = context;
  if (sweep) await db.prepare("DELETE FROM fatline_outbox WHERE action = 'joined' AND added < ?").bind(context.now - JOINED_LIFE).run();
  const rows = (await db.prepare("SELECT network_id, action, added FROM fatline_outbox ORDER BY added LIMIT 50").all<{ network_id: string; action: string; added: number }>()).results;
  for (const row of rows) {
    try {
      if (row.action === "left") await account.left(row.network_id, row.added);
      else await account.joined(row.network_id, (await settings(context)).name);
    } catch {
      continue;
    }
    // By `added` too, so a newer one written meanwhile stays.
    await db.prepare("DELETE FROM fatline_outbox WHERE network_id = ? AND action = ? AND added = ?").bind(row.network_id, row.action, row.added).run();
    // They may have joined again while that was on its way, which took it off their list: say so after it.
    if (row.action === "left" && (await db.prepare("SELECT 1 FROM members WHERE fatline_account = ?").bind(row.network_id).first())) {
      await db.batch(joining(context, row.network_id));
      rows.push({ network_id: row.network_id, action: "joined", added: context.now });
    }
  }
}
