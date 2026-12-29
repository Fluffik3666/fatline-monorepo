import assert from "node:assert/strict";
import { describe, test } from "node:test";
import { NetworkClient } from "../client/client.ts";
import { accountRequest, approveNetworkKey, Ed25519Key } from "../client/keys.ts";
import { SoftPasskey } from "../client/passkey.ts";
import { accountText, deviceText, FIRST_MEMBER_NUMBER } from "../src/protocol/approvals.ts";
import type { AccountOptions } from "../src/protocol/api.ts";
import { makePost } from "../src/protocol/messages.ts";
import { fromHex, toHex } from "../src/protocol/protobuf.ts";
import { networkApprovalIsValid } from "../src/protocol/verify.ts";
import { alice, bob, findPost, now, rejects, useCabin } from "./fixtures.ts";

/**
 * Accounts a network keeps itself, the only kind there is: opened with an invite and a username, with
 * nothing outside the network behind them. Against the real Worker on a local D1.
 */

const fixture = useCabin();
const { as } = fixture;
const host = () => fixture.network.host;
const invite = async (options: Parameters<NetworkClient["createInvite"]>[0] = {}) => (await as(alice).createInvite(options)).code;
const open = (username: string, code: string) => NetworkClient.openAccount(host(), { invite: code, username });
const post = (body: unknown) => fixture.network.fetch("/api/v1/accounts", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
const fromUrl = (text: string) => Uint8Array.from(atob(text.replaceAll("-", "+").replaceAll("_", "/")), (c) => c.charCodeAt(0));
async function makeOpenPasskey(code: string, username: string) {
  const res = await fixture.network.fetch("/api/v1/accounts/options", {
    method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ invite: code, username }),
  });
  assert.equal(res.status, 200);
  const asked = (await res.json()) as AccountOptions;
  const { response } = SoftPasskey.make({ rpId: asked.rp.id, origin: `http://${host()}`, challenge: fromUrl(asked.challenge), userId: fromUrl(asked.user.id) });
  return { clientDataJSON: response.clientDataJSON, attestationObject: response.attestationObject };
}

describe("opening an account with an invite", () => {
  let ada: NetworkClient;

  test("makes a member with the name, a number past any Farcaster ID, and a device that signs in", async () => {
    ada = await open(" @Ada ", await invite({ uses: 1 }));
    assert.equal(ada.fid, FIRST_MEMBER_NUMBER + 4, "after alice, bob, carol and erin");
    assert.equal(await ada.signIn(), "approved");
    const members = await as(alice).members();
    const row = members.find((member) => member.fid === ada.fid)!;
    assert.equal(row.username, "ada");
    assert.equal(row.role, "member");
  });

  test("who posts, and is read, like anyone", async () => {
    const hash = await ada.submit(await makePost(ada.fid, { text: "Hello, Cabin. @bob" }, ada.membership.networkKey));
    const seen = findPost((await as(bob).feed()).posts, hash)!;
    assert.equal(seen.fid, ada.fid);
    assert.deepEqual(seen.mentions, []);
    const reply = await as(bob).reply({ fid: ada.fid, hash }, { text: "Welcome" });
    assert.equal(findPost((await ada.feed(undefined, { replies: true })).posts, reply)?.parentFid, ada.fid);
  });

  test("whose key approval says the network took the device itself", async () => {
    const key = toHex(ada.membership.networkKey.publicKey);
    const approval = await as(bob).keyApproval(key);
    assert.equal(approval.how, "invite");
    assert.equal(approval.fid, ada.fid);
    assert.ok(networkApprovalIsValid(host(), ada.fid, fromHex(approval.deviceKey)!, fromHex(key)!, { issued: approval.issued, signature: approval.signature }));
  });

  test("spends the invite, and the next number goes to the next account", async () => {
    const code = await invite({ uses: 2 });
    const first = await open("grace", code);
    const second = await open("hedy", code);
    assert.deepEqual([first.fid, second.fid], [ada.fid + 1, ada.fid + 2]);
    await rejects(open("ida", code), 404, /is full/);
    const row = (await as(alice).invites()).find((item) => item.code === code)!;
    assert.equal(row.usesLeft, 0);
    assert.equal(row.used, 2);
  });

  test("gives a name to one person, whatever its case", async () => {
    const code = await invite();
    await rejects(open("ADA", code), 409, /taken/);
    await rejects(open("bob", code), 409, /taken/);
    await rejects(open("feedback", code), 400, /isn't available/);
    await rejects(open("ada lovelace", code), 400, /letters, numbers and hyphens/);
    const row = (await as(alice).invites()).find((item) => item.code === code)!;
    assert.equal(row.used, 0, "a refused name spends nothing");
  });

  test("two at once for one name make one account, and for a last use too", async () => {
    const code = await invite();
    const pair = await Promise.allSettled([open("joan", code), open("Joan", code)]);
    assert.deepEqual(pair.map((one) => one.status).sort(), ["fulfilled", "rejected"]);
    const last = await invite({ uses: 1 });
    const race = await Promise.allSettled([open("kay", last), open("lynn", last)]);
    assert.deepEqual(race.map((one) => one.status).sort(), ["fulfilled", "rejected"]);
    const names = (await as(alice).members()).map((member) => member.username);
    assert.equal(names.filter((name) => name === "joan").length, 1);
    assert.equal(names.filter((name) => name === "kay" || name === "lynn").length, 1);
  });

  test("needs a good invite", async () => {
    await rejects(open("mary", "NO-SUCH-CODE"), 404);
    const revoked = await invite();
    await as(alice).revokeInvite(revoked);
    await rejects(open("mary", revoked), 404);
    const expired = await invite({ expires: fixture.network.now() + 60 });
    await fixture.network.advanceClock(61);
    try {
      await rejects(open("mary", expired), 404, /expired/);
    } finally {
      await fixture.network.advanceClock(-61);
    }
  });

  test("needs the device's own signature, for this name, here and now", async () => {
    const code = await invite();
    const good = { ...accountRequest(host(), "nora", code).request, passkey: await makeOpenPasskey(code, "nora") };
    assert.equal((await post({ ...good, username: "olga" })).status, 401, "signed for another name");
    assert.equal((await post({ ...accountRequest("elsewhere.example", "nora", code).request, passkey: good.passkey })).status, 401, "signed for another network");
    assert.equal((await post({ ...accountRequest(host(), "nora", code, new Date(Date.now() - 3600_000)).request, passkey: good.passkey })).status, 401, "signed an hour ago");
    assert.equal((await post({ ...good, deviceKey: toHex(Ed25519Key.random().publicKey) })).status, 401, "another device's key");
    assert.equal((await post({ ...good, signature: undefined })).status, 400);
    const missingPasskey = await post({ ...accountRequest(host(), "nora", code).request });
    assert.equal(missingPasskey.status, 400);
    assert.match(((await missingPasskey.json()) as { message: string }).message, /Open your invite link in Safari to join/);
    const made = await post(good);
    assert.equal(made.status, 201);
    const again = await post(good);
    assert.equal(again.status, 200, "the same device asking again gets its account, and spends nothing");
    assert.deepEqual(await again.json(), await made.json());
    assert.equal((await post({ ...accountRequest(host(), "nora", code).request, passkey: good.passkey })).status, 409, "another device with a passkey already on the network");
    const other = await invite();
    const signed = (username: string) => ({ invite: other, username, deviceKey: good.deviceKey, issued: good.issued, signature: good.signature, passkey: good.passkey });
    assert.equal((await post(signed("olga"))).status, 401, "the same device can't take a second name with the old signature");
  });
});

describe("a network account's device", () => {
  test("joins with no custody approval, and only with its own key's signature", async () => {
    const pat = await open("pat", await invite());
    const stranger = Ed25519Key.random();
    const key = Ed25519Key.random();
    const forged = { fid: pat.fid, deviceKey: toHex(pat.identity.device.publicKey), networkKey: toHex(key.publicKey),
      networkApproval: approveNetworkKey({ ...pat.identity, device: stranger }, host(), key) };
    const join = (body: unknown) => fixture.network.fetch("/api/v1/join", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
    assert.equal((await join(forged)).status, 401, "a network key the device didn't sign for");
    assert.equal((await join({ ...forged, deviceKey: toHex(stranger.publicKey) })).status, 401, "a device the network never took");
    assert.equal((await join({ ...forged, fid: alice.fid })).status, 401, "another member's number");
    const second = NetworkClient.forNetwork(pat.identity, host());
    assert.equal(await second.join(), "approved");
    assert.equal(await second.signIn(), "approved");
  });

  test("can't join once the account is gone, and can open a new one with a new invite", async () => {
    const quinn = await open("quinn", await invite());
    assert.equal(await quinn.signIn(), "approved");
    await quinn.leave();
    await rejects(NetworkClient.forNetwork(quinn.identity, host()).join(), 401);
    assert.ok(!(await as(alice).members()).some((member) => member.username === "quinn"));

    const device = quinn.identity.device;
    const issued = now();
    const again = (code: string, passkey?: unknown) => post({ invite: code, username: "quinn", deviceKey: toHex(device.publicKey), issued,
      signature: device.signText(accountText(host(), "quinn", device.publicKey, issued)), ...(passkey ? { passkey } : {}) });
    assert.equal((await again("NO-SUCH-CODE")).status, 400, "not without a passkey");
    const freshCode = await invite();
    assert.equal((await again("NO-SUCH-CODE", await makeOpenPasskey(freshCode, "quinn"))).status, 401, "not with another invite's challenge");
    const back = await again(freshCode, await makeOpenPasskey(freshCode, "quinn"));
    assert.equal(back.status, 201);
    const account = (await back.json()) as { fid: number };
    assert.ok(account.fid > quinn.fid, "a new number: the old one is never handed out again");
    const client = NetworkClient.forNetwork({ ...quinn.identity, fid: account.fid }, host());
    assert.equal(await client.join(), "approved");
    assert.equal(await client.signIn(), "approved");
  });
});

describe("an account the admin removed", () => {
  test("can't be opened again from the same device, which stays blocked", async () => {
    const sly = await open("sly", await invite());
    assert.equal(await sly.signIn(), "approved");
    await as(alice).removeMember(sly.fid);
    await rejects(sly.feed(), 401);
    const device = sly.identity.device;
    const issued = now();
    const again = await post({ invite: await invite({ uses: null }), username: "sly", deviceKey: toHex(device.publicKey), issued,
      signature: device.signText(accountText(host(), "sly", device.publicKey, issued)) });
    assert.equal(again.status, 403);
    assert.ok(!(await as(alice).members()).some((member) => member.username === "sly"));
  });
});

describe("an account the admin signed out everywhere", () => {
  let tess: NetworkClient;

  test("has no device left, and its old device can't reopen it", async () => {
    tess = await open("tess", await invite());
    assert.equal(await tess.signIn(), "approved");
    await tess.makePasskey();
    await as(alice).signOutMember(tess.fid);
    await rejects(tess.feed(), 401);
    assert.equal(await tess.signIn(), "refused");
    await rejects(NetworkClient.forNetwork(tess.identity, host()).join(), 401);
    const device = tess.identity.device;
    const issued = now();
    const again = await post({ invite: await invite(), username: "tess", deviceKey: toHex(device.publicKey), issued,
      signature: device.signText(accountText(host(), "tess", device.publicKey, issued)) });
    assert.equal(again.status, 409, "not the answer it got when the account opened");
    await rejects(open("tess", await invite()), 409, /taken/);
  });

  test("comes back with the admin's welcome-back link, once, on a new device", async () => {
    await rejects(as(bob).welcomeBack(tess.fid), 403);
    const { link, code, expires } = await as(alice).welcomeBack(tess.fid);
    assert.equal(link, `http://${host()}/b#${code}`);
    assert.ok(expires > now() + 23 * 3600 && expires <= now() + 24 * 3600 + 5);
    const phone = await NetworkClient.openWelcomeBack(host(), code);
    assert.equal(phone.fid, tess.fid);
    assert.equal(await phone.signIn(), "approved");
    assert.ok((await phone.members()).some((member) => member.username === "tess"));
    await rejects(NetworkClient.openWelcomeBack(host(), code), 404, /already used/);
    assert.equal((await as(bob).keyApproval(toHex(phone.membership.networkKey.publicKey)).catch(() => null))?.how ?? "admin", "admin");
  });

  test("a new link ends the one before it, and a link needs the device's own signature", async () => {
    const first = await as(alice).welcomeBack(tess.fid);
    const second = await as(alice).welcomeBack(tess.fid);
    await rejects(NetworkClient.openWelcomeBack(host(), first.code), 404);
    const stranger = Ed25519Key.random();
    const other = Ed25519Key.random();
    const send = (body: unknown) => fixture.network.fetch("/api/v1/welcome-back", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
    assert.equal((await send({ code: second.code, deviceKey: toHex(stranger.publicKey), deviceSignature: other.signText(deviceText(host(), stranger.publicKey, second.code)) })).status, 401);
    assert.equal((await send({ code: second.code, deviceKey: toHex(as(bob).identity.device.publicKey),
      deviceSignature: as(bob).identity.device.signText(deviceText(host(), as(bob).identity.device.publicKey, second.code)) })).status, 409, "a key the network has seen");
    assert.equal((await send({ code: "not-a-code", deviceKey: toHex(stranger.publicKey), deviceSignature: stranger.signText(deviceText(host(), stranger.publicKey, "not-a-code")) })).status, 404);
    const phone = await NetworkClient.openWelcomeBack(host(), second.code);
    assert.equal(phone.fid, tess.fid);
  });

  test("the same device asking again with the link it spent gets the same answer, and nothing else does", async () => {
    const send = (body: unknown) => fixture.network.fetch("/api/v1/welcome-back", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
    const ask = (code: string, device: Ed25519Key) => send({ code, deviceKey: toHex(device.publicKey), deviceSignature: device.signText(deviceText(host(), device.publicKey, code)) });
    const { code } = await as(alice).welcomeBack(tess.fid);
    const device = Ed25519Key.random();
    const signedIn = async () => (await as(alice).log()).filter((entry) => entry.action === "signed in with a welcome-back link").length;
    const before = await signedIn();
    const first = await ask(code, device);
    assert.equal(first.status, 200);
    const answer = await first.json();
    assert.deepEqual(answer, { fid: tess.fid, username: "tess", role: "member" });
    const again = await ask(code, device);
    assert.equal(again.status, 200, "an answer that was lost costs nothing");
    assert.deepEqual(await again.json(), answer);
    assert.equal(await signedIn(), before + 1, "the admin log says it once");
    assert.equal((await ask(code, Ed25519Key.random())).status, 404, "another device, the link spent");
    const newer = await as(alice).welcomeBack(tess.fid);
    assert.equal((await ask(newer.code, device)).status, 409, "a key the network has seen, with another link");
    await as(alice).welcomeBack(tess.fid, { signOut: true });
    assert.equal((await ask(code, device)).status, 409, "not once its device is signed out");
  });

  test("with signOut, the link also ends every device, and the passkeys with them", async () => {
    const uma = await open("uma", await invite());
    assert.equal(await uma.signIn(), "approved");
    const passkey = await uma.makePasskey();
    const { code } = await as(alice).welcomeBack(uma.fid, { signOut: true });
    await rejects(uma.feed(), 401);
    await rejects(NetworkClient.signInWithPasskey(host(), passkey), 401);
    const phone = await NetworkClient.openWelcomeBack(host(), code);
    assert.equal(await phone.signIn(), "approved");
    assert.deepEqual(await phone.passkeys(), []);
  });
});

describe("a device with a key of its own", () => {
  test("can name it, which its member sees, and which makes it no less than a device", async () => {
    const wren = await open("wren", await invite());
    assert.equal(await wren.signIn(), "approved");
    const passkey = await wren.makePasskey();
    const browser = NetworkClient.forNetwork(wren.identity, host());
    const joined = await fixture.network.fetch("/api/v1/join", { method: "POST", headers: { "content-type": "application/json" },
      body: JSON.stringify({ ...browser.joinRequest(), name: "  Chrome on Mac " }) });
    assert.equal(joined.status, 200);
    assert.equal(await browser.signIn(), "approved");
    const keys = await wren.keys();
    const named = keys.find((key) => key.key === toHex(browser.membership.networkKey.publicKey))!;
    assert.equal(named.name, "Chrome on Mac");
    assert.equal(named.label, null);
    assert.equal(keys.find((key) => key.current)!.name, undefined);
    assert.equal((await browser.passkeys()).length, 2, "it sees its member's passkeys");
    for (const one of await browser.passkeys()) await browser.removePasskey(one.id);
    await rejects(NetworkClient.signInWithPasskey(host(), passkey), 401);
    await wren.endKey(named.key);
    await rejects(browser.feed(), 401);
  });

  test("keeps no name sent with a label, which marks a browser a phone signed in", async () => {
    const browser = Ed25519Key.random();
    const request = { ...as(bob).joinRequest(), networkKey: toHex(browser.publicKey), networkApproval: approveNetworkKey(as(bob).identity, host(), browser),
      label: "Safari on Mac", name: "Not kept" };
    const joined = await fixture.network.fetch("/api/v1/join", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(request) });
    assert.equal(joined.status, 200);
    const key = (await as(bob).keys()).find((one) => one.key === toHex(browser.publicKey))!;
    assert.deepEqual([key.label, key.name], ["Safari on Mac", undefined]);
  });
});

describe("a device an account no longer uses", () => {
  test("stops counting toward its ten once its last key is ended", async () => {
    const vera = await open("vera", await invite());
    assert.equal(await vera.signIn(), "approved");
    const passkey = await vera.makePasskey();
    for (let round = 0; round < 12; round++) {
      const phone = await NetworkClient.signInWithPasskey(host(), passkey);
      assert.equal(await phone.signIn(), "approved");
      await vera.endKey(toHex(phone.membership.networkKey.publicKey));
      await rejects(phone.feed(), 401);
      await rejects(NetworkClient.forNetwork(phone.identity, host()).join(), 401);
    }
    assert.ok((await vera.feed()).posts, "and the device that ended them is untouched");
  });
});

describe("opening an account with a passkey in one call", () => {
  const fromBase64url = (text: string) => Uint8Array.from(atob(text.replaceAll("-", "+").replaceAll("_", "/")), (c) => c.charCodeAt(0));
  const origin = () => `http://${host()}`;
  const askOptions = (body: unknown) =>
    fixture.network.fetch("/api/v1/accounts/options", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) });

  test("options for a good invite and free name, then an account with a passkey in one call, which signs in a second device", async () => {
    const code = await invite({ uses: 1 });
    assert.equal((await askOptions({ invite: "NO-SUCH-CODE", username: "zara" })).status, 404);
    assert.equal((await askOptions({ invite: code, username: "feedback" })).status, 400);
    assert.equal((await askOptions({ invite: code, username: "bob" })).status, 409);

    const askedResponse = await askOptions({ invite: code, username: "Zara" });
    assert.equal(askedResponse.status, 200);
    const asked = (await askedResponse.json()) as AccountOptions & { excludeCredentials?: unknown };
    assert.equal(asked.rp.id, "localhost");
    assert.equal(asked.rp.name, "Cabin");
    assert.equal(fromBase64url(asked.user.id).length, 16);
    assert.equal(asked.user.name, "zara");
    assert.equal(asked.user.displayName, "zara");
    assert.deepEqual(asked.pubKeyCredParams, [{ type: "public-key", alg: -7 }]);
    assert.deepEqual(asked.authenticatorSelection, { residentKey: "required", userVerification: "required" });
    assert.equal(asked.attestation, "none");
    assert.equal(asked.timeout, 5 * 60 * 1000);
    assert.equal(asked.excludeCredentials, undefined);

    const { passkey, response: madePasskey } = SoftPasskey.make({
      rpId: asked.rp.id, origin: origin(), challenge: fromBase64url(asked.challenge), userId: fromBase64url(asked.user.id),
    });
    const { device, request } = accountRequest(host(), "zara", code);
    const body = { ...request, passkey: { clientDataJSON: madePasskey.clientDataJSON, attestationObject: madePasskey.attestationObject, label: "iPhone" } };
    const opened = await post(body);
    assert.equal(opened.status, 201);
    const account = (await opened.json()) as { fid: number; username: string; role: string };
    assert.equal(account.username, "zara");
    assert.equal(account.role, "member");

    // The same device sending the same body again gets 200 with the same account.
    const again = await post(body);
    assert.equal(again.status, 200);
    assert.deepEqual(await again.json(), account);

    // The invite is spent.
    const inviteRow = (await as(alice).invites()).find((item) => item.code === code)!;
    assert.equal(inviteRow.used, 1);
    assert.equal(inviteRow.usesLeft, 0);

    // One passkeys row for that fid, and that passkey lets a second device key in through /passkeys/signin.
    const firstDevice = NetworkClient.forNetwork({ fid: account.fid, custody: "", device, approval: { issuedAt: 0, signature: "" } }, host());
    assert.equal(await firstDevice.join(), "approved");
    assert.equal(await firstDevice.signIn(), "approved");
    const listed = await firstDevice.passkeys();
    assert.equal(listed.length, 1);
    assert.equal(listed[0]!.label, "iPhone");

    const secondDevice = await NetworkClient.signInWithPasskey(host(), passkey);
    assert.equal(secondDevice.fid, account.fid);
    assert.equal(await secondDevice.signIn(), "approved");
  });

  test("bad attestation, name taken in between, wrong-username challenge, and duplicate passkey ID write nothing", async () => {
    const code = await invite({ uses: 1 });
    const asked = (await (await askOptions({ invite: code, username: "milo" })).json()) as AccountOptions;

    // Bad attestation (wrong origin): 401, no member row, invite unspent.
    const bad = SoftPasskey.make(
      { rpId: asked.rp.id, origin: origin(), challenge: fromBase64url(asked.challenge), userId: fromBase64url(asked.user.id) },
      { origin: "https://evil.example" },
    ).response;
    const badRes = await post({ ...accountRequest(host(), "milo", code).request, passkey: { clientDataJSON: bad.clientDataJSON, attestationObject: bad.attestationObject } });
    assert.equal(badRes.status, 401);
    assert.equal(((await badRes.json()) as { code: string }).code, "passkey-refused");
    assert.ok(!(await as(alice).members()).some((member) => member.username === "milo"));
    assert.equal((await as(alice).invites()).find((item) => item.code === code)!.used, 0);

    // Challenge minted for another username: 401, nothing written.
    const wrongName = SoftPasskey.make({ rpId: asked.rp.id, origin: origin(), challenge: fromBase64url(asked.challenge), userId: fromBase64url(asked.user.id) }).response;
    const wrongNameRes = await post({ ...accountRequest(host(), "nina", code).request, passkey: { clientDataJSON: wrongName.clientDataJSON, attestationObject: wrongName.attestationObject } });
    assert.equal(wrongNameRes.status, 401);
    assert.ok(!(await as(alice).members()).some((member) => member.username === "nina"));
    assert.equal((await as(alice).invites()).find((item) => item.code === code)!.used, 0);

    // Passkey ID already on the network: 409, passkey-known, nothing written.
    const existing = await open("omar", await invite({ uses: 1 }));
    const clash = SoftPasskey.make({
      rpId: asked.rp.id, origin: origin(), challenge: fromBase64url(asked.challenge), userId: fromBase64url(asked.user.id), id: existing.passkey!.id,
    }).response;
    const clashRes = await post({ ...accountRequest(host(), "milo", code).request, passkey: { clientDataJSON: clash.clientDataJSON, attestationObject: clash.attestationObject } });
    assert.equal(clashRes.status, 409);
    assert.equal(((await clashRes.json()) as { code: string }).code, "passkey-known");
    assert.ok(!(await as(alice).members()).some((member) => member.username === "milo"));
    assert.equal((await as(alice).invites()).find((item) => item.code === code)!.used, 0);

    // Name taken between options and open: 409, nothing written, invite unspent.
    await open("milo", await invite({ uses: 1 }));
    const good = SoftPasskey.make({ rpId: asked.rp.id, origin: origin(), challenge: fromBase64url(asked.challenge), userId: fromBase64url(asked.user.id) }).response;
    const takenRes = await post({ ...accountRequest(host(), "milo", code).request, passkey: { clientDataJSON: good.clientDataJSON, attestationObject: good.attestationObject } });
    assert.equal(takenRes.status, 409);
    assert.equal(((await takenRes.json()) as { code: string }).code, "username-taken");
    assert.equal((await as(alice).invites()).find((item) => item.code === code)!.used, 0);
  });
});
