import assert from "node:assert/strict";
import { afterEach, beforeEach, describe, test } from "node:test";
import { NetworkClient } from "../client/client.ts";
import { SoftPasskey } from "../client/passkey.ts";
import type { AccountOptions } from "../src/protocol/api.ts";
import { openAccountWithPasskey } from "../web/src/lib/account.ts";
import { Api, ApiError } from "../web/src/lib/api.ts";
import { checkFatline, fatlineSignIn, linkMade, makeFatlinePasskey, makeLinkPasskey, opens, openWithFatline, startFatline, useToLink } from "../web/src/lib/fatline.ts";
import type { Opening } from "../web/src/lib/fatline.ts";
import { fromBase64url, PasskeyTrouble, toBase64url } from "../web/src/lib/passkey.ts";
import type { Credentials } from "../web/src/lib/passkey.ts";
import type { Key } from "../web/src/lib/keys.ts";
import { memoryStore } from "../web/src/lib/store.ts";
import { alice, useCabin } from "./fixtures.ts";

/**
 * The web join page with the one Fatline passkey, on the real Worker with a stand-in for the account
 * service (fake-account.ts). What matters most: nobody who has a passkey is led into making another.
 */

const fixture = useCabin({ FATLINE_ACCOUNT: "on" });
const host = () => fixture.network.host;
const send = (path: string, init: RequestInit) => fixture.network.fetch(`/api/v1${path}`, init);
const page = (over: (path: string, init: RequestInit) => Promise<Response> = send) => new Api(memoryStore(), over);
const invite = async () => (await fixture.as(alice).createInvite({})).code;
const bytes = (source: BufferSource) => (source instanceof ArrayBuffer ? new Uint8Array(source) : new Uint8Array(source.buffer, source.byteOffset, source.byteLength).slice());
const buffer = (text: string) => fromBase64url(text).buffer;

/** A phone's password manager. The stand-in service finds a passkey by its user handle, so that's the ID it gives when used. */
class Phone implements Credentials {
  readonly passkeys: SoftPasskey[] = [];

  async create({ publicKey: asked }: CredentialCreationOptions): Promise<Credential | null> {
    const { passkey, response } = SoftPasskey.make({ rpId: asked!.rp.id!, origin: `http://${host()}`, challenge: bytes(asked!.challenge), userId: bytes(asked!.user.id) });
    this.passkeys.push(passkey);
    return { id: response.id, rawId: buffer(response.id), type: "public-key", response: { clientDataJSON: buffer(response.clientDataJSON), attestationObject: buffer(response.attestationObject) } } as unknown as Credential;
  }

  async get({ publicKey: asked }: CredentialRequestOptions): Promise<Credential | null> {
    const passkey = this.passkeys.findLast((each) => each.rpId === asked!.rpId);
    if (!passkey) throw new DOMException("No passkey for this site.", "NotAllowedError");
    const used = passkey.use({ origin: `http://${host()}`, challenge: bytes(asked!.challenge) });
    return {
      id: used.userHandle, rawId: buffer(used.userHandle), type: "public-key",
      response: { clientDataJSON: buffer(used.clientDataJSON), authenticatorData: buffer(used.authenticatorData), signature: buffer(used.signature), userHandle: buffer(used.userHandle) },
    } as unknown as Credential;
  }
}

const refused = (code: string) => (error: unknown) => error instanceof ApiError && error.code === code;
/** Create Account, start to finish. */
async function join(username: string, phone = new Phone(), api = page()) {
  const code = await invite();
  const opening = await makeFatlinePasskey(api, phone, code, username, "Safari on iPhone");
  return { phone, code, opening, account: await openWithFatline(api, host(), code, username, opening) };
}
/** Takes a member out of the network's list and leaves their Fatline passkey as it was. */
const forget = (fid: number) => fixture.network.sql(`UPDATE members SET fatline_account = NULL WHERE fid = ${fid}`);

/** The passkeys the page has told the browser to hide. */
let hidden: { rpId: string; credentialId: string }[] = [];
const before = Object.getOwnPropertyDescriptor(globalThis, "PublicKeyCredential");
beforeEach(() => {
  hidden = [];
  Object.defineProperty(globalThis, "PublicKeyCredential", { configurable: true, value: { signalUnknownCredential: async (each: (typeof hidden)[number]) => void hidden.push(each) } });
});
afterEach(() => {
  if (before) Object.defineProperty(globalThis, "PublicKeyCredential", before);
  else delete (globalThis as { PublicKeyCredential?: unknown }).PublicKeyCredential;
});

describe("Create Account", () => {
  test("makes one passkey, for fatline.tech", async () => {
    const { phone, account } = await join("Ada");
    assert.ok(account.fid);
    assert.deepEqual(phone.passkeys.map((each) => each.rpId), ["fatline.tech"]);
    assert.deepEqual(hidden, []);
  });

  test("asked again after a lost answer, it's the same account", async () => {
    let lose = true;
    const api = page(async (path, init) => {
      const answer = await send(path, init);
      if (path !== "/accounts" || !lose) return answer;
      lose = false;
      throw new TypeError("Load failed");
    });
    const phone = new Phone();
    const code = await invite();
    const opening = await makeFatlinePasskey(api, phone, code, "bea", "");
    await assert.rejects(openWithFatline(api, host(), code, "bea", opening));
    assert.ok(opens(opening), "nothing said the passkey was no good");
    assert.ok((await openWithFatline(api, host(), code, "bea", opening)).fid);
    assert.deepEqual([phone.passkeys.length, hidden.length], [1, 0]);
  });

  test("a username taken meanwhile costs no second passkey", async () => {
    const api = page();
    const phone = new Phone();
    const code = await invite();
    const opening = await makeFatlinePasskey(api, phone, code, "cleo", "");
    assert.ok(opens(opening));
    await join("cleo");
    await assert.rejects(openWithFatline(api, host(), code, "cleo", opening), refused("username-taken"));
    assert.ok(opens(opening));
    assert.ok((await openWithFatline(api, host(), code, "cleo-b", opening)).fid);
    assert.deepEqual([phone.passkeys.length, hidden.length], [1, 0]);
  });

  test("another username after a request that never arrived costs no second passkey", async () => {
    const phone = new Phone();
    const code = await invite();
    const opening = await makeFatlinePasskey(page(), phone, code, "cass", "");
    const offline = page(async (path, init) => { if (path === "/accounts") throw new TypeError("Load failed"); return send(path, init); });
    await assert.rejects(openWithFatline(offline, host(), code, "cass", opening));
    assert.ok(opens(opening));
    assert.equal((await openWithFatline(page(), host(), code, "cass-b", opening)).username, "cass-b");
    assert.deepEqual([phone.passkeys.length, hidden.length], [1, 0]);
  });

  test("a passkey no account was made for is hidden", async () => {
    const api = page();
    const phone = new Phone();
    const code = await invite();
    const opening = await makeFatlinePasskey(api, phone, code, "dot", "");
    const { id } = opening.made!;
    const refusing = page(async (path, init) => (path === "/accounts" ? Response.json({ error: "No.", code: "passkey-refused" }, { status: 401 }) : send(path, init)));
    await assert.rejects(openWithFatline(refusing, host(), code, "dot", opening), refused("passkey-refused"));
    assert.deepEqual(hidden, [{ rpId: "fatline.tech", credentialId: id }]);
    assert.ok(!opens(opening));
  });

  test("a server that's down hides nothing", async () => {
    const phone = new Phone();
    const code = await invite();
    const opening = await makeFatlinePasskey(page(), phone, code, "eve", "");
    const down = page(async () => Response.json({ error: "Down.", code: "server" }, { status: 503 }));
    await assert.rejects(openWithFatline(down, host(), code, "eve", opening));
    assert.deepEqual(hidden, []);
    assert.ok(opens(opening));
  });
});

describe("Sign In", () => {
  test("joins with the passkey they have, and makes none", async () => {
    const { phone, account } = await join("fay");
    await forget(account.fid);
    const api = page();
    const checked = await checkFatline(api, phone, host(), await startFatline(api, "join"));
    assert.ok("opening" in checked);
    assert.equal(checked.name, "fay");
    assert.equal(checked.opening.returning, true);
    assert.ok((await openWithFatline(api, host(), await invite(), "fay-too", checked.opening)).fid);
    assert.equal(phone.passkeys.length, 1);
  });

  test("a member who opens an invite is signed in", async () => {
    const { phone, account } = await join("gil");
    const api = page();
    const checked = await checkFatline(api, phone, host(), await startFatline(api, "join"));
    assert.ok("signedIn" in checked);
    assert.equal(checked.signedIn.fid, account.fid);
  });

  test("works with no invite", async () => {
    const { phone, account } = await join("hal");
    const api = page();
    assert.equal((await fatlineSignIn(api, phone, host(), await startFatline(api, "signin"))).fid, account.fid);
  });

  test("a passkey nobody has any more is hidden, and one from another network isn't", async () => {
    const { phone, account } = await join("ivy");
    const api = page();
    await forget(account.fid);
    await assert.rejects(fatlineSignIn(api, phone, host(), await startFatline(api, "signin")), refused("fatline-not-member"));
    assert.deepEqual(hidden, [], "it's a good passkey");
    const stranger = new Phone();
    const asked = (await api.request<AccountOptions>("POST", "/accounts/options", { invite: await invite(), username: "nobody", fatline: true, deviceKey: "0x" + "ab".repeat(32) })).data;
    stranger.passkeys.push(SoftPasskey.make({ rpId: "fatline.tech", origin: `http://${host()}`, challenge: fromBase64url(asked.challenge), userId: fromBase64url(asked.user.id) }).passkey);
    await assert.rejects(checkFatline(api, stranger, host(), await startFatline(api, "join")), refused("fatline-unknown"));
    assert.deepEqual(hidden, [{ rpId: "fatline.tech", credentialId: asked.user.id }]);
  });

  test("no passkey here is a cancel, and says nothing about anyone", async () => {
    const api = page();
    await assert.rejects(checkFatline(api, new Phone(), host(), await startFatline(api, "join")), (error) => error instanceof PasskeyTrouble);
    assert.deepEqual(hidden, []);
  });

  test("the keyboard's offer, dropped after it was tapped, does nothing", async () => {
    const { phone } = await join("jo");
    const api = page();
    const stop = new AbortController();
    const start = await startFatline(api, "join");
    stop.abort();
    let chosen = false;
    await assert.rejects(checkFatline(api, phone, host(), start, { signal: stop.signal, selected: () => (chosen = true) }));
    assert.equal(chosen, false);
  });
});

describe("back by a welcome-back link", () => {
  /** A member with no Fatline passkey, let back in to a new browser. */
  async function back(username: string, over: (path: string, init: RequestInit) => Promise<Response> = send) {
    const { fid } = await NetworkClient.openAccount(host(), { invite: await invite(), username });
    const client = await NetworkClient.openWelcomeBack(host(), (await fixture.as(alice).welcomeBack(fid, { signOut: true })).code);
    await client.signIn();
    const api = page(over);
    api.token = client.membership.token!;
    const device = { publicKey: client.identity.device.publicKey } as Key;
    return { fid, api, device };
  }
  const signsIn = async (phone: Phone) => (await fatlineSignIn(page(), phone, host(), await startFatline(page(), "signin"))).fid;

  test("makes one passkey, which then signs them in", async () => {
    const phone = new Phone();
    const { fid, api } = await back("iris");
    assert.equal(await linkMade(api, await makeLinkPasskey(api, phone, "Safari on iPhone")), null);
    assert.equal(phone.passkeys.length, 1);
    assert.equal(await signsIn(phone), fid);
  });

  test("uses the one they have, and makes none", async () => {
    const { phone, account } = await join("juno");
    await forget(account.fid);
    await fixture.network.sql(`UPDATE members SET username = 'juno-old' WHERE fid = ${account.fid}`);
    const { fid, api, device } = await back("juno");
    await useToLink(api, phone, await startFatline(api, "link", device));
    assert.equal(phone.passkeys.length, 1);
    assert.equal(await signsIn(phone), fid);
  });

  test("a lost answer or a refusal after making one never costs a second", async () => {
    const phone = new Phone();
    let lose = true;
    const { api } = await back("kai", async (path, init) => {
      const answer = await send(path, init);
      if (path === "/fatline-account/link" && lose) {
        lose = false;
        throw new TypeError("The network went away.");
      }
      return answer;
    });
    const made = await makeLinkPasskey(api, phone, "");
    const lost = await linkMade(api, made);
    assert.deepEqual([lost?.again, lost?.exists], [made, true]);
    const again = await linkMade(api, lost!.again!);
    assert.ok(refused("fatline-linked")(again?.error), "it went through the first time");
    assert.deepEqual([again?.again, again?.exists, hidden], [undefined, true, []]);
  });

  test("a passkey no account was made for is hidden", async () => {
    const phone = new Phone();
    const { api } = await back("lena");
    const made = await makeLinkPasskey(api, phone, "");
    await fixture.network.fetch("/__test/account", { method: "POST", body: JSON.stringify({ failing: "refused" }) });
    const trouble = await linkMade(api, made);
    await fixture.network.fetch("/__test/account", { method: "POST", body: JSON.stringify({ failing: null }) });
    assert.deepEqual([trouble?.again, trouble?.exists, hidden.length], [undefined, false, 1]);
  });
});

test("a pass that ran out means using the passkey again, not making one", async () => {
  const api = page();
  const { opening } = await join("kit");
  const late: Opening = { device: (await startFatline(api, "join")).device, joinPass: "AAAA" };
  await assert.rejects(openWithFatline(api, host(), await invite(), "kit-b", late), ApiError);
  assert.ok(!opens(late));
  assert.ok(opening.device);
  assert.deepEqual(hidden, []);
});

test("a network's own passkeys still work beside it", async () => {
  const phone = new Phone();
  const { account } = await openAccountWithPasskey(page(), phone, host(), await invite(), "lou", "Chrome on Mac");
  assert.ok(account.fid);
  assert.notEqual(phone.passkeys[0]!.rpId, "fatline.tech");
  assert.ok(toBase64url(phone.passkeys[0]!.id));
});
