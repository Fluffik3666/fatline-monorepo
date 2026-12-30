import { fileURLToPath } from "node:url";
import { defineConfig } from "vitest/config";

export default defineConfig({
  // Only the Workers runtime has this module.
  resolve: { alias: { "cloudflare:workers": fileURLToPath(new URL("./test/workers.ts", import.meta.url)) } },
  test: {
    include: ["test/**/*.test.ts"],
    // The tests' D1 runs on node:sqlite, which Node 22 still calls experimental.
    execArgv: ["--disable-warning=ExperimentalWarning"],
  },
});
