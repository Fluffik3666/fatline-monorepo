import { defineConfig } from "vitest/config";

export default defineConfig({
  test: {
    include: ["test/**/*.test.ts"],
    // The tests' D1 runs on node:sqlite, which Node 22 still calls experimental.
    execArgv: ["--disable-warning=ExperimentalWarning"],
  },
});
