import assert from "node:assert/strict";
import { after, describe, test } from "node:test";
import type { TestNetwork } from "../client/local.ts";
import { oldMember, seededNetwork } from "./seeded.ts";

/**
 * Who runs a network: `settings.admin_fid`, which claiming it with ADMIN_CODE writes, and nothing else.
 * The role stored with a member is only what it was when they joined, and nothing reads ADMIN_FID. On
 * databases with members laid in by hand (seeded.ts), against the real Worker.
 */

const networks: TestNetwork[] = [];
after(async () => {
  for (const network of networks) await network.stop();
});

async function start(rows: string[], vars: Record<string, string> = {}) {
  const network = await seededNetwork(rows, { vars });
  networks.push(network);
  return network;
}

describe("who runs a network", () => {
  test("is the member admin_fid names, whatever role another's row says or ADMIN_FID is set to", async () => {
    const owner = oldMember(3, "ann", { role: "admin", joined: 100 });
    const member = oldMember(5, "rae", { joined: 200 });
    const stray = oldMember(9, "zed", { role: "admin", joined: 300 });
    const network = await start([...owner.rows, ...member.rows, ...stray.rows, "INSERT INTO settings (key, value) VALUES ('admin_fid', '3')"], { ADMIN_FID: "5" });
    const phone = owner.client(network);
    assert.equal(await phone.signIn(), "approved");
    assert.equal((await phone.network()).you.role, "admin");
    assert.ok(Array.isArray(await phone.invites()), "the admin's routes answer");
    assert.ok((await phone.adminLink()).includes("/admin/login?token="), "and the admin pages let them in");
    for (const each of [member, stray]) {
      const other = each.client(network);
      assert.equal(await other.signIn(), "approved");
      assert.equal((await other.network()).you.role, "member");
      await assert.rejects(other.invites(), /Only the admin/);
    }
    assert.deepEqual((await phone.members()).map((one) => [one.fid, one.role]).sort(), [[3, "admin"], [5, "member"], [9, "member"]]);
  });

  test("is an account that claimed it, over a member stored as its admin before", async () => {
    const claimer = oldMember(1_000_000_000_000, "owner", { role: "admin", joined: 100, how: "invite" });
    const stray = oldMember(4, "old", { role: "admin", joined: 200 });
    const network = await start([...claimer.rows, ...stray.rows, "INSERT INTO settings (key, value) VALUES ('admin_fid', '1000000000000')"]);
    const phone = claimer.client(network);
    assert.equal(await phone.signIn(), "approved");
    assert.equal((await phone.network()).you.role, "admin");
    const other = stray.client(network);
    assert.equal(await other.signIn(), "approved");
    assert.equal((await other.network()).you.role, "member");
  });
});
