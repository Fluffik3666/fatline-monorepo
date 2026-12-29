import assert from "node:assert/strict";
import { describe, test } from "node:test";
import { addressBlock } from "../src/server/hosts.ts";

describe("addresses for rate limits", () => {
  test("IPv6 counts by its /64, and IPv4 as it is", () => {
    assert.equal(addressBlock("2001:db8:1:2:aaaa:bbbb:cccc:dddd"), "2001:db8:1:2::/64");
    assert.equal(addressBlock("2001:db8:1:2::1"), "2001:db8:1:2::/64");
    assert.equal(addressBlock("2001:DB8:1:2:ffff::"), "2001:db8:1:2::/64");
    assert.equal(addressBlock("2001:db8::1"), "2001:db8:0:0::/64");
    assert.notEqual(addressBlock("2001:db8:1:3::1"), addressBlock("2001:db8:1:2::1"));
    assert.equal(addressBlock("203.0.113.9"), "203.0.113.9");
    assert.equal(addressBlock("local"), "local");
  });
});
