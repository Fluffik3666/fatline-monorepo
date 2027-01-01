import assert from "node:assert/strict";
import { test } from "node:test";
import type { Env } from "../src/server/env.ts";
import { relays } from "../src/server/push.ts";

test("a network that names no relay sends through none", () => {
  const listed = (PUSH_RELAYS?: string) => relays({ PUSH_RELAYS } as Env);
  for (const setting of [undefined, "", " ", "none", "None"]) assert.deepEqual(listed(setting), []);
  assert.deepEqual(listed("https://push.example.com/, https://other.example"), ["https://push.example.com", "https://other.example"]);
});
