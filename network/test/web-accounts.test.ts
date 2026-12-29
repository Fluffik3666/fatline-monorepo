import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { describe, test } from "node:test";
import { SoftPasskey } from "../client/passkey.ts";
import type { MyKey, NetworkInfo, Passkey, PasskeyMakeOptions } from "../src/protocol/api.ts";
import type { OwnOpening } from "../web/src/lib/account.ts";
import { answerForApp, fresh, joinWithDevice, makePasskey, openAccountWithPasskey, openWelcomeBack, passkeyOptions, passkeySignIn, startPasskeySignIn } from "../web/src/lib/account.ts";
import { recover } from "../web/src/lib/entry.ts";
import type { Door } from "../web/src/lib/entry.ts";
import { browserKeys, browserTitle, onlyWayIn } from "../web/src/lib/ways.ts";
import { checkName, nameAtOnce, nameLine } from "../web/src/lib/names.ts";
import { Api, ApiError, Offline } from "../web/src/lib/api.ts";
import { newKey } from "../web/src/lib/keys.ts";
import { askLink } from "../web/src/lib/link.ts";
import { ask, creationOptions, fromBase64url, madeAnswer, PasskeyTrouble, passkeyWords, requestOptions, toBase64url, usedAnswer } from "../web/src/lib/passkey.ts";
import type { Credentials } from "../web/src/lib/passkey.ts";
import { openSession } from "../web/src/lib/signin.ts";
import type { Identity } from "../web/src/lib/signin.ts";
import { memoryStore } from "../web/src/lib/store.ts";
import { alice, bob, useCabin } from "./fixtures.ts";

/**
 * The web app's way in with no phone (docs/NETWORK.md, Accounts and Passkeys): joining from an invite
 * with a username and passkey in one request, making and removing passkeys, welcome-back, and signing
 * in with a passkey. Against the real Worker.
 */

const fixture = useCabin();
const host = () => fixture.network.host;
const send = (path: string, init: RequestInit) => fixture.network.fetch(`/api/v1${path}`, init);
const browser = () => {
  const store = memoryStore();
  return { store, api: new Api(store, send) };
};
const bytes = (source: BufferSource | undefined) => new Uint8Array(source instanceof ArrayBuffer ? source : (source as ArrayBufferView).buffer.slice(0));
const buffer = (text: string) => fromBase64url(text).buffer;

class FakeCredentials implements Credentials {
  readonly passkeys: SoftPasskey[] = [];
  fail: string | null = null;
  asked: (CredentialCreationOptions | CredentialRequestOptions)[] = [];

  private trouble() {
    const name = this.fail;
    this.fail = null;
    if (name) throw new DOMException("The browser said no.", name);
  }

  async create(options: CredentialCreationOptions): Promise<Credential | null> {
    this.asked.push(options);
    this.trouble();
    const asked = options.publicKey!;
    const excluded = (asked.excludeCredentials ?? []).map((each) => toBase64url(bytes(each.id)));
    if (this.passkeys.some((passkey) => excluded.includes(toBase64url(passkey.id)))) throw new DOMException("One is here already.", "InvalidStateError");
    const { passkey, response } = SoftPasskey.make({ rpId: asked.rp.id!, origin: `http://${host()}`, challenge: bytes(asked.challenge), userId: bytes(asked.user.id) });
    this.passkeys.push(passkey);
    return { id: response.id, rawId: buffer(response.id), type: "public-key", response: { clientDataJSON: buffer(response.clientDataJSON), attestationObject: buffer(response.attestationObject) } } as unknown as Credential;
  }

  async get(options: CredentialRequestOptions): Promise<Credential | null> {
    this.asked.push(options);
    this.trouble();
    const asked = options.publicKey!;
    const passkey = this.passkeys.findLast((each) => each.rpId === asked.rpId);
    if (!passkey) throw new DOMException("No passkey for this site.", "NotAllowedError");
    const used = passkey.use({ origin: `http://${host()}`, challenge: bytes(asked.challenge) });
    return {
      id: used.id, rawId: buffer(used.id), type: "public-key",
      response: { clientDataJSON: buffer(used.clientDataJSON), authenticatorData: buffer(used.authenticatorData), signature: buffer(used.signature), userHandle: buffer(used.userHandle) },
    } as unknown as Credential;
  }
}

async function invited() {
  const { code } = await fixture.as(alice).createInvite({});
  const answer = (await (await send(`/invites/${code}`, {})).json()) as { accounts?: boolean; ticket?: string };
  return { code, accounts: answer.accounts, ticket: answer.ticket! };
}

async function joinAs(username: string, api: Api, credentials: Credentials, store = memoryStore(), name = "Chrome on Mac") {
  const invite = await invited();
  const { account, device } = await openAccountWithPasskey(api, credentials, host(), invite.code, username, name);
  const { identity, status } = await joinWithDevice(api, host(), account.fid, device, { name });
  assert.equal(status, "approved");
  assert.equal(await openSession(api, store, identity), "approved");
  return { fid: account.fid, identity, device };
}

describe("joining from an invite on the web", () => {
  test("checks usernames locally and against the network", async () => {
    const { api } = browser();
    const { ticket } = await invited();
    assert.deepEqual(nameAtOnce(""), { state: "empty" });
    assert.equal(nameAtOnce("ada lovelace")?.state, "problem");
    assert.equal(nameAtOnce("feedback")?.state, "problem");
    assert.equal(nameAtOnce("ada"), null);
    assert.deepEqual(await checkName(api, "Bob", ticket), { state: "problem", name: "bob", problem: "taken" });
    assert.deepEqual(await checkName(api, "ada", ticket), { state: "free", name: "ada" });
    assert.equal(nameLine({ state: "free", name: "ada" }), "");
    assert.equal(nameLine({ state: "problem", name: "ada", problem: "taken" }), "@ada is taken.");
    assert.equal(nameLine({ state: "problem", name: "ada", problem: "too-long" }), "Up to 20 characters.");
  });

  test("opens an account and its passkey in one request, then signs a second browser in with that passkey", async () => {
    const first = browser();
    const credentials = new FakeCredentials();
    const { fid } = await joinAs("ada", first.api, credentials, first.store, "Safari on iPhone");
    assert.equal((await first.api.read<NetworkInfo>("/network")).data.you.username, "ada");
    const listed = (await first.api.request<{ passkeys: Passkey[] }>("GET", "/passkeys")).data.passkeys;
    assert.equal(listed.length, 1);
    assert.equal(listed[0]!.label, "Safari on iPhone");

    // Second browser signs in with the passkey made during join.
    const second = browser();
    const start = await startPasskeySignIn(second.api);
    assert.ok(fresh(start));
    const controller = new AbortController();
    let chosen = false;
    const let_in = await passkeySignIn(second.api, credentials, host(), start, {
      signal: controller.signal, selected: () => { chosen = true; },
    });
    assert.equal(chosen, true);
    const request = credentials.asked.at(-1) as CredentialRequestOptions;
    assert.equal(request.mediation, "conditional");
    assert.equal(request.signal, controller.signal);
    assert.equal(let_in.account.fid, fid);
    const { identity, status } = await joinWithDevice(second.api, host(), let_in.account.fid, let_in.device, { name: "Chrome on Mac" });
    assert.equal(status, "approved");
    assert.equal(await openSession(second.api, second.store, identity), "approved");
    assert.equal((await second.api.read<NetworkInfo>("/network")).data.you.fid, fid);
  });

  test("a cancelled Face ID writes nothing and leaves the invite unspent", async () => {
    const { api } = browser();
    const invite = await invited();
    const credentials = new FakeCredentials();
    credentials.fail = "NotAllowedError";
    await assert.rejects(
      openAccountWithPasskey(api, credentials, host(), invite.code, "cam", "Safari on iPhone"),
      (error: unknown) => error instanceof PasskeyTrouble && error.kind === "cancelled",
    );
    // Invite still works after cancellation.
    const opened = await openAccountWithPasskey(api, credentials, host(), invite.code, "cam", "Safari on iPhone");
    assert.equal(opened.account.username, "cam");
  });

  test("asked again after a lost answer, it's the same account and the same passkey, whatever name is typed", async () => {
    let lose = true;
    const api = new Api(memoryStore(), async (path, init) => {
      const answer = await send(path, init);
      if (path !== "/accounts" || !lose) return answer;
      lose = false;
      throw new TypeError("Load failed");
    });
    const invite = await invited();
    const credentials = new FakeCredentials();
    const kept: OwnOpening = {};
    const open = (username: string) => openAccountWithPasskey(api, credentials, host(), invite.code, username, "", undefined, kept);
    await assert.rejects(open("dora"));
    assert.equal((await open("dora")).account.username, "dora");
    assert.equal((await open("dora-b")).account.username, "dora");
    assert.equal(credentials.passkeys.length, 1);
  });

  test("a passkey the network refused isn't kept, and one that may have an account is", async () => {
    const { api } = browser();
    const credentials = new FakeCredentials();
    const kept: OwnOpening = {};
    const late = new Date(Date.now() - 60 * 60_000);
    const { code } = await invited();
    await assert.rejects(openAccountWithPasskey(api, credentials, host(), code, "enid", "", late, kept));
    assert.ok(kept.made, "a clock that's off says nothing about the passkey");
    assert.equal((await openAccountWithPasskey(api, credentials, host(), code, "enid", "", undefined, kept)).account.username, "enid");
    assert.equal(credentials.passkeys.length, 1);
    const spent: OwnOpening = {};
    await assert.rejects(openAccountWithPasskey(api, credentials, host(), code, "enid-b", "", undefined, spent));
    assert.equal(spent.made, undefined);
  });

  test("can make another passkey and remove passkeys in Settings", async () => {
    const { api, store } = browser();
    const credentials = new FakeCredentials();
    const { fid } = await joinAs("bea", api, credentials, store);
    const secondCreds = new FakeCredentials();
    const added = await makePasskey(api, secondCreds, "Chrome on Mac");
    assert.equal(added.label, "Chrome on Mac");
    const listed = (await api.request<{ passkeys: Passkey[] }>("GET", "/passkeys")).data.passkeys;
    assert.equal(listed.length, 2);
    for (const one of listed) {
      assert.equal((await api.request("DELETE", `/passkeys/${one.id}`)).status, 204);
    }
    assert.deepEqual((await api.request<{ passkeys: Passkey[] }>("GET", "/passkeys")).data.passkeys, []);
    assert.equal((await api.read<NetworkInfo>("/network")).data.you.fid, fid);
  });
});

describe("a browser a phone signed in by scanning", () => {
  test("sees the member's passkeys, and can't make one", async () => {
    const { api, store } = browser();
    const key = await newKey();
    await fixture.as(bob).approveBrowser(key.publicKey, "Chrome on Mac");
    const answer = await askLink(api, host(), key);
    const identity: Identity = { fid: answer.fid, host: host(), network: key };
    assert.equal(await openSession(api, store, identity), "approved");
    assert.equal((await api.request<{ passkeys: Passkey[] }>("GET", "/passkeys")).data.passkeys.length, 1);
    await assert.rejects(passkeyOptions(api), (error: unknown) => error instanceof ApiError && error.status === 403 && passkeyWords(error, "make") === "Sign in here with a passkey to manage them.");
    await assert.rejects(makePasskey(api, new FakeCredentials(), "Chrome on Mac"), (error: unknown) => error instanceof ApiError && error.status === 403);
  });
});

describe("a welcome-back link in a browser", () => {
  test("signs the browser in as a full device (not viewer.browser), so notABrowser allows making a passkey at once", async () => {
    const first = browser();
    const firstCreds = new FakeCredentials();
    const { fid } = await joinAs("nell", first.api, firstCreds, first.store);
    const { code } = await fixture.as(alice).welcomeBack(fid, { signOut: true });

    const second = browser();
    const device = await newKey();
    const account = await openWelcomeBack(second.api, host(), code, device);
    assert.equal(account.fid, fid);
    const { identity, status } = await joinWithDevice(second.api, host(), account.fid, device, { name: "Safari on iPhone" });
    assert.equal(status, "approved");
    assert.equal(await openSession(second.api, second.store, identity), "approved");

    // A browser let in by welcome-back is not `viewer.browser`, so POST /passkeys/options and POST /passkeys succeed.
    const newCreds = new FakeCredentials();
    const made = await makePasskey(second.api, newCreds, "Safari on iPhone");
    assert.equal(made.label, "Safari on iPhone");

    // That new passkey signs in a third device.
    const third = browser();
    const start = await startPasskeySignIn(third.api);
    const let_in = await passkeySignIn(third.api, newCreds, host(), start);
    assert.equal(let_in.account.fid, fid);
  });
});

describe("recovering a browser whose network key was ended", () => {
  test("joins with a new network key when only the network key is gone, and refuses when the device is signed out", async () => {
    const { api, store } = browser();
    const { fid, identity } = await joinAs("uma", api, new FakeCredentials(), store);
    const door: Door = { api, store, host: host(), name: "Chrome on Mac" };
    // Join a second network key so ending the first doesn't revoke the device key itself.
    await joinWithDevice(api, host(), fid, identity.device!, { name: "Chrome on Mac" });
    const keys = (await api.request<{ keys: MyKey[] }>("GET", "/me/keys")).data.keys;
    const own = keys.find((k) => k.current)!;
    await api.request("DELETE", `/me/keys/${own.key}`);
    const recovered = await recover(door, identity);
    assert.equal(recovered.result, "rejoined");
    if (recovered.result === "rejoined") {
      assert.equal((await api.read<NetworkInfo>("/network")).data.you.fid, fid);
    }

    // Sign out everywhere: recover must return "refused".
    await fixture.as(alice).signOutMember(fid);
    const refused = await recover(door, identity);
    assert.equal(refused.result, "refused");
  });

  test("returns unreachable when offline", async () => {
    const { api, store } = browser();
    const { identity } = await joinAs("val", api, new FakeCredentials(), store);
    const offlineApi = new Api(store, () => Promise.reject(new TypeError("Failed to fetch")));
    const door: Door = { api: offlineApi, store, host: host(), name: "Chrome on Mac" };
    assert.equal((await recover(door, identity)).result, "unreachable");
  });
});

describe("ways in and passkey helpers", () => {
  test("onlyWayIn, browserKeys, and WebAuthn option helpers work as expected", async () => {
    assert.equal(onlyWayIn(true, []), true);
    assert.equal(onlyWayIn(true, null), true);
    assert.equal(onlyWayIn(true, [{ id: "a", label: null, added: 1, used: null, synced: true }]), false);
    assert.equal(onlyWayIn(false, []), false);

    const sample: MyKey[] = [
      { key: "0x1", label: null, name: "Chrome on Mac", added: 1, current: true, signedIn: true },
      { key: "0x2", label: "Safari on Mac", added: 2, current: false, signedIn: true },
      { key: "0x3", label: null, added: 3, current: false, signedIn: true },
    ];
    assert.deepEqual(browserKeys(sample, "0x1").map((k) => k.key), ["0x1", "0x2"]);
    assert.equal(browserTitle(sample[0]!), "Chrome on Mac");

    const makeOpts: PasskeyMakeOptions = {
      challenge: "AA", rp: { id: "localhost", name: "Cabin" },
      user: { id: "AQ", name: "ada", displayName: "ada" },
      pubKeyCredParams: [{ type: "public-key", alg: -7 }], excludeCredentials: [],
      authenticatorSelection: { residentKey: "required", userVerification: "required" },
      attestation: "none", timeout: 300_000,
    };
    assert.ok(creationOptions(makeOpts).publicKey?.challenge instanceof Uint8Array);
    assert.ok(requestOptions({ challenge: "AA", rpId: "localhost", userVerification: "required", timeout: 300_000 }).publicKey?.challenge instanceof Uint8Array);
    await assert.rejects(ask(null, () => Promise.resolve(null)), (e: unknown) => e instanceof PasskeyTrouble && e.kind === "unsupported");
    assert.equal(passkeyWords(new Offline(), "make"), "You're offline. Try again when you're back.");
    assert.ok(madeAnswer({ rawId: new ArrayBuffer(1), response: { clientDataJSON: new ArrayBuffer(1), attestationObject: new ArrayBuffer(1) } } as unknown as Credential).clientDataJSON);
    assert.ok(usedAnswer({ rawId: new ArrayBuffer(1), response: { clientDataJSON: new ArrayBuffer(1), authenticatorData: new ArrayBuffer(1), signature: new ArrayBuffer(1) } } as unknown as Credential).id);
  });
});

describe("signing in for the app that opened /app-signin", () => {
  test("hands the passkey's answer to the app and lets no device in itself, whoever made the link", async () => {
    const credentials = new FakeCredentials();
    const member = browser();
    const { fid } = await joinAs("mary", member.api, credentials, member.store, "Safari on iPhone");

    // Whoever makes the link asks for the challenge with a device key of their own.
    const app = browser();
    const start = await startPasskeySignIn(app.api);
    const link = new URL(await answerForApp(credentials, host(), start.options.challenge));
    assert.equal(link.protocol + link.host, "fatline:signedin");
    const { network, ...answer } = Object.fromEntries(link.searchParams);
    assert.equal(network, host());
    assert.deepEqual(Object.keys(answer).sort(), ["authenticatorData", "clientDataJSON", "id", "signature"]);

    // The page alone let nobody in: the network still doesn't know that device.
    await assert.rejects(joinWithDevice(app.api, host(), fid, start.device), (error: unknown) => error instanceof ApiError && error.status === 401);

    // The app holds the device key, so it finishes with the answer it was handed.
    const replay: Credentials = {
      create: () => Promise.reject(new Error("Nothing is made here.")),
      get: () => Promise.resolve({ rawId: buffer(answer.id!), response: { clientDataJSON: buffer(answer.clientDataJSON!), authenticatorData: buffer(answer.authenticatorData!), signature: buffer(answer.signature!) } } as unknown as Credential),
    };
    assert.equal((await passkeySignIn(app.api, replay, host(), start)).account.fid, fid);
  });

  test("the web app reads only the challenge from the link, and never sends the answer", async () => {
    const source = await readFile(new URL("../web/src/app.ts", import.meta.url), "utf8");
    const page = source.slice(source.indexOf("export async function runAppSignIn"));
    assert.doesNotMatch(page.slice(0, page.indexOf("\n}\n")), /api\.|fetch\(/);
  });
});
