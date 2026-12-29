import type { Account, AccountNetworks } from "../src/server/fatline-account.ts";
import { base64url } from "../src/protocol/base64url.ts";
import { challengeIn } from "../src/protocol/webauthn.ts";
import { fromBase64url } from "../src/server/http.ts";

/**
 * Stands in for the Fatline account service (`Networks` in account/), which has tests of its own. It
 * keeps the parts a network relies on: a challenge or a pass is for one device key and purpose and works
 * once, `joined` needs the passkey used here, and an error's message is one of the service's codes. It
 * doesn't check signatures. Only pool-entry.ts uses it, in tests.
 */
export class FakeAccount implements AccountNetworks {
  calls: string[] = [];
  /** What every call throws, while it's set. */
  failing: string | null = null;
  private challenges = new Map<string, string>();
  private passkeys = new Map<string, Account & { account: string }>();
  private passes = new Map<string, { what: string; account: Account }>();
  /** When each last used their passkey here. */
  private grants = new Map<string, number>();
  members: Record<string, string> = {};

  private called(call: string) {
    this.calls.push(call);
    if (this.failing) throw new Error(this.failing);
  }

  private challenge(what: string) {
    const challenge = base64url(crypto.getRandomValues(new Uint8Array(36)));
    this.challenges.set(challenge, what);
    return challenge;
  }

  private spend(clientDataJSON: string, what: string) {
    const challenge = base64url(challengeIn(fromBase64url(clientDataJSON)!)!);
    if (this.challenges.get(challenge) !== what) throw new Error("too-late");
    this.challenges.delete(challenge);
  }

  private answer({ networkId, name }: Account): Account {
    this.grants.set(networkId, Math.floor(Date.now() / 1000));
    return { networkId, name };
  }

  /** A pass as the app gets one, for whoever has the passkey `credential`, or for a new account when there's none. */
  givePass(deviceKey: string, purpose: string, credential: string | null, name = "ada") {
    const pass = base64url(crypto.getRandomValues(new Uint8Array(16)));
    const account = (credential && this.passkeys.get(credential)) || { networkId: base64url(crypto.getRandomValues(new Uint8Array(16))), name };
    this.passes.set(pass, { what: `${deviceKey} ${purpose}`, account });
    return pass;
  }

  async createOptions(deviceKey: string, username: string) {
    this.called("createOptions");
    const account = base64url(crypto.getRandomValues(new Uint8Array(16)));
    return { challenge: this.challenge(`create ${deviceKey} ${account} ${username}`), rp: { id: "fatline.tech", name: "Fatline" }, user: { id: account, name: username, displayName: username }, account };
  }

  async create(deviceKey: string, account: string, username: string, made: { clientDataJSON: string; attestationObject: string }) {
    this.called("create");
    this.spend(made.clientDataJSON, `create ${deviceKey} ${account} ${username}`);
    const opened = { account, networkId: base64url(crypto.getRandomValues(new Uint8Array(16))), name: username };
    // The credential's ID is in the attestation, which this doesn't read: the user handle finds it instead.
    this.passkeys.set(account, opened);
    return this.answer(opened);
  }

  async getOptions(deviceKey: string, purpose: string) {
    this.called("getOptions");
    return { challenge: this.challenge(`get ${deviceKey} ${purpose}`), rpId: "fatline.tech", userVerification: "required" };
  }

  async use(deviceKey: string, purpose: string, used: { id: string; clientDataJSON: string }) {
    this.called("use");
    this.spend(used.clientDataJSON, `get ${deviceKey} ${purpose}`);
    const found = this.passkeys.get(used.id);
    if (!found) throw new Error("unknown");
    return this.answer(found);
  }

  async redeem(deviceKey: string, pass: string, purpose: string) {
    this.called("redeem");
    const found = this.passes.get(pass);
    if (found?.what !== `${deviceKey} ${purpose}`) throw new Error("too-late");
    this.passes.delete(pass);
    return this.answer(found.account);
  }

  async joined(networkId: string, name: string) {
    this.called(`joined ${networkId}`);
    if (!this.grants.has(networkId)) throw new Error("refused");
    this.members[networkId] = name;
  }

  async left(networkId: string, since: number) {
    this.called(`left ${networkId}`);
    if ((this.grants.get(networkId) ?? 0) <= since) this.grants.delete(networkId);
    delete this.members[networkId];
  }
}
