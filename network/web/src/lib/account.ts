import type { Account, AccountOptions, AccountRequest, JoinRequest, JoinStatus, Passkey, PasskeyMakeOptions, PasskeySubmission, PasskeyUseOptions } from "../../../src/protocol/api.ts";
import { accountText, deviceText, networkKeyText, unixTime } from "../../../src/protocol/approvals.ts";
import { toHex } from "../../../src/protocol/protobuf.ts";
import { usernameKey } from "../../../src/protocol/usernames.ts";
import { ApiError } from "./api.ts";
import type { Api } from "./api.ts";
import { newKey, pqIdentity, signPqText, signText } from "./keys.ts";
import type { Key } from "./keys.ts";
import { ask, creationOptions, madeAnswer, requestOptions, signalUnknown, toBase64url, usedAnswer } from "./passkey.ts";
import type { Credentials } from "./passkey.ts";
import type { Identity } from "./signin.ts";

/**
 * Getting in with no phone (docs/NETWORK.md, Accounts and Passkeys): an invite opens an account and
 * its passkey in one request for a device key this browser makes, or a passkey or the admin's
 * welcome-back link lets a new device key in. Either way the browser then holds two keys of its own,
 * a device key for this network alone and a network key it approved, and joins and signs in as an app does.
 */

/** What every `POST /accounts` holds besides its passkey: who's joining, with which invite, signed by the device key they'll keep. */
export async function accountBase(host: string, invite: string, username: string, device: Key, now?: Date): Promise<Omit<AccountRequest, "passkey">> {
  const issued = unixTime(now);
  const pq = device.pqSeed ? await pqIdentity(device.pqSeed) : undefined;
  return {
    invite, username, deviceKey: toHex(device.publicKey), issued,
    signature: await signText(device, accountText(host, username, device.publicKey, issued)),
    ...(pq ? {
      devicePqKey: toHex(pq.publicKey),
      devicePqSignature: await signPqText(device.pqSeed!, accountText(host, username, device.publicKey, issued, pq.hash)),
    } : {}),
  };
}

/** A new device key's word that it's asking to be let in, over `request`: a welcome-back code, or the challenge a passkey answered. */
export async function deviceProof(host: string, device: Key, request: string) {
  const pq = device.pqSeed ? await pqIdentity(device.pqSeed) : undefined;
  return {
    deviceKey: toHex(device.publicKey), deviceSignature: await signText(device, deviceText(host, device.publicKey, request)),
    ...(pq ? {
      devicePqKey: toHex(pq.publicKey),
      devicePqSignature: await signPqText(device.pqSeed!, deviceText(host, device.publicKey, request, pq.hash)),
    } : {}),
  };
}

/** A passkey just made for an account here, and the device key it goes with, until the network has answered for it. */
export interface OwnOpening {
  made?: { device: Key; passkey: PasskeySubmission; rpId: string; id: string };
}

/**
 * Opens an account and its passkey in one request: asks `POST /accounts/options`, runs WebAuthn
 * `create`, then sends `POST /accounts` with a new device key and the passkey. `kept` holds them across tries:
 * after an answer that was lost, the same ones go again, and the network answers with the account it made. A
 * second passkey would only be told that the username is taken, by them.
 */
export async function openAccountWithPasskey(
  api: Api,
  credentials: Credentials | null,
  host: string,
  invite: string,
  typed: string,
  label: string,
  now?: Date,
  kept: OwnOpening = {},
): Promise<{ account: Account; device: Key }> {
  const username = usernameKey(typed);
  if (!kept.made) {
    const { data: asked } = await api.request<AccountOptions>("POST", "/accounts/options", { invite, username });
    const credential = await ask(credentials, (each) => each.create(creationOptions(asked)));
    const passkey: PasskeySubmission = { ...madeAnswer(credential), ...(label ? { label } : {}) };
    kept.made = { device: await newKey(), passkey, rpId: asked.rp.id, id: toBase64url((credential as unknown as { rawId: ArrayBuffer }).rawId) };
  }
  const { device, passkey, rpId, id } = kept.made;
  const request: AccountRequest = { ...(await accountBase(host, invite, username, device, now)), passkey };
  try {
    const { data } = await api.request<Account>("POST", "/accounts", request);
    if (data.pq) device.pqOn = true;
    return { account: data, device };
  } catch (error) {
    // Only these say no account was made for this passkey, so it would sit beside the real one. After anything
    // else there may be one, still being made as this was asked, and hiding its only passkey would lock them out.
    if (error instanceof ApiError && (error.status === 404 || error.code === "passkey-refused" || error.code.startsWith("username-"))) {
      delete kept.made;
      void signalUnknown(rpId, id);
    } else if (error instanceof ApiError && error.code === "device-known") delete kept.made;
    throw error;
  }
}

/**
 * Joins with a device the network already trusts: a network key (a new one unless `network` is given,
 * as when a join's answer was lost), approved by the device key, sent with no custody approval, and
 * `name`, what this browser calls itself, for its member's list of keys. The identity holds both keys,
 * ready to sign in.
 */
export async function joinWithDevice(api: Api, host: string, fid: number, device: Key, options: { network?: Key; name?: string; now?: Date } = {}): Promise<{ identity: Identity; status: JoinStatus }> {
  const network = options.network ?? (await newKey());
  const issued = unixTime(options.now);
  let devicePqKey: string | undefined;
  let networkPq: string | undefined;
  let pqSignature: string | undefined;
  if (device.pqSeed) {
    const devPq = await pqIdentity(device.pqSeed);
    devicePqKey = toHex(devPq.publicKey);
    const netHash = device.pqOn && network.pqSeed ? (await pqIdentity(network.pqSeed)).hash : undefined;
    if (netHash) networkPq = toHex(netHash);
    pqSignature = await signPqText(device.pqSeed, networkKeyText(host, fid, network.publicKey, issued, netHash));
  }
  const request: JoinRequest = {
    fid, deviceKey: toHex(device.publicKey), ...(devicePqKey ? { devicePqKey } : {}), networkKey: toHex(network.publicKey),
    networkApproval: {
      issued, signature: await signText(device, networkKeyText(host, fid, network.publicKey, issued)),
      ...(networkPq ? { pq: networkPq } : {}),
      ...(pqSignature ? { pqSignature } : {}),
    },
    ...(options.name ? { name: options.name.slice(0, 64) } : {}),
  };
  const { data } = await api.request<{ status: JoinStatus; pq?: true }>("POST", "/join", request);
  if (data.pq) network.pqOn = true;
  return { identity: { fid, host, network, device }, status: data.status };
}

/**
 * Opens a welcome-back link (docs/NETWORK.md, Welcome-back links) for a device key made before asking
 * (entry.ts keeps it), which signs the code. The network lets that key in as the link's member, and says
 * who that is. The same key asking again, after an answer was lost, gets the same answer.
 */
export async function openWelcomeBack(api: Api, host: string, code: string, device: Key): Promise<Account> {
  const { data } = await api.request<Account>("POST", "/welcome-back", { code, ...(await deviceProof(host, device, code)) });
  if (data.pq) device.pqOn = true;
  return data;
}

/** A device key and the passkey challenge made for it, asked ahead so a click goes straight to the browser's prompt. */
export interface SignInStart {
  device: Key;
  options: PasskeyUseOptions;
  /** When it was asked, in ms: a challenge lasts 5 minutes. */
  asked: number;
}

/** `device`, one kept from a sign-in whose answer was lost, asks again with the same key, so no second device is let in. */
export async function startPasskeySignIn(api: Api, device?: Key): Promise<SignInStart> {
  device ??= await newKey();
  const { data } = await api.request<PasskeyUseOptions>("POST", "/passkeys/signin/options", { deviceKey: toHex(device.publicKey) });
  return { device, options: data, asked: Date.now() };
}

/** Whether a start is still good to use: asked within 4 of the challenge's 5 minutes. */
export const fresh = (start: SignInStart | null | undefined, now = Date.now()): start is SignInStart => !!start && now - start.asked < 4 * 60_000;

/** Signs in with a passkey: the browser's prompt, then the network lets the start's device key in as the passkey's member. */
export async function passkeySignIn(api: Api, credentials: Credentials | null, host: string, start: SignInStart, conditional?: { signal: AbortSignal; selected: () => void }): Promise<{ account: Account; device: Key }> {
  const answer = usedAnswer(await ask(credentials, (each) => each.get({ ...requestOptions(start.options), ...(conditional ? { mediation: "conditional" as const, signal: conditional.signal } : {}) })));
  conditional?.signal.throwIfAborted();
  conditional?.selected();
  const { data } = await api.request<Account>("POST", "/passkeys/signin", { ...answer, ...(await deviceProof(host, start.device, start.options.challenge)) });
  if (data.pq) start.device.pqOn = true;
  return { account: data, device: start.device };
}

/**
 * The passkey's answer to `challenge`, as the link that hands it to the app that opened `/app-signin`.
 * It takes no `Api`, so it can't sign anyone in: only the app holds the device key the challenge is for.
 */
export async function answerForApp(credentials: Credentials | null, host: string, challenge: string): Promise<string> {
  const rpId = host.replace(/:\d+$/, "");
  const options = requestOptions({ challenge, rpId, userVerification: "required", timeout: 5 * 60_000 });
  const answer = usedAnswer(await ask(credentials, (each) => each.get(options)));
  return `fatline://signedin?${new URLSearchParams({ network: host, ...answer })}`;
}

/** The options for making a passkey, asked ahead so the click goes straight to the prompt. */
export const passkeyOptions = async (api: Api) => (await api.request<PasskeyMakeOptions>("POST", "/passkeys/options")).data;

/** Makes a passkey for the signed-in member, named for this browser, with options asked just now or ahead. */
export async function makePasskey(api: Api, credentials: Credentials | null, label: string, options?: PasskeyMakeOptions): Promise<Pick<Passkey, "id" | "added" | "label">> {
  const asked = options ?? (await passkeyOptions(api));
  const answer = madeAnswer(await ask(credentials, (each) => each.create(creationOptions(asked))));
  return (await api.request<Pick<Passkey, "id" | "added" | "label">>("POST", "/passkeys", { ...answer, label })).data;
}

