import assert from "node:assert/strict";
import { before, describe, test } from "node:test";
import { NetworkClient } from "../client/client.ts";
import { ADMIN_CODE } from "../client/local.ts";
import { SoftPasskey } from "../client/passkey.ts";
import type { MyKey, NetworkInfo } from "../src/protocol/api.ts";
import { toHex } from "../src/protocol/protobuf.ts";
import { joinWithDevice, openAccountWithPasskey, openWelcomeBack, passkeySignIn, startPasskeySignIn } from "../web/src/lib/account.ts";
import { Api } from "../web/src/lib/api.ts";
import { movePq, needsPqMove } from "../web/src/lib/entry.ts";
import { newKey, pqIdentity } from "../web/src/lib/keys.ts";
import type { Key } from "../web/src/lib/keys.ts";
import { askLink, linkURL } from "../web/src/lib/link.ts";
import { fromBase64url } from "../web/src/lib/passkey.ts";
import type { Credentials } from "../web/src/lib/passkey.ts";
import { openSession } from "../web/src/lib/signin.ts";
import type { Identity } from "../web/src/lib/signin.ts";
import { memoryStore } from "../web/src/lib/store.ts";
import { useNetwork } from "./fixtures.ts";

/**
 * Post-quantum sign-in (ML-DSA-65) in the web app: new accounts, passkey sign-in, welcome-back,
 * scan links carrying `&pq=`, and moving pre-PQ web devices and scan-linked browsers via `POST /me/pq`.
 */

const bytes = (source: BufferSource | undefined) => new Uint8Array(source instanceof ArrayBuffer ? source : (source as ArrayBufferView).buffer.slice(0));
const buffer = (text: string) => fromBase64url(text).buffer;

class FakeCredentials implements Credentials {
  readonly passkeys: SoftPasskey[] = [];
  private readonly host: () => string;

  constructor(host: () => string) {
    this.host = host;
  }

  async create(options: CredentialCreationOptions): Promise<Credential | null> {
    const asked = options.publicKey!;
    const { passkey, response } = SoftPasskey.make({
      rpId: asked.rp.id!,
      origin: `http://${this.host()}`,
      challenge: bytes(asked.challenge),
      userId: bytes(asked.user.id),
    });
    this.passkeys.push(passkey);
    return {
      id: response.id,
      rawId: buffer(response.id),
      type: "public-key",
      response: { clientDataJSON: buffer(response.clientDataJSON), attestationObject: buffer(response.attestationObject) },
    } as unknown as Credential;
  }

  async get(options: CredentialRequestOptions): Promise<Credential | null> {
    const asked = options.publicKey!;
    const passkey = this.passkeys.findLast((each) => each.rpId === asked.rpId);
    if (!passkey) throw new DOMException("No passkey for this site.", "NotAllowedError");
    const used = passkey.use({ origin: `http://${this.host()}`, challenge: bytes(asked.challenge) });
    return {
      id: used.id,
      rawId: buffer(used.id),
      type: "public-key",
      response: {
        clientDataJSON: buffer(used.clientDataJSON),
        authenticatorData: buffer(used.authenticatorData),
        signature: buffer(used.signature),
        userHandle: buffer(used.userHandle),
      },
    } as unknown as Credential;
  }
}

/** A pre-PQ Ed25519 key (no `pqSeed`, no `pqOn`), simulating a browser that joined before PQ. */
async function legacyKey(): Promise<Key> {
  const { pair, publicKey } = await newKey();
  return { pair, publicKey };
}

describe("web app post-quantum sign-in (PQ_REQUIRED=on)", () => {
  const fixture = useNetwork({ PQ_REQUIRED: "on" });
  const host = () => fixture.network.host;
  const send = (path: string, init: RequestInit) => fixture.network.fetch(`/api/v1${path}`, init);
  const browser = () => {
    const store = memoryStore();
    return { store, api: new Api(store, send) };
  };

  let admin: NetworkClient;

  before(async () => {
    admin = await NetworkClient.openAccount(host(), { invite: ADMIN_CODE, username: "alice", pq: true });
    assert.equal(await admin.signIn(), "approved");
  });

  test("new account, passkey sign-in, and welcome-back all succeed with PQ and record pqOn", async () => {
    const first = browser();
    const creds = new FakeCredentials(host);
    const { code: invite } = await admin.createInvite({ uses: 1 });

    // Open account with passkey + PQ
    const { account, device } = await openAccountWithPasskey(first.api, creds, host(), invite, "ada", "Chrome on Mac");
    assert.equal(account.pq, true);
    assert.equal(device.pqOn, true);
    assert.equal(device.pqSeed?.length, 32);

    const { identity, status } = await joinWithDevice(first.api, host(), account.fid, device, { name: "Chrome on Mac" });
    assert.equal(status, "approved");
    assert.equal(identity.network.pqOn, true);
    assert.equal(identity.network.pqSeed?.length, 32);
    assert.equal(needsPqMove(identity), false);

    await first.store.set("identity", identity);
    assert.equal(await openSession(first.api, first.store, identity), "approved");
    const info = (await first.api.read<NetworkInfo>("/network")).data;
    assert.equal(info.you.username, "ada");
    assert.equal(info.pqRequired, true);
    const keys = (await first.api.request<{ keys: MyKey[] }>("GET", "/me/keys")).data.keys;
    assert.equal(keys.find((k) => k.current)?.pq, true);

    // Second browser signs in with passkey + PQ
    const second = browser();
    const start = await startPasskeySignIn(second.api);
    const letIn = await passkeySignIn(second.api, creds, host(), start);
    assert.equal(letIn.account.fid, account.fid);
    assert.equal(letIn.account.pq, true);
    assert.equal(letIn.device.pqOn, true);
    const joined2 = await joinWithDevice(second.api, host(), letIn.account.fid, letIn.device, { name: "Safari on Mac" });
    assert.equal(joined2.status, "approved");
    assert.equal(joined2.identity.network.pqOn, true);
    assert.equal(await openSession(second.api, second.store, joined2.identity), "approved");

    // Third browser enters via welcome-back + PQ
    const third = browser();
    const { code: backCode } = await admin.welcomeBack(account.fid);
    const backDevice = await newKey();
    const backAccount = await openWelcomeBack(third.api, host(), backCode, backDevice);
    assert.equal(backAccount.fid, account.fid);
    assert.equal(backAccount.pq, true);
    assert.equal(backDevice.pqOn, true);
    const joined3 = await joinWithDevice(third.api, host(), backAccount.fid, backDevice, { name: "Firefox on Mac" });
    assert.equal(joined3.status, "approved");
    assert.equal(joined3.identity.network.pqOn, true);
    assert.equal(await openSession(third.api, third.store, joined3.identity), "approved");
  });

  test("scan link carries &pq= and a phone-approved browser signs in under PQ_REQUIRED=on", async () => {
    const { api, store } = browser();
    const key = await newKey();
    const { hash } = await pqIdentity(key.pqSeed!);
    const url = linkURL(`http://${host()}`, key.publicKey, "Chrome on Mac", 1795600000, undefined, hash);
    const parsed = new URL(url);
    assert.equal(parsed.searchParams.get("pq"), toHex(hash));
    assert.match(parsed.searchParams.get("pq")!, /^0x[0-9a-f]{64}$/);

    assert.equal(await admin.approveBrowser(key.publicKey, "Chrome on Mac", { pq: parsed.searchParams.get("pq")! }), "approved");
    const answer = await askLink(api, host(), key);
    const identity: Identity = { fid: answer.fid, host: host(), network: key };
    await store.set("identity", identity);
    assert.equal(identity.network.pqOn, undefined);

    assert.equal(await openSession(api, store, identity), "approved");
    assert.equal(identity.network.pqOn, true);
    const stored = (await store.get<Identity>("identity"))!;
    assert.equal(stored.network.pqOn, true);
    assert.equal(needsPqMove(stored), false);
    const keys = (await api.request<{ keys: MyKey[] }>("GET", "/me/keys")).data.keys;
    assert.equal(keys.find((k) => k.current)?.pq, true);
  });
});

describe("moving pre-PQ web browsers via POST /me/pq", () => {
  const fixture = useNetwork();
  const host = () => fixture.network.host;
  const send = (path: string, init: RequestInit) => fixture.network.fetch(`/api/v1${path}`, init);

  let admin: NetworkClient;

  before(async () => {
    admin = await NetworkClient.openAccount(host(), { invite: ADMIN_CODE, username: "alice" });
    assert.equal(await admin.signIn(), "approved");
  });

  test("moves a pre-PQ web device (both network and device parts) and saves seeds before sending", async () => {
    const store = memoryStore();
    let seedsSavedBeforeSend = false;
    let sentBody: Record<string, unknown> | undefined;
    const api = new Api(store, async (path, init) => {
      if (path === "/me/pq" && init.method === "POST") {
        const stored = await store.get<Identity>("identity");
        seedsSavedBeforeSend = stored?.network.pqSeed?.length === 32 && stored?.device?.pqSeed?.length === 32;
        sentBody = JSON.parse(String(init.body)) as Record<string, unknown>;
      }
      return send(path, init);
    });

    // Join as a pre-PQ web device (welcome-back with legacy keys that have no pqSeed).
    const { code: invite } = await admin.createInvite({ uses: 1 });
    const member = await NetworkClient.openAccount(host(), { invite, username: "bea" });
    const { code: backCode } = await admin.welcomeBack(member.identity.fid);
    const device = await legacyKey();
    const network = await legacyKey();
    const account = await openWelcomeBack(api, host(), backCode, device);
    assert.equal(account.pq, undefined);
    const { identity, status } = await joinWithDevice(api, host(), account.fid, device, { network, name: "Chrome on Mac" });
    assert.equal(status, "approved");
    assert.equal(identity.network.pqOn, undefined);
    assert.equal(identity.device?.pqOn, undefined);
    assert.equal(needsPqMove(identity), true);

    await store.set("identity", identity);
    assert.equal(await openSession(api, store, identity), "approved");

    // Move attaches both network and device PQ keys.
    const moved = await movePq(api, store, identity);
    assert.equal(moved.result, "moved");
    assert.equal(seedsSavedBeforeSend, true);
    assert.ok(sentBody?.network);
    assert.ok(sentBody?.device);
    assert.equal(identity.network.pqOn, true);
    assert.equal(identity.device?.pqOn, true);
    assert.equal(needsPqMove(identity), false);

    const stored = (await store.get<Identity>("identity"))!;
    assert.equal(stored.network.pqOn, true);
    assert.equal(stored.device?.pqOn, true);
    const keys = (await api.request<{ keys: MyKey[] }>("GET", "/me/keys")).data.keys;
    assert.equal(keys.find((k) => k.current)?.pq, true);

    // Subsequent openSession succeeds with PQ and answers pq: true.
    assert.equal(await openSession(api, store, identity), "approved");
    // Already moved: no-op.
    assert.equal((await movePq(api, store, identity)).result, "done");
  });

  test("moves a pre-PQ scan-linked browser (network part only)", async () => {
    const store = memoryStore();
    let sentBody: Record<string, unknown> | undefined;
    const api = new Api(store, async (path, init) => {
      if (path === "/me/pq" && init.method === "POST") sentBody = JSON.parse(String(init.body)) as Record<string, unknown>;
      return send(path, init);
    });

    const key = await legacyKey();
    assert.equal(await admin.approveBrowser(key.publicKey, "Safari on Mac"), "approved");
    const answer = await askLink(api, host(), key);
    const identity: Identity = { fid: answer.fid, host: host(), network: key };
    await store.set("identity", identity);
    assert.equal(await openSession(api, store, identity), "approved");
    assert.equal(needsPqMove(identity), true);

    const moved = await movePq(api, store, identity);
    assert.equal(moved.result, "moved");
    assert.ok(sentBody?.network);
    assert.equal("device" in sentBody!, false);
    assert.equal(identity.network.pqOn, true);
    assert.equal(identity.network.pqSeed?.length, 32);
    assert.equal(needsPqMove(identity), false);

    const keys = (await api.request<{ keys: MyKey[] }>("GET", "/me/keys")).data.keys;
    assert.equal(keys.find((k) => k.current)?.pq, true);
    assert.equal(await openSession(api, store, identity), "approved");
  });

  test("handles 404 (older server) and 409 pq-set cleanly", async () => {
    const store = memoryStore();
    const key = await legacyKey();
    assert.equal(await admin.approveBrowser(key.publicKey, "Chrome on Mac"), "approved");
    const answer = await askLink(new Api(store, send), host(), key);
    const identity: Identity = { fid: answer.fid, host: host(), network: key };
    await store.set("identity", identity);
    const realApi = new Api(store, send);
    assert.equal(await openSession(realApi, store, identity), "approved");

    // 404 from an older server: returns unsupported, leaves pqOn unset.
    const olderApi = new Api(store, async (path, init) =>
      path === "/me/pq" ? new Response(JSON.stringify({ error: "Not found.", code: "not-found" }), { status: 404, headers: { "content-type": "application/json" } }) : send(path, init));
    olderApi.token = realApi.token;
    assert.equal((await movePq(olderApi, store, identity)).result, "unsupported");
    assert.equal(identity.network.pqOn, undefined);

    // Move with the real server, then simulate a lost seed (new seed, pqOn unset) -> 409 pq-set.
    assert.equal((await movePq(realApi, store, identity)).result, "moved");
    const lostSeedIdentity: Identity = { fid: identity.fid, host: host(), network: { pair: identity.network.pair, publicKey: identity.network.publicKey } };
    assert.equal((await movePq(realApi, store, lostSeedIdentity)).result, "conflict");
    assert.equal(lostSeedIdentity.network.pqOn, undefined);
  });
});
