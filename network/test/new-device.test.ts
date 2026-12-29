import assert from "node:assert/strict";
import { after, describe, test } from "node:test";
import { NetworkClient } from "../client/client.ts";
import { Ed25519Key } from "../client/keys.ts";
import { SoftPasskey } from "../client/passkey.ts";
import { deviceText } from "../src/protocol/approvals.ts";
import { toHex } from "../src/protocol/protobuf.ts";
import { open } from "../src/protocol/push.ts";
import type { Note } from "../src/protocol/push.ts";
import { fromBase64url } from "../src/protocol/base64url.ts";
import { alice, bob, useCabin } from "./fixtures.ts";
import { FakeRelay } from "./relay.ts";

/** A new device signs in as a member: the ones they had hear of it, if their app can show it, and nobody else does. */

const relay = new FakeRelay();
await relay.start();
after(() => relay.stop());
const fixture = useCabin({ FATLINE_ACCOUNT: "on", PUSH_RELAYS: relay.url });
const { as } = fixture;
const host = () => fixture.network.host;

const keys = new Map<string, Uint8Array>();
async function listen(client: NetworkClient, name: string, devices?: boolean) {
  const handle = name.padEnd(22, "0");
  keys.set(handle, crypto.getRandomValues(new Uint8Array(32)));
  await client.setPush({ relay: relay.url, handle, key: toHex(keys.get(handle)!), level: "off", ...(devices === undefined ? {} : { devices }) });
}
async function heard(): Promise<Record<string, Note>> {
  const out: Record<string, Note> = {};
  for (const { handle, sealed, collapse } of await relay.next()) {
    assert.equal(collapse, undefined);
    out[handle.replace(/0+$/, "")] = JSON.parse(new TextDecoder().decode((await open(keys.get(handle)!, sealed))!)) as Note;
  }
  return out;
}
const post = (path: string, body: unknown, token?: string) => fixture.network.fetch(`/api/v1${path}`, {
  method: "POST", headers: { "content-type": "application/json", ...(token ? { authorization: `Bearer ${token}` } : {}) }, body: JSON.stringify(body),
});
async function pass(device: Ed25519Key, purpose: string, credential: string | null = null) {
  const answer = await fixture.network.fetch("/__test/account", { method: "POST", body: JSON.stringify({ pass: [toHex(device.publicKey).slice(2), purpose, credential] }) });
  return ((await answer.json()) as { pass: string }).pass;
}
const vars = (values: Record<string, string>) => fixture.network.fetch("/__test/account", { method: "POST", body: JSON.stringify({ vars: values }) });

describe("a new device", () => {
  test("by the network's own passkey tells the member's others, whatever their level", async () => {
    const passkey = await as(bob).makePasskey();
    await listen(as(bob), "bob-phone", true);
    await listen(as(alice), "alice-phone", true);
    const second = await NetworkClient.signInWithPasskey(host(), passkey);
    const notes = await heard();
    assert.deepEqual(Object.keys(notes), ["bob-phone"], "nobody else");
    const { kind, fid, username, text, post: about } = notes["bob-phone"]!;
    assert.deepEqual([kind, fid, username, text, about], ["device", bob.fid, "bob", "", null]);
    await second.signIn();
    await listen(second, "bob-old");
    await NetworkClient.signInWithPasskey(host(), passkey);
    assert.deepEqual(Object.keys(await heard()), ["bob-phone"], "an app that didn't say it can show one hears nothing");
  });

  test("by a welcome-back link does too", async () => {
    await NetworkClient.openWelcomeBack(host(), (await as(alice).welcomeBack(bob.fid)).code);
    assert.deepEqual(Object.keys(await heard()), ["bob-phone"]);
  });

  test("by the Fatline passkey does, once a device", async () => {
    const token = as(bob).membership.token!;
    const asked = (await (await post("/fatline-account/link/options", {}, token)).json()) as { account: string; challenge: string; rp: { id: string }; user: { id: string } };
    const { response } = SoftPasskey.make({ rpId: asked.rp.id, origin: `http://${host()}`, challenge: fromBase64url(asked.challenge)!, userId: fromBase64url(asked.user.id)! });
    const made = { clientDataJSON: response.clientDataJSON, attestationObject: response.attestationObject };
    assert.equal((await post("/fatline-account/link", { fatline: { account: asked.account, made } }, token)).status, 200);
    await relay.quiet();
    const device = Ed25519Key.random();
    const signIn = async () => {
      const given = await pass(device, "signin", asked.account);
      return post("/fatline-account/signin", { pass: given, deviceKey: toHex(device.publicKey), deviceSignature: device.signText(deviceText(host(), device.publicKey, given)) });
    };
    assert.equal((await signIn()).status, 200);
    assert.deepEqual(Object.keys(await heard()), ["bob-phone"]);
    assert.equal((await signIn()).status, 200, "the same device asking again");
    await relay.quiet();
  });

  test("says nothing where the Fatline passkey is off", async () => {
    const passkey = await as(alice).makePasskey();
    await vars({ FATLINE_ACCOUNT: "off" });
    await NetworkClient.signInWithPasskey(host(), passkey);
    await relay.quiet();
    await vars({ FATLINE_ACCOUNT: "on" });
    assert.deepEqual(relay.problems, []);
  });
});
