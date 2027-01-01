/**
 * Prints a one-time link to a network's admin pages, for an admin with no iPhone app. A browser can't
 * ask the network for one, so this writes it to the network's database, through the Cloudflare account
 * Wrangler is signed in to. Whoever can do that can already read and change everything in it.
 */
import { spawnSync } from "node:child_process";
import { createHash, randomBytes } from "node:crypto";
import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";
import { adminLinkSql } from "./admin-link.ts";

const HELP = `Usage: npm run admin -- [--name NAME]

Prints a link that opens a network's admin pages in a browser, where you make invites. It works once,
within five minutes. Join the network as its admin first.

  --name NAME   The name it was deployed with. Default fatline-network
  --local       The network \`npx wrangler dev\` is running here, on port 8787, instead of a deployed one`;

const LIFETIME = 5 * 60;
const root = fileURLToPath(new URL("..", import.meta.url));

function fail(message: string): never {
  console.error(message);
  process.exit(1);
}

const { values: options } = parseArgs({
  options: {
    name: { type: "string", default: "fatline-network" },
    local: { type: "boolean", default: false },
    help: { type: "boolean", default: false },
  },
});
if (options.help) {
  console.log(HELP);
  process.exit();
}

const name = options.name!.toLowerCase();
if (!/^[a-z0-9-]{1,57}$/.test(name)) fail("--name takes lowercase letters, numbers and dashes.");
const configPath = join(root, "networks", `${name}.jsonc`);
const addressPath = join(root, "networks", `${name}.address`);
if (!options.local && !existsSync(configPath)) fail(`There's no networks/${name}.jsonc here. Run this from the folder that deployed the network, with its --name.`);
if (!options.local && !existsSync(addressPath)) fail(`Run ./deploy.sh --name ${name} once more, which saves the network's address, then try again.`);
const base = options.local ? "http://localhost:8787" : `https://${readFileSync(addressPath, "utf8").trim()}`;

const token = randomBytes(32).toString("base64url");
const hash = createHash("sha256").update(token).digest("hex");
const where = options.local ? ["DB", "--local"] : [name, "--remote", "-c", configPath];
const ran = spawnSync(join(root, "node_modules/.bin/wrangler"), ["d1", "execute", ...where, "--json", "--command", adminLinkSql(hash, LIFETIME)], {
  cwd: root, encoding: "utf8", input: "",
  env: { ...process.env, WRANGLER_SEND_METRICS: "false", WRANGLER_HIDE_BANNER: "true" },
});
if (ran.status !== 0) fail(`Couldn't reach the network's database:\n${ran.stdout ?? ""}${ran.stderr ?? ""}`);
let made: { results?: unknown[] }[] = [];
try {
  made = JSON.parse(ran.stdout.slice(ran.stdout.indexOf("[")));
} catch {
  fail(`Wrangler answered something unexpected:\n${ran.stdout}`);
}
if (!made[0]?.results?.length) fail("Nobody is signed in as this network's admin yet. Join it first with the link deploy.sh printed.");
console.log(`${base}/admin/login?token=${token}\n\nOpen it in a browser within five minutes. It works once, so keep it to yourself.`);
