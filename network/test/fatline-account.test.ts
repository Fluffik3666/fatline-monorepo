import assert from "node:assert/strict";
import { beforeEach, describe, test } from "node:test";
import { NetworkClient } from "../client/client.ts";
import { isReserved, networkConfig } from "../client/deploy-config.ts";
import { accountRequest, Ed25519Key } from "../client/keys.ts";
import { SoftPasskey } from "../client/passkey.ts";
import { deviceText } from "../src/protocol/approvals.ts";
import { toHex } from "../src/protocol/protobuf.ts";
import { alice, bob, carol, erin, useCabin } from "./fixtures.ts";

/**
 * Joining and signing in with the Fatline passkey, on the real Worker with a stand-in for the account
 * service (fake-account.ts), which finds a passkey by its user handle.
 */

type Body = Record<string, any>;
interface Answer { status: number; body: Body }

const fixture = useCabin({ FATLINE_ACCOUNT: "on" });
const { as } = fixture;
const host = () => fixture.network.host;
const fromUrl = (text: string) => Uint8Array.from(atob(text.replaceAll("-", "+").replaceAll("_", "/")), (c) => c.charCodeAt(0));

async function call(path: string, body?: unknown, token?: string, method = body === undefined ? "GET" : "POST"): Promise<Answer> {
  const response = await fixture.network.fetch(`/api/v1${path}`, {
    method, headers: { "content-type": "application/json", ...(token ? { authorization: `Bearer ${token}` } : {}) },
    ...(body === undefined ? {} : { body: JSON.stringify(body) }),
  });
  const text = await response.text();
  return { status: response.status, body: text ? (JSON.parse(text) as Body) : {} };
}
/** What the network asked the account service since the last look, and any change to how it answers. */
async function service(change: Body = {}): Promise<{ calls: string[]; members: Record<string, string>; pass: string }> {
  return (await (await fixture.network.fetch("/__test/account", { method: "POST", body: JSON.stringify(change) })).json()) as never;
}
const invite = async (options: Parameters<NetworkClient["createInvite"]>[0] = {}) => (await as(alice).createInvite(options)).code;
const idOf = async (fid: number) => (await fixture.network.sql<{ id: string | null }>(`SELECT fatline_account AS id FROM members WHERE fid = ${fid}`))[0]?.id ?? null;
const outbox = () => fixture.network.sql<{ network_id: string; action: string }>("SELECT network_id, action FROM fatline_outbox");
const bare = (device: Ed25519Key) => toHex(device.publicKey).slice(2);

/** Makes a Fatline passkey on the join page, and what the page sends with it. */
async function makePasskey(code: string, username: string, device = Ed25519Key.random()) {
  const asked = await call("/accounts/options", { invite: code, username, fatline: true, deviceKey: toHex(device.publicKey) });
  assert.equal(asked.status, 200, JSON.stringify(asked.body));
  const { passkey, response } = SoftPasskey.make({ rpId: asked.body.rp.id, origin: `http://${host()}`, challenge: fromUrl(asked.body.challenge), userId: fromUrl(asked.body.user.id) });
  const made = { clientDataJSON: response.clientDataJSON, attestationObject: response.attestationObject, label: "Test" };
  return { device, passkey, fatline: { account: asked.body.account as string, made } };
}
const open = (code: string, username: string, device: Ed25519Key, fatline: unknown) =>
  call("/accounts", { ...accountRequest(host(), username, code, new Date(), device).request, fatline });
async function join(username: string) {
  const code = await invite();
  const { device, passkey, fatline } = await makePasskey(code, username);
  const answer = await open(code, username, device, fatline);
  assert.equal(answer.status, 201, JSON.stringify(answer.body));
  return { device, passkey, fid: answer.body.fid as number };
}
/** What a device sends to be let in with a passkey, for `purpose`. */
async function using(passkey: SoftPasskey, purpose: string, device = Ed25519Key.random()) {
  const asked = await call("/fatline-account/options", { deviceKey: toHex(device.publicKey), purpose });
  assert.equal(asked.status, 200);
  const used = passkey.use({ origin: `http://${host()}`, challenge: fromUrl(asked.body.challenge) });
  return {
    device,
    body: {
      passkey: { ...used, id: used.userHandle }, deviceKey: toHex(device.publicKey),
      deviceSignature: device.signText(deviceText(host(), device.publicKey, asked.body.challenge)),
    },
  };
}
const passing = (pass: string, device: Ed25519Key) => ({ pass, deviceKey: toHex(device.publicKey), deviceSignature: device.signText(deviceText(host(), device.publicKey, pass)) });

beforeEach(async () => {
  await service({ failing: null, vars: { FATLINE_ACCOUNT: "on", OLD_PASSKEYS: "", INVITES_OPEN_APP: "", SET_UP_REQUIRED: "", MIN_IPHONE_BUILD: "" } });
});

describe("joining", () => {
  test("makes a member with a Fatline passkey, and puts the network on their list", async () => {
    const { fid } = await join("ada");
    const id = await idOf(fid);
    const { calls, members } = await service();
    assert.deepEqual(calls, ["createOptions", "create", `joined ${id}`]);
    assert.equal(members[id!], "Cabin");
    assert.deepEqual(await outbox(), []);
    assert.deepEqual(await fixture.network.sql(`SELECT id FROM passkeys WHERE fid = ${fid}`), [], "no passkey of this network's own");
  });

  test("a name taken after the passkey was made costs no second one", async () => {
    const code = await invite();
    const { device, fatline } = await makePasskey(code, "grace");
    await NetworkClient.openAccount(host(), { invite: await invite(), username: "grace" });
    const taken = await open(code, "grace", device, fatline);
    assert.deepEqual([taken.status, taken.body.code], [409, "username-taken"]);
    assert.ok(taken.body.joinPass);
    const { joinPass } = taken.body;
    assert.equal((await open(code, "grace", device, { joinPass })).body.code, "username-taken");
    assert.equal((await open(code, "grace-h", Ed25519Key.random(), { joinPass })).body.code, "join-pass-expired", "it's for that device only");
    assert.equal((await open(code, "grace-h", device, { joinPass: joinPass.slice(0, -2) + (joinPass.endsWith("AA") ? "BB" : "AA") })).status, 401);
    const joined = await open(code, "grace-h", device, { joinPass });
    assert.equal(joined.status, 201);
    assert.deepEqual(await open(code, "grace-h", device, { joinPass }), { status: 200, body: joined.body }, "asked again, the same answer");
    assert.equal((await service()).calls.filter((name) => name === "create").length, 1);
  });

  test("someone who never heard they were in, and tries another username, gets the account they made", async () => {
    const code = await invite({ uses: 5 });
    const { device, fatline } = await makePasskey(code, "gwen");
    const first = await open(code, "gwen", device, fatline);
    assert.equal(first.status, 201);
    assert.deepEqual(await open(code, "gwen-b", device, fatline), { status: 200, body: first.body });
    assert.deepEqual(await fixture.network.sql("SELECT username FROM members WHERE username LIKE 'gwen%'"), [{ username: "gwen" }]);
  });

  test("the next person in the same browser isn't handed the account the last one made", async () => {
    const code = await invite({ uses: 5 });
    const device = Ed25519Key.random();
    const passFor = async () => (await call("/fatline-account/check", passing((await service({ pass: [bare(device), "join", null] })).pass, device))).body.joinPass as string;
    const first = await passFor();
    assert.equal((await open(code, "nell", device, { joinPass: first })).status, 201);
    const second = await open(code, "otto", device, { joinPass: await passFor() });
    assert.deepEqual([second.status, second.body.code], [409, "device-known"]);
    assert.equal((await open(code, "nell-b", device, { joinPass: first })).body.username, "nell", "and she still gets hers");
  });

  test("a join pass ends after ten minutes", async () => {
    const code = await invite();
    const { device, fatline } = await makePasskey(code, "hedy");
    await fixture.network.sql(`UPDATE invites SET revoked = 1 WHERE code = '${code}'`);
    const refused = await open(code, "hedy", device, fatline);
    assert.equal(refused.status, 404);
    await fixture.network.advanceClock(601);
    try {
      const late = await call("/accounts", { ...accountRequest(host(), "hedy", await invite(), fixture.network.nowDate(), device).request, fatline: { joinPass: refused.body.joinPass } });
      assert.equal(late.body.code, "join-pass-expired");
    } finally {
      await fixture.network.advanceClock(-601);
    }
  });

  test("a bad request asks the account service nothing", async () => {
    const code = await invite();
    const { device, fatline } = await makePasskey(code, "ida");
    await service();
    const good = accountRequest(host(), "ida", code, new Date(), device).request;
    assert.equal((await call("/accounts", { ...good, username: "ivy", fatline })).status, 401, "signed for another name");
    assert.equal((await call("/accounts", { ...good, fatline: {} })).status, 400);
    assert.equal((await call("/accounts", { ...good, fatline, passkey: fatline.made })).status, 400);
    assert.equal((await call("/accounts/options", { invite: "NO-SUCH-CODE", username: "ida", fatline: true, deviceKey: good.deviceKey })).status, 404);
    assert.equal((await call("/accounts/options", { invite: code, username: "bob", fatline: true, deviceKey: good.deviceKey })).status, 409);
    assert.deepEqual((await service()).calls, []);
  });

  test("two at once with one join pass make one account", async () => {
    const code = await invite();
    const device = Ed25519Key.random();
    const { pass } = await service({ pass: [bare(device), "join", null, "joan"] });
    const { joinPass } = (await call("/fatline-account/check", passing(pass, device))).body;
    const answers = await Promise.all(["joan", "joan-b"].map((name) => open(code, name, device, { joinPass })));
    const made = await fixture.network.sql<{ fid: number }>("SELECT fid FROM members WHERE username IN ('joan', 'joan-b')");
    assert.equal(made.length, 1);
    // The second is told the device has an account already, or, when they overlap, which one it is.
    for (const { status, body } of answers) assert.ok(status === 409 ? body.code === "device-known" : (status === 201 || status === 200) && body.fid === made[0]!.fid, JSON.stringify(body));
  });
});

describe("with a Fatline passkey already", () => {
  test("someone new is told their name and joins with no second passkey", async () => {
    const device = Ed25519Key.random();
    const { pass } = await service({ pass: [bare(device), "join", null, "juniper"] });
    const checked = await call("/fatline-account/check", passing(pass, device));
    assert.equal(checked.status, 200);
    assert.equal(checked.body.name, "juniper");
    const joined = await open(await invite(), "juniper", device, { joinPass: checked.body.joinPass });
    assert.equal(joined.status, 201);
    const id = await idOf(joined.body.fid);
    assert.equal((await service()).members[id!], "Cabin");
  });

  test("a member who opens the invite again is signed in", async () => {
    const { passkey, fid } = await join("kay");
    const { body, device } = await using(passkey, "join");
    const checked = await call("/fatline-account/check", body);
    assert.deepEqual(checked, { status: 200, body: { signedIn: { fid, username: "kay", role: "member" } } });
    const rows = await fixture.network.sql(`SELECT fid, how FROM device_keys WHERE key = '${toHex(device.publicKey)}'`);
    assert.deepEqual(rows, [{ fid, how: "fatline" }]);
  });

  test("signs in by passkey and by pass, and says again that they're here", async () => {
    const { passkey, fid } = await join("lynn");
    const id = await idOf(fid);
    await service();
    const { body } = await using(passkey, "signin");
    assert.deepEqual(await call("/fatline-account/signin", body), { status: 200, body: { fid, username: "lynn", role: "member" } });
    assert.deepEqual((await service()).calls, ["getOptions", "use", `joined ${id}`]);
    assert.equal((await call("/fatline-account/signin", body)).status, 401, "the challenge is spent");
    const device = Ed25519Key.random();
    const { pass } = await service({ pass: [bare(device), "signin", body.passkey.id] });
    assert.equal((await call("/fatline-account/signin", passing(pass, device))).body.fid, fid);
    const other = Ed25519Key.random();
    const { pass: stolen } = await service({ pass: [bare(device), "signin", body.passkey.id] });
    assert.equal((await call("/fatline-account/signin", passing(stolen, other))).body.code, "passkey-refused", "a pass is for one device");
    const { body: joining } = await using(passkey, "join");
    assert.equal((await call("/fatline-account/signin", joining)).status, 401, "a challenge is for one purpose");
  });

  test("a bad device signature or both ways at once spends nothing", async () => {
    const { passkey } = await join("mary");
    const { body } = await using(passkey, "signin");
    await service();
    const wrong = await call("/fatline-account/signin", { ...body, deviceKey: toHex(Ed25519Key.random().publicKey) });
    assert.deepEqual([wrong.status, wrong.body.code], [401, "device-refused"]);
    assert.equal((await call("/fatline-account/signin", { ...body, pass: "A".repeat(22) })).status, 400);
    assert.deepEqual((await service()).calls, []);
    assert.equal((await call("/fatline-account/signin", body)).status, 200, "so it still works");
  });

  test("someone who isn't a member is told so, and the network comes off their list", async () => {
    const device = Ed25519Key.random();
    const { pass } = await service({ pass: [bare(device), "signin", null] });
    const answer = await call("/fatline-account/signin", passing(pass, device));
    assert.deepEqual([answer.status, answer.body.code], [401, "fatline-not-member"]);
    assert.match(answer.body.message, /isn't set up in Cabin yet/);
    assert.match((await service()).calls.at(-1)!, /^left /);
  });
});

describe("a member from before", () => {
  test("links their Fatline passkey once, from their own device", async () => {
    const member = as(bob);
    const token = member.membership.token!;
    const device = member.identity.device;
    assert.equal((await call("/network", undefined, token)).body.you.fatlineLinked, false);
    const linking = async (key: Ed25519Key, credential: string | null = null) => {
      const { pass } = await service({ pass: [bare(key), "link", credential] });
      return call("/fatline-account/link", { pass }, token);
    };
    assert.equal((await linking(Ed25519Key.random())).status, 401, "another device's pass");
    assert.equal(await idOf(bob.fid), null);
    assert.deepEqual(await linking(device), { status: 200, body: { fatlineLinked: true } });
    const id = await idOf(bob.fid);
    assert.equal((await service()).members[id!], "Cabin");
    assert.equal((await call("/network", undefined, token)).body.you.fatlineLinked, true);
    const again = await linking(device);
    assert.deepEqual([again.status, again.body.code], [409, "fatline-linked"]);
    assert.equal(await idOf(bob.fid), id, "never replaced");
    assert.equal((await call("/fatline-account/link", { pass: "A".repeat(22) })).status, 401, "signed in only");
  });

  test("can't link one that's someone else's here", async () => {
    const { passkey, fid } = await join("nora");
    const member = as(carol);
    const { body } = await using(passkey, "link", member.identity.device);
    const answer = await call("/fatline-account/link", { passkey: body.passkey }, member.membership.token!);
    assert.deepEqual([answer.status, answer.body.code], [409, "fatline-linked"]);
    assert.equal(await idOf(carol.fid), null);
    assert.ok(await idOf(fid));
  });

  test("back by a welcome-back link, makes one once and keeps it", async () => {
    const olive = await NetworkClient.openAccount(host(), { invite: await invite(), username: "olive" });
    const { code } = await as(alice).welcomeBack(olive.fid, { signOut: true });
    const back = await NetworkClient.openWelcomeBack(host(), code);
    await back.signIn();
    const token = back.membership.token!;
    const account = { fid: olive.fid };
    await service();
    const asked = await call("/fatline-account/link/options", {}, token);
    assert.deepEqual([asked.status, asked.body.user.name], [200, "olive"]);
    const { passkey, response } = SoftPasskey.make({ rpId: asked.body.rp.id, origin: `http://${host()}`, challenge: fromUrl(asked.body.challenge), userId: fromUrl(asked.body.user.id) });
    const fatline = { account: asked.body.account, made: { clientDataJSON: response.clientDataJSON, attestationObject: response.attestationObject } };
    assert.equal((await call("/fatline-account/link", { fatline, pass: "A".repeat(22) }, token)).status, 400);
    assert.equal((await call("/fatline-account/link", { fatline })).status, 401, "signed in only");
    assert.deepEqual(await call("/fatline-account/link", { fatline }, token), { status: 200, body: { fatlineLinked: true } });
    const id = await idOf(account.fid);
    assert.equal((await service()).members[id!], "Cabin");
    const again = await call("/fatline-account/link/options", {}, token);
    assert.deepEqual([again.status, again.body.code], [409, "fatline-linked"]);
    const signedIn = await call("/fatline-account/signin", (await using(passkey, "signin")).body);
    assert.equal(signedIn.body.fid, account.fid);
  });

  test("shows as Not switched to the admin until then", async () => {
    const link = new URL(await as(alice).adminLink());
    const cookie = ((await fixture.network.fetch(link.pathname + link.search, { redirect: "manual" })).headers.get("set-cookie") ?? "").split(";")[0]!;
    const page = async () => (await fixture.network.fetch("/admin/members", { headers: { cookie } })).text();
    const row = (html: string, fid: number) => new RegExp(`id="m${fid}">.*?</summary>`, "s").exec(html)![0];
    const html = await page();
    assert.doesNotMatch(row(html, bob.fid), /Not switched|No passkey/);
    assert.match(row(html, carol.fid), /Not switched/);
    await service({ vars: { FATLINE_ACCOUNT: "off" } });
    assert.doesNotMatch(await page(), /Not switched/);
  });
});

describe("leaving", () => {
  const signedIn = async (username: string) => {
    const { device, passkey, fid } = await join(username);
    const client = NetworkClient.forNetwork({ fid, custody: "", device, approval: { issuedAt: 0, signature: "" } }, host());
    await client.join();
    await client.signIn();
    return { client, passkey, fid, id: (await idOf(fid))! };
  };

  test("takes the network off their list, whether they left, were signed out or were removed", async () => {
    const left = await signedIn("olga");
    const out = await signedIn("pia");
    const removed = await signedIn("quinn");
    await service();
    const admin = as(alice).membership.token!;
    assert.equal((await call("/leave", {}, left.client.membership.token!)).status, 204);
    assert.equal((await call(`/admin/members/${out.fid}/sign-out`, {}, admin)).status, 204);
    assert.equal((await call(`/admin/members/${removed.fid}/remove`, {}, admin)).status, 204);
    const { calls, members } = await service();
    assert.deepEqual(calls, [left, out, removed].map(({ id }) => `left ${id}`));
    for (const { id } of [left, out, removed]) assert.equal(members[id], undefined);
    assert.deepEqual(await outbox(), []);
    assert.equal(await idOf(out.fid), null);
    const { body } = await using(out.passkey, "signin");
    assert.equal((await call("/fatline-account/signin", body)).body.code, "fatline-not-member", "signed out everywhere means here too");
  });

  test("is kept until the account service hears it, with the switch off too", async () => {
    const { client, id } = await signedIn("rosa");
    await service({ failing: "down" });
    assert.equal((await call("/leave", {}, client.membership.token!)).status, 204, "leaving works regardless");
    assert.deepEqual(await outbox(), [{ network_id: id, action: "left" }]);
    await fixture.network.runHourly(fixture.network.now());
    assert.equal((await outbox()).length, 1);
    await service({ failing: null, vars: { FATLINE_ACCOUNT: "off" } });
    await fixture.network.runHourly(fixture.network.now());
    assert.deepEqual(await outbox(), []);
    assert.equal((await service()).members[id], undefined);
  });

  test("coming back while that waits still puts the network on their list", async () => {
    const { client, passkey, id } = await signedIn("tara");
    await service({ failing: "down" });
    assert.equal((await call("/leave", {}, client.membership.token!)).status, 204);
    await service({ failing: null });
    await fixture.network.advanceClock(5);
    try {
      const device = Ed25519Key.random();
      const { body } = await using(passkey, "join", device);
      const { joinPass } = (await call("/fatline-account/check", body)).body;
      const { body: signin } = await using(passkey, "signin");
      assert.equal((await call("/fatline-account/signin", signin)).body.code, "fatline-not-member");
      await fixture.network.runHourly(fixture.network.now());
      assert.deepEqual(await outbox(), [], "the old leaving was heard in between");
      const code = await invite();
      const joined = await call("/accounts", { ...accountRequest(host(), "tara", code, fixture.network.nowDate(), device).request, fatline: { joinPass } });
      assert.equal(joined.status, 201);
      assert.equal((await service()).members[id], "Cabin");
      // A leaving that was already on its way when they joined.
      await fixture.network.sql(`INSERT INTO fatline_outbox VALUES ('${id}', 'left', ${fixture.network.now() - 5})`);
      await fixture.network.runHourly(fixture.network.now());
      assert.equal((await service()).members[id], "Cabin");
      assert.deepEqual(await outbox(), []);
    } finally {
      await fixture.network.advanceClock(-5);
    }
  });

  test("a member can take the passkey off their account, and set one up again", async () => {
    const { client, passkey, fid, id } = await signedIn("uri");
    const token = client.membership.token!;
    assert.equal((await call("/fatline-account/link", undefined, token, "DELETE")).status, 204);
    assert.equal(await idOf(fid), null);
    assert.equal((await service()).members[id], undefined);
    assert.equal((await call("/fatline-account/link", undefined, token, "DELETE")).status, 404);
    assert.equal((await call("/network", undefined, token)).body.you.fatlineLinked, false);
    const { body } = await using(passkey, "link", client.identity.device);
    assert.equal((await call("/fatline-account/link", { passkey: body.passkey }, token)).status, 200);
    assert.equal(await idOf(fid), id);
  });

  test("a join nobody heard is retried for a day", async () => {
    const id = "B".repeat(22);
    const add = () => fixture.network.sql(`INSERT INTO fatline_outbox VALUES ('${id}', 'joined', ${fixture.network.now()})`);
    await add();
    await fixture.network.runHourly(fixture.network.now());
    assert.equal((await outbox()).length, 1, "refused, so kept");
    await fixture.network.runHourly(fixture.network.now() + 25 * 3600);
    assert.deepEqual(await outbox(), []);
  });
});

describe("the account service", () => {
  test("being down is a 503, and its own words go no further", async () => {
    await service({ failing: "D1_ERROR: secret things" });
    const answer = await call("/fatline-account/options", { deviceKey: toHex(Ed25519Key.random().publicKey), purpose: "signin" });
    assert.deepEqual([answer.status, answer.body.code], [503, "fatline-account-down"]);
    assert.doesNotMatch(answer.body.message, /secret/);
  });

  test("its codes come out in the network's words", async () => {
    for (const [code, status, said] of [["too-late", 401, "passkey-refused"], ["refused", 401, "passkey-refused"], ["unknown", 401, "fatline-unknown"], ["copied", 401, "passkey-copied"], ["made", 409, "fatline-made"]] as const) {
      await service({ failing: code });
      const answer = await call("/fatline-account/options", { deviceKey: toHex(Ed25519Key.random().publicKey), purpose: "link" });
      assert.deepEqual([answer.status, answer.body.code], [status, said]);
    }
  });

  test("the network's own ID for someone goes to nobody", async () => {
    const { fid } = await join("sara");
    const id = (await idOf(fid))!;
    const token = as(erin).membership.token!;
    for (const path of ["/members", "/network", "/feed"]) assert.ok(!JSON.stringify((await call(path, undefined, token)).body).includes(id), path);
  });
});

describe("the switches", () => {
  test("off, there's no route and no field", async () => {
    const code = await invite();
    const token = as(erin).membership.token!;
    const read = async () => [(await call("/")).body, (await call(`/invites/${code}`)).body, (await call("/network", undefined, token)).body];
    for (const body of await read()) assert.equal(body.fatlineAccount, true);
    await service({ vars: { FATLINE_ACCOUNT: "off", OLD_PASSKEYS: "off" } });
    const [root, invited, network] = await read();
    for (const body of [root!, invited!, network!]) assert.ok(!("fatlineAccount" in body) && !("oldPasskeysOff" in body));
    assert.ok(!("fatlineLinked" in network!.you));
    const deviceKey = toHex(Ed25519Key.random().publicKey);
    for (const path of ["options", "check", "signin"]) assert.equal((await call(`/fatline-account/${path}`, { deviceKey })).body.code, "fatline-account-off");
    assert.equal((await call("/fatline-account/link", {}, token)).body.code, "fatline-account-off");
    assert.equal((await call("/accounts/options", { invite: code, username: "tess", fatline: true, deviceKey })).body.code, "fatline-account-off");
    assert.equal((await call("/passkeys/signin/options", { deviceKey })).status, 200, "OLD_PASSKEYS does nothing alone");
    assert.equal((await call("/accounts/options", { invite: code, username: "tess" })).status, 200);
  });

  test("OLD_PASSKEYS=off ends this network's own, and loses none", async () => {
    const token = as(erin).membership.token!;
    const deviceKey = toHex(Ed25519Key.random().publicKey);
    const before = (await call("/passkeys", undefined, token)).body.passkeys;
    assert.ok(before.length > 0);
    assert.equal((await call(`/invites/${await invite()}`)).body.oldPasskeysOff, undefined);
    await service({ vars: { OLD_PASSKEYS: "off" } });
    assert.equal((await call(`/invites/${await invite()}`)).body.oldPasskeysOff, true);
    assert.equal((await call("/network", undefined, token)).body.oldPasskeysOff, true);
    assert.deepEqual((await call("/passkeys", undefined, token)).body, { passkeys: [] });
    for (const path of ["/passkeys/signin/options", "/passkeys/signin"]) {
      const answer = await call(path, { deviceKey });
      assert.deepEqual([answer.status, answer.body.code], [401, "old-passkeys-off"]);
    }
    for (const path of ["/passkeys/options", "/passkeys", "/passkeys/check/options", "/passkeys/check"]) {
      const answer = await call(path, {}, token);
      assert.deepEqual([answer.status, answer.body.code], [409, "old-passkeys-off"], path);
    }
    assert.equal((await call("/accounts/options", { invite: await invite(), username: "uma" })).body.code, "old-passkeys-off");
    await service({ vars: { OLD_PASSKEYS: "" } });
    assert.deepEqual((await call("/passkeys", undefined, token)).body.passkeys, before);
  });
});

describe("moving everyone", () => {
  /** An older passkey of `fid`'s, and a try at signing a new device in with it. */
  async function older(token: string) {
    const asked = (await call("/passkeys/options", {}, token)).body;
    const { passkey, response } = SoftPasskey.make({ rpId: asked.rp.id, origin: `http://${host()}`, challenge: fromUrl(asked.challenge), userId: fromUrl(asked.user.id) });
    assert.equal((await call("/passkeys", { clientDataJSON: response.clientDataJSON, attestationObject: response.attestationObject }, token)).status, 201);
    return async () => {
      const device = Ed25519Key.random();
      const { challenge } = (await call("/passkeys/signin/options", { deviceKey: toHex(device.publicKey) })).body;
      const { userHandle: _, ...used } = passkey.use({ origin: `http://${host()}`, challenge: fromUrl(challenge) });
      return call("/passkeys/signin", { ...used, deviceKey: toHex(device.publicKey), deviceSignature: device.signText(deviceText(host(), device.publicKey, challenge)) });
    };
  }

  test("a member's older passkeys stop once theirs is set up, nobody else's do, and taking it off brings them back", async () => {
    const [mine, other] = [as(carol), as(erin)].map((each) => ({ token: each.membership.token!, device: each.identity.device }));
    const [signIn, theirs] = [await older(mine!.token), await older(other!.token)];
    assert.equal((await signIn()).status, 200);
    const { pass } = await service({ pass: [bare(mine!.device), "link", null] });
    assert.equal((await call("/fatline-account/link", { pass }, mine!.token)).status, 200);
    const refused = await signIn();
    assert.deepEqual([refused.status, refused.body.code], [401, "old-passkeys-off"]);
    assert.equal((await call("/network", undefined, mine!.token)).body.oldPasskeysOff, true);
    assert.deepEqual((await call("/passkeys", undefined, mine!.token)).body, { passkeys: [] });
    for (const path of ["/passkeys/options", "/passkeys", "/passkeys/check/options", "/passkeys/check"]) assert.equal((await call(path, {}, mine!.token)).body.code, "old-passkeys-off", path);
    assert.equal((await theirs()).status, 200);
    assert.equal((await call("/network", undefined, other!.token)).body.oldPasskeysOff, undefined);
    await service({ vars: { FATLINE_ACCOUNT: "off" } });
    assert.equal((await signIn()).status, 200, "the switch off is the way back");
    await service({ vars: { FATLINE_ACCOUNT: "on" } });
    assert.equal((await call("/fatline-account/link", undefined, mine!.token, "DELETE")).status, 204);
    assert.equal((await signIn()).status, 200);
  });

  test("SET_UP_REQUIRED asks only a member with none, and not where the switch is off", async () => {
    const token = as(erin).membership.token!;
    const asks = async () => (await call("/network", undefined, token)).body.setUpRequired;
    assert.equal(await asks(), undefined);
    await service({ vars: { SET_UP_REQUIRED: "on" } });
    assert.equal(await asks(), true);
    await service({ vars: { FATLINE_ACCOUNT: "off" } });
    assert.equal(await asks(), undefined);
    await service({ vars: { FATLINE_ACCOUNT: "on" } });
    const { pass } = await service({ pass: [bare(as(erin).identity.device), "link", null] });
    assert.equal((await call("/fatline-account/link", { pass }, token)).status, 200);
    assert.equal(await asks(), undefined);
  });

  test("MIN_IPHONE_BUILD asks an older iPhone build to update, and nothing else", async () => {
    const status = async (app: string | null) => (await fixture.network.fetch("/api/v1/", { headers: { "fatline-features": "left-farcaster,pq", ...(app === null ? {} : { "fatline-app": app }) } })).status;
    assert.equal(await status("iphone/0.5+76"), 200);
    await service({ vars: { MIN_IPHONE_BUILD: "77" } });
    assert.deepEqual(await Promise.all(["iphone/0.5+76", "iphone/0.5", "iPhone/0.5+9"].map(status)), [426, 426, 426]);
    assert.deepEqual(await Promise.all(["iphone/0.5+77", "iphone/0.6+100", null].map(status)), [200, 200, 200]);
    await service({ vars: { MIN_IPHONE_BUILD: "soon" } });
    assert.equal(await status("iphone/0.5+1"), 200);
  });
});

describe("deploying", () => {
  const template = { vars: { A: "1" }, assets: { directory: "x" }, build: {} };
  const config = (host: string | undefined) => networkConfig({ template, previous: null, name: "pine", host, databaseId: undefined, pictures: true, extra: { B: "2" } });

  test("only a network on fatline.tech reaches the account service, as itself", () => {
    assert.deepEqual(config("pine.fatline.tech").services, [{ binding: "ACCOUNT", service: "fatline-account", entrypoint: "Networks", props: { host: "pine.fatline.tech" } }]);
    for (const host of [undefined, "pine.example.com", "notfatline.tech", "fatline.tech.example.com"]) assert.ok(!("services" in config(host)), String(host));
    assert.deepEqual(config("pine.example.com").vars, { A: "1", B: "2", NETWORK_HOST: "pine.example.com" });
  });

  test("Fatline's own addresses are never a network's", () => {
    for (const name of ["account", "push", "www"]) assert.ok(isReserved(`${name}.fatline.tech`));
    assert.ok(!isReserved("pine.fatline.tech"));
  });
});
