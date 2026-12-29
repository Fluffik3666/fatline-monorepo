import type { PqKeyAttachment, PqMoveAnswer, PqMoveRequest } from "../../../src/protocol/api.ts";
import { pqKeyText, unixTime } from "../../../src/protocol/approvals.ts";
import { toHex } from "../../../src/protocol/protobuf.ts";
import { joinWithDevice } from "./account.ts";
import { ApiError } from "./api.ts";
import type { Api } from "./api.ts";
import { newPqSeed, pqIdentity, signPqText, signText } from "./keys.ts";
import type { Key } from "./keys.ts";
import { openSession } from "./signin.ts";
import type { Identity } from "./signin.ts";
import type { Store } from "./store.ts";

/** What recovering a browser's network key needs: the network, where to keep things, and what this browser calls itself. */
export interface Door {
  api: Api;
  store: Store;
  host: string;
  /** What this browser calls itself, "Chrome on Mac", sent with its join as `name`. */
  name: string;
}

const code = (error: unknown) => (error instanceof ApiError ? error.code : "");
const signedOut = (error: unknown) =>
  error instanceof ApiError && error.code === "signed-out" && /isn't signed in to that account|doesn't know that device/.test(error.message);

/**
 * A browser whose network key the network no longer takes, but which holds a device key of its own:
 * a new network key, joined and signed in (`rejoined`). `refused` only when the network itself says
 * the device is done (signed out, refused); anything else (offline, a 429, a page in front of the
 * network) is `unreachable`, and the keys are kept to try again.
 */
export async function recover(door: Door, identity: Identity): Promise<{ result: "rejoined"; identity: Identity } | { result: "refused" | "unreachable" }> {
  const device = identity.device;
  if (!device) return { result: "refused" };
  try {
    const { identity: joined, status } = await joinWithDevice(door.api, door.host, identity.fid, device, { name: door.name });
    if (status === "refused") return { result: "refused" };
    const standing = await openSession(door.api, door.store, joined);
    if (standing === "refused") return { result: "refused" };
    await door.store.set("identity", joined);
    return standing === "approved" ? { result: "rejoined", identity: joined } : { result: "unreachable" };
  } catch (error) {
    return code(error) === "refused" || code(error) === "pq-required" || signedOut(error) ? { result: "refused" } : { result: "unreachable" };
  }
}

/** Whether this browser still needs to attach an ML-DSA-65 key to its network key or its own device key. */
export function needsPqMove(identity: Identity): boolean {
  return !identity.network.pqOn || (!!identity.device && !identity.device.pqOn);
}

async function pqAttachment(host: string, key: Key, issued: number): Promise<PqKeyAttachment> {
  const seed = key.pqSeed!;
  const { publicKey, hash } = await pqIdentity(seed);
  const text = pqKeyText(host, key.publicKey, hash, issued);
  const [signature, pqSignature] = await Promise.all([signText(key, text), signPqText(seed, text)]);
  return { pqKey: toHex(publicKey), signature, pqSignature };
}

export type PqMoveResult = "done" | "moved" | "unsupported" | "conflict" | "failed";

/**
 * Moves a browser that joined before ML-DSA onto it via `POST /me/pq` on its current session:
 * generates and saves any missing seeds before sending, attaches the network key and (when this
 * browser holds its own device key, not a scan-linked browser) the device key, and records the
 * server's answer. `404` (an older server) and `409 pq-set` stop for this launch.
 */
export async function movePq(api: Api, store: Store, identity: Identity, now?: Date): Promise<{ result: PqMoveResult; identity: Identity }> {
  if (!needsPqMove(identity)) return { result: "done", identity };
  let seeded = false;
  if (!identity.network.pqSeed) {
    identity.network.pqSeed = newPqSeed();
    seeded = true;
  }
  if (identity.device && !identity.device.pqSeed) {
    identity.device.pqSeed = newPqSeed();
    seeded = true;
  }
  if (seeded) await store.set("identity", identity);

  const issued = unixTime(now);
  const network = await pqAttachment(identity.host, identity.network, issued);
  const device = identity.device ? await pqAttachment(identity.host, identity.device, issued) : undefined;
  const body: PqMoveRequest = { issued, network, ...(device ? { device } : {}) };

  try {
    const { data } = await api.request<PqMoveAnswer>("POST", "/me/pq", body);
    if (data.network) identity.network.pqOn = true;
    if (data.device && identity.device) identity.device.pqOn = true;
    await store.set("identity", identity);
    return { result: "moved", identity };
  } catch (error) {
    if (error instanceof ApiError && error.status === 404) return { result: "unsupported", identity };
    if (error instanceof ApiError && error.status === 409 && error.code === "pq-set") {
      console.error(error);
      return { result: "conflict", identity };
    }
    return { result: "failed", identity };
  }
}
