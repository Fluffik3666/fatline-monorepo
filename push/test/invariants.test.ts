import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";

describe("push invariants", () => {
  it("push/.npmrc keeps install scripts off and versions exact", () => {
    const npmrc = readFileSync(new URL("../.npmrc", import.meta.url), "utf8");
    expect(npmrc).toMatch(/^ignore-scripts=true$/m);
    expect(npmrc).toMatch(/^save-exact=true$/m);
  });
});
