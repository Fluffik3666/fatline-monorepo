import { iphoneApp } from "./iphone.ts";
import type { AccountOptions, PasskeyMakeOptions, PasskeyUseOptions } from "../../../src/protocol/api.ts";
import { ApiError, Offline } from "./api.ts";
import { SCAN_ONLY_LINE } from "./names.ts";

/**
 * Passkeys in the browser (docs/NETWORK.md, Passkeys): the network's options arrive as JSON with bytes
 * as base64url, WebAuthn takes them as bytes, and its answers go back as base64url again. The
 * `navigator.credentials` call comes in as `Credentials`, so tests hand in a passkey kept in memory.
 */

/** The two calls of `navigator.credentials` a passkey needs. */
export interface Credentials {
  create(options: CredentialCreationOptions): Promise<Credential | null>;
  get(options: CredentialRequestOptions): Promise<Credential | null>;
}

/** This browser's own, or null where it has no WebAuthn at all. */
export function browserCredentials(): Credentials | null {
  if (typeof PublicKeyCredential === "undefined" || typeof navigator === "undefined" || !navigator.credentials) return null;
  return { create: (options) => navigator.credentials.create(options), get: (options) => navigator.credentials.get(options) };
}

export function toBase64url(bytes: ArrayBuffer | ArrayBufferView): string {
  const view = bytes instanceof ArrayBuffer ? new Uint8Array(bytes) : new Uint8Array(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  let text = "";
  for (const byte of view) text += String.fromCharCode(byte);
  return btoa(text).replaceAll("+", "-").replaceAll("/", "_").replace(/=+$/, "");
}

export function fromBase64url(text: string): Uint8Array<ArrayBuffer> {
  return Uint8Array.from(atob(text.replaceAll("-", "+").replaceAll("_", "/")), (character) => character.charCodeAt(0));
}

/** POST /passkeys/options or POST /accounts/options, as `navigator.credentials.create` takes it. */
export function creationOptions(asked: PasskeyMakeOptions | AccountOptions): CredentialCreationOptions {
  return {
    publicKey: {
      challenge: fromBase64url(asked.challenge),
      rp: asked.rp,
      user: { id: fromBase64url(asked.user.id), name: asked.user.name, displayName: asked.user.displayName },
      pubKeyCredParams: asked.pubKeyCredParams,
      ...("excludeCredentials" in asked && asked.excludeCredentials.length
        ? { excludeCredentials: asked.excludeCredentials.map((each) => ({ type: each.type, id: fromBase64url(each.id) })) }
        : {}),
      // `requireResidentKey` too, for browsers from before `residentKey`.
      authenticatorSelection: { ...asked.authenticatorSelection, requireResidentKey: true },
      attestation: asked.attestation,
      timeout: asked.timeout,
    },
  };
}

/** POST /passkeys/signin/options, as `navigator.credentials.get` takes it. It names no passkeys: the browser offers this address's. */
export function requestOptions(asked: PasskeyUseOptions): CredentialRequestOptions {
  return { publicKey: { challenge: fromBase64url(asked.challenge), rpId: asked.rpId, userVerification: asked.userVerification, timeout: asked.timeout } };
}

/** What POST /passkeys takes from `create`'s answer. */
export interface MadeAnswer {
  clientDataJSON: string;
  attestationObject: string;
}

/** What POST /passkeys/signin takes from `get`'s answer, before the device's own signature. */
export interface UsedAnswer {
  id: string;
  clientDataJSON: string;
  authenticatorData: string;
  signature: string;
}

type Answered = { rawId: ArrayBuffer; response: Record<string, unknown> };

/** Reads one of an answer's byte fields, which a browser gives as an ArrayBuffer. */
function bytesOf(response: Record<string, unknown>, name: string): string {
  const value = response[name];
  if (!(value instanceof ArrayBuffer) && !ArrayBuffer.isView(value)) throw new PasskeyTrouble("failed");
  return toBase64url(value);
}

export function madeAnswer(credential: Credential): MadeAnswer {
  const { response } = credential as unknown as Answered;
  return { clientDataJSON: bytesOf(response, "clientDataJSON"), attestationObject: bytesOf(response, "attestationObject") };
}

export function usedAnswer(credential: Credential): UsedAnswer {
  const { rawId, response } = credential as unknown as Answered;
  return {
    id: toBase64url(rawId), clientDataJSON: bytesOf(response, "clientDataJSON"), authenticatorData: bytesOf(response, "authenticatorData"), signature: bytesOf(response, "signature"),
  };
}

/**
 * What went wrong at the browser's end: it has no passkeys (`unsupported`), the person closed the
 * prompt or let it time out (`cancelled`), a passkey for this account is already on this device
 * (`exists`), or anything else (`failed`).
 */
export class PasskeyTrouble extends Error {
  immediateRefusal = false;
  readonly kind: "unsupported" | "cancelled" | "exists" | "failed";

  constructor(kind: PasskeyTrouble["kind"]) {
    super(kind);
    this.kind = kind;
  }
}

/** Runs one `create` or `get`, turning what the browser throws into a PasskeyTrouble. */
export async function ask(credentials: Credentials | null, call: (credentials: Credentials) => Promise<Credential | null>): Promise<Credential> {
  if (!credentials) throw new PasskeyTrouble("unsupported");
  const started = Date.now();
  let credential: Credential | null;
  try {
    credential = await call(credentials);
  } catch (error) {
    const name = error instanceof Error ? error.name : "";
    // NotAllowedError is a closed prompt, a timeout, or a browser that wants a click first: the person tries again.
    const trouble = new PasskeyTrouble(name === "NotAllowedError" || name === "AbortError" ? "cancelled" : name === "InvalidStateError" ? "exists" : name === "NotSupportedError" || name === "SecurityError" ? "unsupported" : "failed");
    trouble.immediateRefusal = Date.now() - started < 500 && (name === "NotAllowedError" || name === "SecurityError");
    throw trouble;
  }
  if (!credential) throw new PasskeyTrouble("cancelled");
  return credential;
}

/**
 * Tells the password manager that nobody has this passkey any more, so it stops offering it. Best effort:
 * a browser may not know the call, and a manager may ignore it, so nothing may depend on it.
 */
export async function signalUnknown(rpId: string, credentialId: string): Promise<void> {
  try {
    const signals = (globalThis as { PublicKeyCredential?: { signalUnknownCredential?: (options: { rpId: string; credentialId: string }) => Promise<void> } }).PublicKeyCredential;
    await signals?.signalUnknownCredential?.({ rpId, credentialId });
  } catch {
    // It stays in the list.
  }
}

/**
 * One plain sentence for what went wrong making (`make`) or using (`use`) a passkey, whether the
 * browser or the network said no.
 */
export function passkeyWords(error: unknown, during: "make" | "use"): string {
  if (error instanceof PasskeyTrouble) {
    if (error.kind === "unsupported") return during === "use" ? `This browser can't use passkeys. ${iphoneApp ? "Scan the code with Fatline on your iPhone instead." : "Try another one."}` : "This browser can't save passkeys.";
    if (error.kind === "cancelled") return during === "use" ? "No passkey was used. Try again when you're ready." : "No passkey was saved.";
    if (error.kind === "exists") return "This browser already has a passkey for your account.";
    return "Something went wrong with the passkey. Try again.";
  }
  if (error instanceof Offline) return "You're offline. Try again when you're back.";
  if (error instanceof ApiError) {
    if (error.code === "fatline-unknown") return "That passkey isn't in use any more. Create an account.";
    if (error.code === "fatline-not-member" || error.code === "old-passkeys-off") return error.message;
    if (error.status === 401) return during === "make" || /too long/i.test(error.message) ? "That took too long. Try again." : "That passkey didn't work here. Try again, or use another one.";
    if (error.status === 403 && during === "make" && error.code !== "pq-required") return SCAN_ONLY_LINE;
    if (error.status === 409) return error.code === "device-known" ? "Something went wrong. Try again." : error.code === "passkey-known" ? "That passkey is already saved here." : error.message;
    if (error.status === 429) return error.message;
    return error.message;
  }
  return "Something went wrong. Try again.";
}
