import type { Account, AccountOptions, PasskeySubmission, PasskeyUseOptions } from "../../../src/protocol/api.ts";
import { toHex } from "../../../src/protocol/protobuf.ts";
import { usernameKey } from "../../../src/protocol/usernames.ts";
import { accountBase, deviceProof } from "./account.ts";
import type { SignInStart } from "./account.ts";
import { ApiError } from "./api.ts";
import type { Api } from "./api.ts";
import { newKey } from "./keys.ts";
import type { Key } from "./keys.ts";
import { ask, creationOptions, madeAnswer, requestOptions, signalUnknown, toBase64url, usedAnswer } from "./passkey.ts";
import type { Credentials } from "./passkey.ts";

/**
 * Joining and signing in with the one Fatline passkey (docs/NETWORK.md, Fatline passkeys), on a network
 * that says `fatlineAccount`. The passkey belongs to fatline.tech, not to this network, so someone who has
 * one must never be led into making another: once one is made or used here, everything after goes on with it.
 */

/** A device on its way in: the key it will keep, and what says whose it is, until the account is open. */
export interface Opening {
  device: Key;
  /** A Fatline passkey just made, and the username it was made with. */
  made?: { account: string; passkey: PasskeySubmission; username: string; rpId: string; id: string };
  /** The network's word that a passkey was used here in the last ten minutes. */
  joinPass?: string;
  /** They already had the passkey, so most likely the app too. */
  returning?: true;
}

/** Makes a Fatline passkey for someone new. Nothing is sent until `openWithFatline`. */
export async function makeFatlinePasskey(api: Api, credentials: Credentials | null, invite: string, typed: string, label: string): Promise<Opening> {
  const username = usernameKey(typed);
  const device = await newKey();
  const { data: asked } = await api.request<AccountOptions & { account: string }>("POST", "/accounts/options", { invite, username, fatline: true, deviceKey: toHex(device.publicKey) });
  const credential = await ask(credentials, (each) => each.create(creationOptions(asked)));
  const id = toBase64url((credential as unknown as { rawId: ArrayBuffer }).rawId);
  return { device, made: { account: asked.account, passkey: { ...madeAnswer(credential), ...(label ? { label } : {}) }, username, rpId: asked.rp.id, id } };
}

/** Whether `opening` can still open an account with no new Face ID, under any username. */
export const opens = (opening: Opening | undefined): opening is Opening => !!opening && (opening.joinPass !== undefined || opening.made !== undefined);

/**
 * Opens the account with a passkey made or used just now. Sent again after a lost answer, it's answered the
 * same. When it's refused, `opening` keeps only what can still be tried, so another username costs no second passkey.
 */
export async function openWithFatline(api: Api, host: string, invite: string, typed: string, opening: Opening, now?: Date): Promise<Account> {
  const { device, made, joinPass } = opening;
  const username = usernameKey(typed);
  const fatline = joinPass === undefined ? { account: made!.account, made: made!.passkey, ...(made!.username === username ? {} : { madeFor: made!.username }) } : { joinPass };
  try {
    const { data } = await api.request<Account>("POST", "/accounts", { ...(await accountBase(host, invite, username, device, now)), fatline });
    if (data.pq) device.pqOn = true;
    return data;
  } catch (error) {
    if (error instanceof ApiError) {
      if (error.joinPass) {
        opening.joinPass = error.joinPass;
        delete opening.made;
      } else if (["join-pass-expired", "fatline-made", "fatline-linked", "device-known"].includes(error.code)) {
        // The passkey is good, and this way in with it isn't: it has to be used again.
        delete opening.made;
        delete opening.joinPass;
      } else if (made && joinPass === undefined && (error.code === "passkey-refused" || error.code === "fatline-unknown")) {
        // No account was made for it, so it would sit beside the real one in every sheet from here on.
        delete opening.made;
        void signalUnknown(made.rpId, made.id);
      }
    }
    throw error;
  }
}

/** A device key and a challenge to use a Fatline passkey, asked ahead so a click goes straight to the prompt. */
export async function startFatline(api: Api, purpose: "join" | "signin" | "link", device?: Key): Promise<SignInStart> {
  device ??= await newKey();
  const { data } = await api.request<PasskeyUseOptions>("POST", "/fatline-account/options", { deviceKey: toHex(device.publicKey), purpose });
  return { device, options: data, asked: Date.now() };
}

type Conditional = { signal: AbortSignal; selected: () => void };

/** The browser's prompt, then `path` with its answer. A passkey nobody has any more is reported to the password manager, which hides it. */
async function answered<Answer>(api: Api, credentials: Credentials | null, host: string, start: SignInStart, path: string, conditional?: Conditional): Promise<Answer> {
  const passkey = usedAnswer(await ask(credentials, (each) => each.get({ ...requestOptions(start.options), ...(conditional ? { mediation: "conditional" as const, signal: conditional.signal } : {}) })));
  conditional?.signal.throwIfAborted();
  conditional?.selected();
  try {
    return (await api.request<Answer>("POST", path, { passkey, ...(await deviceProof(host, start.device, start.options.challenge)) })).data;
  } catch (error) {
    if (error instanceof ApiError && error.code === "fatline-unknown") void signalUnknown(start.options.rpId, passkey.id);
    throw error;
  }
}

/** Uses a Fatline passkey on an invite's page: `signedIn` for a member already, or what opens an account here, and what they're usually called. */
export async function checkFatline(api: Api, credentials: Credentials | null, host: string, start: SignInStart, conditional?: Conditional): Promise<{ signedIn: Account } | { name: string; opening: Opening }> {
  const data = await answered<{ signedIn: Account } | { name: string; joinPass: string }>(api, credentials, host, start, "/fatline-account/check", conditional);
  if (!("signedIn" in data)) return { name: data.name, opening: { device: start.device, joinPass: data.joinPass, returning: true } };
  if (data.signedIn.pq) start.device.pqOn = true;
  return data;
}

/** Signs a member in with their Fatline passkey, with no invite. */
export async function fatlineSignIn(api: Api, credentials: Credentials | null, host: string, start: SignInStart): Promise<Account> {
  const account = await answered<Account>(api, credentials, host, start, "/fatline-account/signin");
  if (account.pq) start.device.pqOn = true;
  return account;
}

/** A Fatline passkey made for a member who is signed in already, until the network has it: kept across tries, so none is made twice. */
export type Linking = { account: string; made: PasskeySubmission; rpId: string; id: string } | { joinPass: string };

/** Makes a Fatline passkey for the member signed in here, under their username. Nothing is sent until `linkMade`. */
export async function makeLinkPasskey(api: Api, credentials: Credentials | null, label: string): Promise<Linking> {
  const { data: asked } = await api.request<AccountOptions & { account: string }>("POST", "/fatline-account/link/options", {});
  const credential = await ask(credentials, (each) => each.create(creationOptions(asked)));
  const id = toBase64url((credential as unknown as { rawId: ArrayBuffer }).rawId);
  return { account: asked.account, made: { ...madeAnswer(credential), ...(label ? { label } : {}) }, rpId: asked.rp.id, id };
}

/**
 * Puts a passkey just made on the member. Answers null, or what to try again with when it didn't go through:
 * `again` to send, or nothing when the passkey itself is good and has to be used instead (`useToLink`).
 */
export async function linkMade(api: Api, linking: Linking): Promise<{ error: unknown; again?: Linking; exists: boolean } | null> {
  try {
    await api.request("POST", "/fatline-account/link", { fatline: "joinPass" in linking ? linking : { account: linking.account, made: linking.made } });
    return null;
  } catch (error) {
    if (!(error instanceof ApiError)) return { error, again: linking, exists: true };
    if (error.joinPass) return { error, again: { joinPass: error.joinPass }, exists: true };
    if (!("joinPass" in linking) && (error.code === "passkey-refused" || error.code === "fatline-unknown")) {
      // No account was made for it, so it would sit beside the real one in every sheet from here on.
      void signalUnknown(linking.rpId, linking.id);
      return { error, exists: false };
    }
    if (error.code === "join-pass-expired" || error.code === "fatline-made" || error.code === "fatline-linked") return { error, exists: true };
    return { error, again: linking, exists: true };
  }
}

/** Uses a Fatline passkey the member already has, and puts it on them here. `selected` runs once they gave one, before anything is sent. */
export async function useToLink(api: Api, credentials: Credentials | null, start: SignInStart, selected?: () => void): Promise<void> {
  const passkey = usedAnswer(await ask(credentials, (each) => each.get(requestOptions(start.options))));
  selected?.();
  try {
    await api.request("POST", "/fatline-account/link", { passkey });
  } catch (error) {
    if (error instanceof ApiError && error.code === "fatline-unknown") void signalUnknown(start.options.rpId, passkey.id);
    throw error;
  }
}
