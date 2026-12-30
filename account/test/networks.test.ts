import { afterEach, describe, expect, it, vi } from "vitest";
import { appSignIn, app, CLUB, KEY, LOUNGE, makeOn, OTHER_KEY, seconds, service, useOn } from "./helpers.ts";

afterEach(() => vi.useRealTimers());
const later = (seconds: number) => vi.useFakeTimers({ now: Date.now() + seconds * 1000, toFake: ["Date"] });

describe("a passkey made on a network's page", () => {
  it("asks for one that belongs to fatline.tech, and writes nothing until it's made", async () => {
    const s = service();
    const { options } = await makeOn(s, LOUNGE);
    expect(options).toMatchObject({
      rp: { id: "fatline.tech", name: "Fatline" }, user: { name: "ada", displayName: "ada", id: options.account }, attestation: "none", timeout: 300_000,
      pubKeyCredParams: [{ type: "public-key", alg: -7 }], authenticatorSelection: { residentKey: "required", userVerification: "required" },
    });
    for (const table of ["accounts", "credentials", "grants", "used"]) expect(s.rows(table)).toEqual([]);
  });

  it("opens an account, then signs in on another network", async () => {
    const s = service();
    const { passkey, send } = await makeOn(s, LOUNGE);
    const made = await send();
    expect(made).toEqual({ networkId: expect.stringMatching(/^[A-Za-z0-9_-]{22}$/), name: "ada" });
    const used = await (await useOn(s, CLUB, passkey, "join")).send();
    expect(used.name).toBe("ada");
    expect(s.rows("accounts")).toHaveLength(1);
    expect(s.rows("credentials")).toHaveLength(1);
  });

  it("answers the same when the same passkey is sent again", async () => {
    const s = service();
    const { send } = await makeOn(s, LOUNGE);
    expect(await send()).toEqual(await send());
    expect(s.rows("accounts")).toHaveLength(1);
  });

  it("says it's made, and never too late, when it's sent again after the challenge ends", async () => {
    const s = service();
    const { passkey, send } = await makeOn(s, LOUNGE);
    const unsent = await makeOn(s, LOUNGE, "bo");
    await send();
    later(301);
    // `too-late` would have the page tell the password manager to hide a passkey that works.
    await expect(send()).rejects.toThrow(/^made$/);
    await expect(unsent.send()).rejects.toThrow(/^too-late$/);
    expect(s.rows("accounts")).toHaveLength(1);
    expect(await (await useOn(s, LOUNGE, passkey)).send()).toMatchObject({ name: "ada" });
  });

  it("refuses another account's name, ID or device key with the same challenge", async () => {
    const s = service();
    const { options, response } = await makeOn(s, LOUNGE);
    const lounge = s.network(LOUNGE);
    await expect(lounge.create(KEY, options.account, "eve", response)).rejects.toThrow(/^too-late$/);
    await expect(lounge.create(KEY, "A".repeat(22), "ada", response)).rejects.toThrow(/^too-late$/);
    await expect(lounge.create(OTHER_KEY, options.account, "ada", response)).rejects.toThrow(/^too-late$/);
    await expect(s.network(CLUB).create(KEY, options.account, "ada", response)).rejects.toThrow(/^too-late$/);
    expect(s.rows("accounts")).toEqual([]);
  });

  it("never gives an existing passkey a second account", async () => {
    const s = service();
    const first = await makeOn(s, LOUNGE);
    await first.send();
    const options = await s.network(LOUNGE).createOptions(KEY, "eve");
    const { SoftPasskey } = await import("../../network/client/passkey.ts");
    const { fromBase64url } = await import("../../network/src/protocol/base64url.ts");
    const { response } = SoftPasskey.make({ rpId: "fatline.tech", origin: `https://${LOUNGE}`, challenge: fromBase64url(options.challenge)!, userId: fromBase64url(options.account)!, id: first.passkey.id });
    await expect(s.network(LOUNGE).create(KEY, options.account, "eve", response)).rejects.toThrow(/^refused$/);
    expect(s.rows("accounts")).toHaveLength(1);
    expect(s.rows("grants")).toHaveLength(1);
  });

  it("takes an older member's name, dots and all, and refuses what couldn't be one", async () => {
    const s = service();
    expect((await s.network(LOUNGE).createOptions(KEY, "@Cleo.eth")).user.name).toBe("cleo.eth");
    expect(await (await makeOn(s, LOUNGE, "cleo.eth")).send()).toMatchObject({ name: "cleo.eth" });
    for (const name of ["", "a b", "a\nb", "<b>", "x".repeat(65)]) await expect(s.network(LOUNGE).createOptions(KEY, name)).rejects.toThrow(/^refused$/);
  });

  it("refuses an answer from anywhere but the network's own page", async () => {
    for (const origin of [`https://${CLUB}`, "https://fatline.tech", "https://account.fatline.tech"]) {
      const s = service();
      await expect((await makeOn(s, LOUNGE, "ada", { origin })).send()).rejects.toThrow(/^refused$/);
      expect(s.rows("accounts")).toEqual([]);
    }
  });
});

describe("a passkey used on a network's page", () => {
  async function joined() {
    const s = service();
    const { passkey, send } = await makeOn(s, LOUNGE);
    return { s, passkey, id: (await send()).networkId };
  }

  it("refuses another origin, the app's and the reserved one included", async () => {
    const { s, passkey } = await joined();
    for (const origin of [`https://${CLUB}`, "https://fatline.tech", "https://account.fatline.tech"]) {
      await expect((await useOn(s, LOUNGE, passkey, "signin", { origin })).send()).rejects.toThrow(/^refused$/);
    }
    await expect((await useOn(s, LOUNGE, passkey, "signin", { crossOrigin: true })).send()).rejects.toThrow(/^refused$/);
    await expect((await useOn(s, LOUNGE, passkey, "signin", { rpId: LOUNGE })).send()).rejects.toThrow(/^refused$/);
  });

  it("takes an answer once, for its own network, device key and purpose", async () => {
    const { s, passkey } = await joined();
    const { answer, send } = await useOn(s, LOUNGE, passkey);
    await expect(s.network(CLUB).use(KEY, "signin", answer)).rejects.toThrow(/^too-late$/);
    await expect(s.network(LOUNGE).use(OTHER_KEY, "signin", answer)).rejects.toThrow(/^too-late$/);
    await expect(s.network(LOUNGE).use(KEY, "link", answer)).rejects.toThrow(/^too-late$/);
    await send();
    await expect(send()).rejects.toThrow(/^too-late$/);
  });

  it("refuses a challenge past five minutes", async () => {
    const { s, passkey } = await joined();
    const { send } = await useOn(s, LOUNGE, passkey);
    later(301);
    await expect(send()).rejects.toThrow(/^too-late$/);
  });

  it("refuses someone else's signature", async () => {
    const { s, passkey } = await joined();
    const { answer } = await useOn(s, LOUNGE, passkey);
    const other = await useOn(s, LOUNGE, passkey);
    await expect(s.network(LOUNGE).use(KEY, "signin", { ...answer, signature: other.answer.signature })).rejects.toThrow(/^refused$/);
  });

  it("says unknown for a passkey nobody has, only from the right origin and only while SIGNAL_UNKNOWN is on", async () => {
    const stranger = (await makeOn(service(), LOUNGE)).passkey;
    const s = service();
    await expect((await useOn(s, LOUNGE, stranger)).send()).rejects.toThrow(/^unknown$/);
    await expect((await useOn(s, LOUNGE, stranger, "signin", { origin: `https://${CLUB}` })).send()).rejects.toThrow(/^refused$/);
    const off = service({ signal: "off" });
    await expect((await useOn(off, LOUNGE, stranger)).send()).rejects.toThrow(/^refused$/);
  });

  it("refuses a count that doesn't go up, except zero after zero", async () => {
    const { s, passkey } = await joined();
    await (await useOn(s, LOUNGE, passkey)).send();
    await (await useOn(s, LOUNGE, passkey)).send();
    passkey.signCount = 5;
    await (await useOn(s, LOUNGE, passkey)).send();
    await expect((await useOn(s, LOUNGE, passkey)).send()).rejects.toThrow(/^copied$/);
    passkey.signCount = 0;
    await expect((await useOn(s, LOUNGE, passkey)).send()).rejects.toThrow(/^copied$/);
    passkey.signCount = 6;
    await (await useOn(s, LOUNGE, passkey)).send();
  });

  it("gives one ID per network, the same every time, and never the account's own", async () => {
    const { s, passkey, id } = await joined();
    const again = await (await useOn(s, LOUNGE, passkey)).send();
    const club = await (await useOn(s, CLUB, passkey, "join")).send();
    expect(again.networkId).toBe(id);
    expect(club.networkId).not.toBe(id);
    const account = s.rows("accounts")[0]!;
    for (const said of [again, club]) {
      expect(JSON.stringify(said)).not.toContain(String(account.id));
      expect(JSON.stringify(said)).not.toContain(String(account.seed));
    }
  });
});

describe("a network's place on the list", () => {
  it("needs a passkey used there within a day, and takes the network's newest name", async () => {
    const s = service();
    const { passkey, send } = await makeOn(s, LOUNGE);
    const { networkId } = await send();
    await expect(s.network(CLUB).joined(networkId, "Club")).rejects.toThrow(/^refused$/);
    await s.network(LOUNGE).joined(networkId, "Lounge");
    await s.network(LOUNGE).joined(networkId, " Lounge Two ");
    expect((await appSignIn(s, passkey)).body.networks).toEqual([{ host: LOUNGE, name: "Lounge Two" }]);
    later(24 * 60 * 60 + 1);
    await expect(s.network(LOUNGE).joined(networkId, "Lounge")).rejects.toThrow(/^refused$/);
  });

  it("goes only when that network says so", async () => {
    const s = service();
    const { send } = await makeOn(s, LOUNGE);
    const { networkId } = await send();
    await s.network(LOUNGE).joined(networkId, "Lounge");
    await s.network(CLUB).left(networkId);
    expect(s.rows("memberships")).toHaveLength(1);
    await s.network(LOUNGE).left(networkId);
    await s.network(LOUNGE).left(networkId);
    expect(s.rows("memberships")).toEqual([]);
    // One that was on its way when they left.
    await expect(s.network(LOUNGE).joined(networkId, "Lounge")).rejects.toThrow(/^refused$/);
  });
});

describe("a pass", () => {
  async function signedIn() {
    const s = service();
    const { passkey, send } = await makeOn(s, LOUNGE);
    const { networkId } = await send();
    await s.network(LOUNGE).joined(networkId, "Lounge");
    const { token } = (await appSignIn(s, passkey)).body;
    const get = async (host = LOUNGE, purpose = "signin") => (await app(s, "/app/pass", { host, deviceKey: KEY, purpose }, { token })).body.pass as string;
    return { s, networkId, get };
  }

  it("works once, for its network, device key and purpose, and a wrong try doesn't spend it", async () => {
    const { s, networkId, get } = await signedIn();
    const pass = await get();
    expect(s.rows("passes")[0]!.id).not.toBe(pass);
    await expect(s.network(CLUB).redeem(KEY, pass, "signin")).rejects.toThrow(/^too-late$/);
    await expect(s.network(LOUNGE).redeem(OTHER_KEY, pass, "signin")).rejects.toThrow(/^too-late$/);
    await expect(s.network(LOUNGE).redeem(KEY, pass, "link")).rejects.toThrow(/^too-late$/);
    expect(await s.network(LOUNGE).redeem(KEY, pass, "signin")).toEqual({ networkId, name: "ada" });
    await expect(s.network(LOUNGE).redeem(KEY, pass, "signin")).rejects.toThrow(/^too-late$/);
  });

  it("lasts two minutes", async () => {
    const { s, get } = await signedIn();
    const pass = await get();
    later(121);
    await expect(s.network(LOUNGE).redeem(KEY, pass, "signin")).rejects.toThrow(/^too-late$/);
  });

  it("to link lets a new network onto the list", async () => {
    const { s, get } = await signedIn();
    const { networkId } = await s.network(CLUB).redeem(KEY, await get(CLUB, "link"), "link");
    await s.network(CLUB).joined(networkId, "Club");
    expect(s.rows("memberships")).toHaveLength(2);
  });
});

describe("a leaving heard late", () => {
  it("takes the network off the list, and keeps a passkey used since for joining again", async () => {
    const s = service();
    const { networkId } = await (await makeOn(s, LOUNGE)).send();
    await s.network(LOUNGE).joined(networkId, "Lounge");
    await s.network(LOUNGE).left(networkId, seconds() - 60);
    expect(s.rows("memberships")).toHaveLength(0);
    await s.network(LOUNGE).joined(networkId, "Lounge");
    expect(s.rows("memberships")).toHaveLength(1);
    await s.network(LOUNGE).left(networkId, seconds());
    await expect(s.network(LOUNGE).joined(networkId, "Lounge")).rejects.toThrow(/^refused$/);
    await expect(s.network(LOUNGE).left(networkId, "soon" as never)).rejects.toThrow(/^refused$/);
  });
});

describe("the entrypoint", () => {
  it("refuses a binding that names no network", async () => {
    const s = service();
    for (const host of [undefined, ""]) {
      await expect(s.network(host).getOptions(KEY, "signin")).rejects.toThrow(/^refused$/);
      await expect(s.network(host).left("A".repeat(22))).rejects.toThrow(/^refused$/);
    }
  });

  it("refuses what isn't in shape, and says nothing about a failure of its own", async () => {
    const s = service();
    const lounge = s.network(LOUNGE);
    await expect(lounge.getOptions("short", "signin")).rejects.toThrow(/^refused$/);
    await expect(lounge.getOptions(KEY, "make")).rejects.toThrow(/^refused$/);
    await expect(lounge.use(KEY, "signin", null as never)).rejects.toThrow(/^refused$/);
    const quiet = vi.spyOn(console, "error").mockImplementation(() => {});
    await expect(service({ secret: "" }).network(LOUNGE).getOptions(KEY, "signin")).rejects.toThrow(/^unavailable$/);
    expect(quiet).toHaveBeenCalledWith("rpc_failed", "Error");
    quiet.mockRestore();
  });
});
