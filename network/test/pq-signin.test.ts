import assert from "node:assert/strict";
import { before, describe, test } from "node:test";
import { NetworkClient } from "../client/client.ts";
import { accountRequest, approveNetworkKey, Ed25519Key, PQKey, signSession } from "../client/keys.ts";
import type { Identity } from "../client/keys.ts";
import { ADMIN_CODE } from "../client/local.ts";
import { SoftPasskey } from "../client/passkey.ts";
import type { TestNetwork } from "../client/local.ts";
import { deviceText, networkOrigin, pqKeyText, unixTime } from "../src/protocol/approvals.ts";
import { toHex } from "../src/protocol/protobuf.ts";
import { useNetwork } from "./fixtures.ts";

const fromBase64url = (text: string) => Uint8Array.from(atob(text.replaceAll("-", "+").replaceAll("_", "/")), (c) => c.charCodeAt(0));

async function postJSON(network: TestNetwork, path: string, body: unknown, headers: Record<string, string> = {}) {
  const response = await network.fetch(`/api/v1${path}`, {
    method: "POST",
    headers: { "content-type": "application/json", ...headers },
    body: JSON.stringify(body),
  });
  return { status: response.status, body: (await response.json()) as Record<string, any> };
}

function makePqPart(host: string, ed: Ed25519Key, pq: PQKey, issued: number) {
  const text = pqKeyText(host, ed.publicKey, pq.hash, issued);
  return {
    pqKey: toHex(pq.publicKey),
    signature: ed.signText(text),
    pqSignature: pq.signText(text),
  };
}

describe("post-quantum sign-in (PQ_REQUIRED off)", () => {
  const fixture = useNetwork({ PUSH_RELAYS: "https://push.fatline.tech" });
  let admin: NetworkClient;

  before(async () => {
    admin = await NetworkClient.openAccount(fixture.network.host, { invite: ADMIN_CODE, username: "alice", pq: true });
    assert.equal(await admin.signIn(), "approved");
  });

  test("GET / and GET /network omit pqRequired when PQ_REQUIRED is off", async () => {
    const root = (await (await fixture.network.fetch("/api/v1/")).json()) as Record<string, unknown>;
    assert.equal("pqRequired" in root, false);
    const info = (await admin.network()) as unknown as Record<string, unknown>;
    assert.equal("pqRequired" in info, false);
  });

  test("account, welcome-back, passkey sign-in, join, and session answer pq: true and retries ignore PQ", async () => {
    const network = fixture.network;
    const host = network.host;
    const invite = (await admin.createInvite({ uses: 1 })).code;

    // 1. POST /accounts with PQ
    const device = Ed25519Key.random();
    const devicePq = PQKey.random();
    const { request: accReq } = accountRequest(host, "bob", invite, new Date(), device, devicePq);
    const accOpts = await postJSON(network, "/accounts/options", { invite, username: "bob" });
    assert.equal(accOpts.status, 200);
    const accPk = SoftPasskey.make({
      rpId: (accOpts.body.rp as { id: string }).id,
      origin: networkOrigin(host),
      challenge: fromBase64url(accOpts.body.challenge as string),
      userId: fromBase64url((accOpts.body.user as { id: string }).id),
    }).response;
    const opened = await postJSON(network, "/accounts", { ...accReq, passkey: { clientDataJSON: accPk.clientDataJSON, attestationObject: accPk.attestationObject } });
    assert.equal(opened.status, 201);
    assert.equal(opened.body.pq, true);
    const fid = opened.body.fid as number;

    // Retry of POST /accounts without PQ ignores PQ and still answers pq: true from the row
    const { request: retryReq } = accountRequest(host, "bob", invite, new Date(), device);
    const retriedAcc = await postJSON(network, "/accounts", retryReq);
    assert.equal(retriedAcc.status, 200);
    assert.equal(retriedAcc.body.pq, true);
    assert.equal(retriedAcc.body.fid, fid);

    // 2. POST /join with PQ
    const identity: Identity = { fid, custody: "", device, devicePq, approval: { issuedAt: 0, signature: "" } };
    const netKey = Ed25519Key.random();
    const netPq = PQKey.random();
    const approval = approveNetworkKey(identity, host, netKey, new Date(), netPq.hash);
    const joinBody = {
      fid,
      deviceKey: toHex(device.publicKey),
      devicePqKey: toHex(devicePq.publicKey),
      networkKey: toHex(netKey.publicKey),
      networkApproval: approval,
    };
    const joined = await postJSON(network, "/join", joinBody);
    assert.equal(joined.status, 200);
    assert.equal(joined.body.status, "approved");
    assert.equal(joined.body.pq, true);

    // 3. POST /session with PQ
    const sessBody = { fid, networkKey: toHex(netKey.publicKey), ...signSession(fid, host, netKey, new Date(), netPq) };
    const sess = await postJSON(network, "/session", sessBody);
    assert.equal(sess.status, 200);
    assert.equal(sess.body.pq, true);
    assert.equal(typeof sess.body.token, "string");

    const bob = new NetworkClient(identity, {
      host, networkKey: netKey, networkPq: netPq, approval, token: sess.body.token as string, expires: sess.body.expires as number,
    });

    // GET /me/keys reports pq: true
    const keys = await bob.keys();
    assert.equal(keys.length, 1);
    assert.equal(keys[0]!.pq, true);

    // 4. POST /passkeys/signin with PQ + retry for live device ignoring PQ
    const passkey = await bob.makePasskey("Mac");
    const pkDev = Ed25519Key.random();
    const pkDevPq = PQKey.random();
    const pkDevKey = toHex(pkDev.publicKey);
    const opts = await postJSON(network, "/passkeys/signin/options", { deviceKey: pkDevKey });
    assert.equal(opts.status, 200);
    const challenge = opts.body.challenge as string;
    const pkSigned = await postJSON(network, "/passkeys/signin", {
      ...passkey.use({ origin: networkOrigin(host), challenge: fromBase64url(challenge) }),
      deviceKey: pkDevKey,
      deviceSignature: pkDev.signText(deviceText(host, pkDev.publicKey, challenge)),
      devicePqKey: toHex(pkDevPq.publicKey),
      devicePqSignature: pkDevPq.signText(deviceText(host, pkDev.publicKey, challenge, pkDevPq.hash)),
    });
    assert.equal(pkSigned.status, 200);
    assert.equal(pkSigned.body.pq, true);

    // Retry passkey sign-in for the same live device without PQ fields: ignores PQ and answers pq: true
    const opts2 = await postJSON(network, "/passkeys/signin/options", { deviceKey: pkDevKey });
    const challenge2 = opts2.body.challenge as string;
    const pkRetry = await postJSON(network, "/passkeys/signin", {
      ...passkey.use({ origin: networkOrigin(host), challenge: fromBase64url(challenge2) }),
      deviceKey: pkDevKey,
      deviceSignature: pkDev.signText(deviceText(host, pkDev.publicKey, challenge2)),
    });
    assert.equal(pkRetry.status, 200);
    assert.equal(pkRetry.body.pq, true);

    // 5. POST /welcome-back with PQ + retry ignoring PQ
    const wb = await admin.welcomeBack(fid);
    const wbDev = Ed25519Key.random();
    const wbDevPq = PQKey.random();
    const wbBody = {
      code: wb.code,
      deviceKey: toHex(wbDev.publicKey),
      deviceSignature: wbDev.signText(deviceText(host, wbDev.publicKey, wb.code)),
      devicePqKey: toHex(wbDevPq.publicKey),
      devicePqSignature: wbDevPq.signText(deviceText(host, wbDev.publicKey, wb.code, wbDevPq.hash)),
    };
    const wbRes = await postJSON(network, "/welcome-back", wbBody);
    assert.equal(wbRes.status, 200);
    assert.equal(wbRes.body.pq, true);

    // Retry welcome-back without PQ fields
    const wbRetry = await postJSON(network, "/welcome-back", {
      code: wb.code,
      deviceKey: toHex(wbDev.publicKey),
      deviceSignature: wbDev.signText(deviceText(host, wbDev.publicKey, wb.code)),
    });
    assert.equal(wbRetry.status, 200);
    assert.equal(wbRetry.body.pq, true);
  });

  test("bad PQ signature and missing PQ half answer 401 pq-refused", async () => {
    const network = fixture.network;
    const host = network.host;
    const invite = (await admin.createInvite({ uses: 1 })).code;
    const dev = Ed25519Key.random();
    const devPq = PQKey.random();

    // Missing devicePqSignature on /accounts
    const { request: reqMissing } = accountRequest(host, "carol", invite, new Date(), dev, devPq);
    const noSig = await postJSON(network, "/accounts", { ...reqMissing, devicePqSignature: undefined });
    assert.equal(noSig.status, 401);
    assert.equal(noSig.body.code, "pq-refused");

    // Bad devicePqSignature on /accounts (signed with wrong PQ key)
    const wrongPq = PQKey.random();
    const badAcc = await postJSON(network, "/accounts", {
      ...reqMissing,
      devicePqSignature: wrongPq.signText("wrong"),
    });
    assert.equal(badAcc.status, 401);
    assert.equal(badAcc.body.code, "pq-refused");

    // Invite is still unspent after 401 pq-refused
    const carolOpts = await postJSON(network, "/accounts/options", { invite, username: "carol" });
    assert.equal(carolOpts.status, 200);
    const carolPk = SoftPasskey.make({
      rpId: (carolOpts.body.rp as { id: string }).id,
      origin: networkOrigin(host),
      challenge: fromBase64url(carolOpts.body.challenge as string),
      userId: fromBase64url((carolOpts.body.user as { id: string }).id),
    }).response;
    const opened = await postJSON(network, "/accounts", { ...reqMissing, passkey: { clientDataJSON: carolPk.clientDataJSON, attestationObject: carolPk.attestationObject } });
    assert.equal(opened.status, 201);
    const fid = opened.body.fid as number;

    // Missing devicePqKey on /join for a PQ device
    const identity: Identity = { fid, custody: "", device: dev, devicePq: devPq, approval: { issuedAt: 0, signature: "" } };
    const netKey = Ed25519Key.random();
    const netPq = PQKey.random();
    const approval = approveNetworkKey(identity, host, netKey, new Date(), netPq.hash);
    const joinNoPq = await postJSON(network, "/join", {
      fid,
      deviceKey: toHex(dev.publicKey),
      networkKey: toHex(netKey.publicKey),
      networkApproval: approval,
    });
    assert.equal(joinNoPq.status, 401);
    assert.equal(joinNoPq.body.code, "pq-refused");

    // Bad pqSignature on /join
    const joinBadSig = await postJSON(network, "/join", {
      fid,
      deviceKey: toHex(dev.publicKey),
      devicePqKey: toHex(devPq.publicKey),
      networkKey: toHex(netKey.publicKey),
      networkApproval: { ...approval, pqSignature: wrongPq.signText("wrong") },
    });
    assert.equal(joinBadSig.status, 401);
    assert.equal(joinBadSig.body.code, "pq-refused");

    // Valid join, then test /session missing PQ half and bad PQ signature
    const okJoin = await postJSON(network, "/join", {
      fid,
      deviceKey: toHex(dev.publicKey),
      devicePqKey: toHex(devPq.publicKey),
      networkKey: toHex(netKey.publicKey),
      networkApproval: approval,
    });
    assert.equal(okJoin.status, 200);

    const sessNoPq = await postJSON(network, "/session", {
      fid, networkKey: toHex(netKey.publicKey), ...signSession(fid, host, netKey),
    });
    assert.equal(sessNoPq.status, 401);
    assert.equal(sessNoPq.body.code, "pq-refused");

    const sessBadSig = await postJSON(network, "/session", {
      fid,
      networkKey: toHex(netKey.publicKey),
      ...signSession(fid, host, netKey, new Date(), netPq),
      pqSignature: wrongPq.signText("wrong"),
    });
    assert.equal(sessBadSig.status, 401);
    assert.equal(sessBadSig.body.code, "pq-refused");
  });

  test("join with networkApproval.pq from a device without pq stores nothing", async () => {
    const network = fixture.network;
    const host = network.host;
    const invite = (await admin.createInvite({ uses: 1 })).code;
    const legacy = await NetworkClient.openAccount(host, { invite, username: "dave", pq: false });
    assert.equal(await legacy.signIn(), "approved");

    // Try joining a new network key with networkApproval.pq from a non-PQ device
    const extraKey = Ed25519Key.random();
    const extraPq = PQKey.random();
    const approval = approveNetworkKey(legacy.identity, host, extraKey);
    const joined = await postJSON(network, "/join", {
      fid: legacy.fid,
      deviceKey: toHex(legacy.identity.device.publicKey),
      networkKey: toHex(extraKey.publicKey),
      networkApproval: { ...approval, pq: toHex(extraPq.hash) },
    });
    assert.equal(joined.status, 200);
    assert.equal(joined.body.pq, undefined);

    // GET /me/keys shows pq: false for both keys
    const keys = await legacy.keys();
    assert.ok(keys.every((k) => k.pq === false));
  });

  test("POST /me/pq sets both parts, answers 200 again, 409 pq-set, and refuses device part for scan-linked key", async () => {
    const network = fixture.network;
    const host = network.host;
    const invite = (await admin.createInvite({ uses: 1 })).code;
    const erin = await NetworkClient.openAccount(host, { invite, username: "erin", pq: false });
    assert.equal(await erin.signIn(), "approved");
    assert.equal((await erin.keys())[0]!.pq, false);

    const netPq = PQKey.random();
    const devPq = PQKey.random();
    const issued = unixTime();
    const headers = { authorization: `Bearer ${erin.membership.token}` };

    // Set both parts
    const moved = await postJSON(network, "/me/pq", {
      issued,
      network: makePqPart(host, erin.membership.networkKey, netPq, issued),
      device: makePqPart(host, erin.identity.device, devPq, issued),
    }, headers);
    assert.equal(moved.status, 200);
    assert.deepEqual(moved.body, { network: true, device: true });
    assert.equal((await erin.keys())[0]!.pq, true);

    // Same hashes again -> 200
    const again = await postJSON(network, "/me/pq", {
      issued,
      network: makePqPart(host, erin.membership.networkKey, netPq, issued),
      device: makePqPart(host, erin.identity.device, devPq, issued),
    }, headers);
    assert.equal(again.status, 200);
    assert.deepEqual(again.body, { network: true, device: true });

    // Different network hash -> 409 pq-set
    const conflictNet = await postJSON(network, "/me/pq", {
      issued,
      network: makePqPart(host, erin.membership.networkKey, PQKey.random(), issued),
    }, headers);
    assert.equal(conflictNet.status, 409);
    assert.equal(conflictNet.body.code, "pq-set");

    // Different device hash -> 409 pq-set
    const conflictDev = await postJSON(network, "/me/pq", {
      issued,
      network: makePqPart(host, erin.membership.networkKey, netPq, issued),
      device: makePqPart(host, erin.identity.device, PQKey.random(), issued),
    }, headers);
    assert.equal(conflictDev.status, 409);
    assert.equal(conflictDev.body.code, "pq-set");

    // Scan-linked browser key: device part is refused, network part succeeds
    erin.identity.devicePq = devPq;
    const browserKey = Ed25519Key.random();
    assert.equal(await erin.approveBrowser(browserKey.publicKey, "Safari on Mac"), "approved");
    const browserSess = await postJSON(network, "/session", {
      fid: erin.fid,
      networkKey: toHex(browserKey.publicKey),
      ...signSession(erin.fid, host, browserKey),
    });
    assert.equal(browserSess.status, 200);
    const browserHeaders = { authorization: `Bearer ${browserSess.body.token}` };
    const browserPq = PQKey.random();

    const badBrowserDev = await postJSON(network, "/me/pq", {
      issued,
      network: makePqPart(host, browserKey, browserPq, issued),
      device: makePqPart(host, erin.identity.device, devPq, issued),
    }, browserHeaders);
    assert.equal(badBrowserDev.status, 403);
    assert.equal(badBrowserDev.body.code, "refused");

    const okBrowserNet = await postJSON(network, "/me/pq", {
      issued,
      network: makePqPart(host, browserKey, browserPq, issued),
    }, browserHeaders);
    assert.equal(okBrowserNet.status, 200);
    assert.deepEqual(okBrowserNet.body, { network: true, device: false });
  });

  test("join with PQ, push, name, and custody deviceApproval stays under 16 KB", async () => {
    const network = fixture.network;
    const host = network.host;
    const netKey = Ed25519Key.random();
    const netPq = PQKey.random();
    const body = {
      fid: admin.fid,
      deviceKey: toHex(admin.identity.device.publicKey),
      devicePqKey: toHex(admin.identity.devicePq!.publicKey),
      networkKey: toHex(netKey.publicKey),
      networkApproval: approveNetworkKey(admin.identity, host, netKey, new Date(), netPq.hash),
      name: "Ada's iPhone 17 Pro",
      push: {
        relay: "https://push.fatline.tech",
        handle: "a".repeat(22),
        key: "0x" + "11".repeat(32),
        tz: "America/Los_Angeles",
      },
      deviceApproval: {
        issuedAt: unixTime(),
        signature: "0x" + "22".repeat(65),
      },
    };
    const size = new TextEncoder().encode(JSON.stringify(body)).length;
    assert.ok(size < 16 * 1024, `expected join body under 16 KB, got ${size} bytes`);
    const joined = await postJSON(network, "/join", body);
    assert.equal(joined.status, 200);
    assert.equal(joined.body.pq, true);
  });

  test("the /w/ scan link page passes valid pq on to fatline://open and drops malformed pq", async () => {
    const network = fixture.network;
    const key = "0x" + "ab".repeat(32);
    const pq = "0x" + "CD".repeat(32);
    const okRes = await network.fetch(`/w/${key}?name=Chrome&pq=${pq}`);
    assert.equal(okRes.status, 200);
    const okHtml = await okRes.text();
    assert.ok(okHtml.includes(`&amp;pq=${pq.toLowerCase()}`), "valid pq passed lowercase to fatline://open");

    const badRes = await network.fetch(`/w/${key}?pq=not-a-hash`);
    assert.equal(badRes.status, 200);
    const badHtml = await badRes.text();
    assert.ok(!badHtml.includes("pq="), "malformed pq is not passed");
  });
});

describe("post-quantum sign-in (PQ_REQUIRED=on)", () => {
  const fixture = useNetwork({ PQ_REQUIRED: "on" });
  let admin: NetworkClient;

  before(async () => {
    admin = await NetworkClient.openAccount(fixture.network.host, { invite: ADMIN_CODE, username: "alice", pq: true });
    assert.equal(await admin.signIn(), "approved");
  });

  test("GET / and GET /network report pqRequired: true", async () => {
    const root = (await (await fixture.network.fetch("/api/v1/")).json()) as Record<string, unknown>;
    assert.equal(root.pqRequired, true);
    const info = await admin.network();
    assert.equal(info.pqRequired, true);
  });

  test("ways in without PQ answer 403 pq-required before writing, old apps get 426, and POST /me/pq works", async () => {
    const network = fixture.network;
    const host = network.host;
    const passkey = await admin.makePasskey("iPhone");
    const wb = await admin.welcomeBack(admin.fid);
    const oneUse = (await admin.createInvite({ uses: 1 })).code;

    // 1. POST /accounts without PQ -> 403 pq-required, and one-use invite stays unspent
    const noPqAcc = accountRequest(host, "grace", oneUse);
    const accRefused = await postJSON(network, "/accounts", noPqAcc.request);
    assert.equal(accRefused.status, 403);
    assert.equal(accRefused.body.code, "pq-required");

    // Same one-use invite still works with PQ
    const grace = await NetworkClient.openAccount(host, { invite: oneUse, username: "grace", pq: true });
    assert.equal(await grace.signIn(), "approved");

    // 2. POST /welcome-back without PQ -> 403 pq-required, and link stays unspent
    const wbDev = Ed25519Key.random();
    const wbRefused = await postJSON(network, "/welcome-back", {
      code: wb.code,
      deviceKey: toHex(wbDev.publicKey),
      deviceSignature: wbDev.signText(deviceText(host, wbDev.publicKey, wb.code)),
    });
    assert.equal(wbRefused.status, 403);
    assert.equal(wbRefused.body.code, "pq-required");

    // Same welcome-back link still works with PQ
    const wbClient = await NetworkClient.openWelcomeBack(host, wb.code, { pq: true });
    assert.equal(await wbClient.signIn(), "approved");

    // 3. POST /passkeys/signin without PQ -> 403 pq-required
    const pkDev = Ed25519Key.random();
    const pkDevKey = toHex(pkDev.publicKey);
    const opts = await postJSON(network, "/passkeys/signin/options", { deviceKey: pkDevKey });
    const challenge = opts.body.challenge as string;
    const pkRefused = await postJSON(network, "/passkeys/signin", {
      ...passkey.use({ origin: networkOrigin(host), challenge: fromBase64url(challenge) }),
      deviceKey: pkDevKey,
      deviceSignature: pkDev.signText(deviceText(host, pkDev.publicKey, challenge)),
    });
    assert.equal(pkRefused.status, 403);
    assert.equal(pkRefused.body.code, "pq-required");

    // 4. POST /join from PQ device for new key without networkApproval.pq -> 403 pq-required
    const newKey = Ed25519Key.random();
    const joinNoNetPq = await postJSON(network, "/join", {
      fid: admin.fid,
      deviceKey: toHex(admin.identity.device.publicKey),
      devicePqKey: toHex(admin.identity.devicePq!.publicKey),
      networkKey: toHex(newKey.publicKey),
      networkApproval: approveNetworkKey(admin.identity, host, newKey),
    });
    assert.equal(joinNoNetPq.status, 403);
    assert.equal(joinNoNetPq.body.code, "pq-required");

    // 5. iPhone request without `pq` in Fatline-Features -> 426 on all 5 way-in routes
    const oldIphone = { "fatline-app": "iphone/0.53", "fatline-features": "left-farcaster" };
    for (const path of ["/accounts", "/welcome-back", "/passkeys/signin", "/join", "/session"]) {
      const res = await postJSON(network, path, {}, oldIphone);
      assert.equal(res.status, 426, `expected 426 on ${path}`);
    }

    // 6. POST /me/pq still works under PQ_REQUIRED=on and never gets 426
    const issued = unixTime();
    const moved = await postJSON(network, "/me/pq", {
      issued,
      network: makePqPart(host, admin.membership.networkKey, admin.membership.networkPq!, issued),
      device: makePqPart(host, admin.identity.device, admin.identity.devicePq!, issued),
    }, { ...oldIphone, authorization: `Bearer ${admin.membership.token}` });
    assert.equal(moved.status, 200);
    assert.deepEqual(moved.body, { network: true, device: true });

    // 7. iPhone request WITH `pq` in Fatline-Features passes 426 check on POST /session
    const sessOk = await postJSON(network, "/session", {
      fid: admin.fid,
      networkKey: toHex(admin.membership.networkKey.publicKey),
      ...signSession(admin.fid, host, admin.membership.networkKey, new Date(), admin.membership.networkPq),
    }, { "fatline-app": "iphone/0.54", "fatline-features": "left-farcaster,pq" });
    assert.equal(sessOk.status, 200);
    assert.equal(sessOk.body.pq, true);
  });
});
