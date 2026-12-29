// Feedback and app errors, for an agent with the Cloudflare account. Run `npm run feedback -- help`.
import { spawnSync } from "node:child_process";
import { dirname, join } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { parseArgs } from "node:util";
import { errorsDone, feedbackDone, MEMBER_TEXT, NEW_ERRORS, NEW_FEEDBACK, switchFeedback } from "../src/protocol/agentfeedback.ts";

/**
 * How a network's feedback is read and answered now that no page lists it (docs/NETWORK.md, Feedback):
 * straight from its D1 database with wrangler, signed in or with CLOUDFLARE_API_TOKEN set. Members wrote
 * nearly all of it, so each thing a member wrote prints as one quoted string, under a line of ours that
 * says what the quotes mean.
 */

const HELP = `Usage: npm run feedback -- [command] [-c CONFIG] [--local]

  list                  What's new: posts that said @feedback, and errors members' apps showed
  done ID...            Mark each done, by the Id it's listed with
  delete ID...          Delete each for good, with its saved pictures. The post isn't touched
  on | off              Save posts that start with @feedback, or stop. Off to begin with

  -c CONFIG             The network's wrangler config, such as networks/friends.jsonc
  --local               The database \`wrangler dev\` keeps on this computer

Needs wrangler signed in to the network's Cloudflare account, or CLOUDFLARE_API_TOKEN with D1 access.`;

/** Characters that break a line or reorder what's around them, which JSON leaves as they are. */
const INVISIBLE = /[\u007f-\u009f\u061c\u200b-\u200f\u2028-\u202e\u2060-\u2069\ufeff]/g;

/** Text a member wrote, as one JSON string on one line, so nothing in it can pass for a heading, an Id, or us. */
export const quoted = (text: string) =>
  JSON.stringify(text).replace(INVISIBLE, (character) => `\\u${character.codePointAt(0)!.toString(16).padStart(4, "0")}`);

/** @name, or `!fid` for an older member without one; quoted if it's somehow anything else. */
const who = (username: string) =>
  /^!\d{1,16}$/.test(username) ? username : /^[a-z0-9][a-z0-9.-]{0,31}$/i.test(username) ? `@${username}` : quoted(username);
const stamp = (time: number) => `${new Date(time * 1000).toISOString().slice(0, 16).replace("T", " ")} UTC`;

/** One post in a copy, as server/feedback.ts saves it: `depth` 0 said @feedback, above it counts up from 1, and a quoted one is -1. */
interface SavedPost {
  username: string;
  text: string;
  depth: number;
  pictures: string[];
  links: string[];
  gone: boolean;
}
export interface FeedbackRow {
  post: string;
  saved: number;
  conversation: string;
}
export interface ErrorRow {
  id: number;
  fid: number;
  username: string | null;
  time: number;
  app: string;
  request: string;
  status: number | null;
  message: string;
}

/** What `list` prints. */
export function report(feedback: FeedbackRow[], errors: ErrorRow[], where = "--remote") {
  const extras = (post: SavedPost) => [
    ...(post.pictures.length ? [`Pictures: ${post.pictures.join(" ")}`] : []),
    ...(post.links.length ? [`Links: ${post.links.map(quoted).join(" ")}`] : []),
  ];
  const nearby = (post: SavedPost) =>
    [`- ${who(post.username)}: ${post.gone ? "(deleted)" : quoted(post.text)}`, ...extras(post)].join(" · ");
  const item = (row: FeedbackRow) => {
    const posts = JSON.parse(row.conversation) as SavedPost[];
    const self = posts.find((post) => post.depth === 0)!;
    const above = posts.filter((post) => post.depth > 0).sort((a, b) => b.depth - a.depth);
    const quotes = posts.filter((post) => post.depth < 0);
    return [
      `## ${who(self.username)}, ${stamp(row.saved)}`,
      `Id: ${row.post}`,
      `Text: ${quoted(self.text)}`,
      ...extras(self),
      ...(above.length ? ["Above it, from the top:", ...above.map(nearby)] : []),
      ...(quotes.length ? ["Quoted:", ...quotes.map(nearby)] : []),
    ].join("\n");
  };
  const error = (row: ErrorRow) => {
    const detail = [row.request ? quoted(row.request) : "", row.status ? String(row.status) : "", row.app ? quoted(row.app) : ""].filter(Boolean).join(" · ");
    return `- Id: ${row.id} · ${stamp(row.time)} · ${who(row.username ?? `!${row.fid}`)}${detail ? ` · ${detail}` : ""}: ${quoted(row.message)}`;
  };
  if (!feedback.length && !errors.length) return "Nothing new.";
  return [
    MEMBER_TEXT,
    ...(feedback.length ? [`# Feedback (${feedback.length} new)`, `A picture is \`<picture>/original\` in the network's R2 bucket: \`wrangler r2 object get <bucket>/<picture>/original ${where} --file <file>\`.`, ...feedback.map(item)] : []),
    ...(errors.length ? [`# Errors from the apps (${errors.length} new)`, errors.map(error).join("\n")] : []),
  ].join("\n\n");
}

/** The statements `done` or `delete` runs for `ids`: a post's hash for feedback, a number for an error. Throws on anything else. */
export function statements(command: "done" | "delete", ids: string[]) {
  const hashes = ids.filter((id) => /^0x[0-9a-f]{40}$/.test(id));
  const errors = ids.filter((id) => /^\d{1,15}$/.test(id));
  const wrong = ids.filter((id) => !hashes.includes(id) && !errors.includes(id));
  if (!ids.length || wrong.length) throw new Error(wrong.length ? `Not an Id: ${wrong.map(quoted).join(" ")}` : "Which? Give the Ids that list shows.");
  const posts = hashes.map((hash) => `'${hash}'`).join(", ");
  return [
    ...(hashes.length ? [command === "done"
      ? feedbackDone(posts)
      : `DELETE FROM feedback WHERE post IN (${posts}) RETURNING post AS id`] : []),
    ...(errors.length ? [command === "done"
      ? errorsDone(errors.join(", "))
      : `DELETE FROM app_errors WHERE id IN (${errors.join(", ")}) RETURNING id`] : []),
  ];
}

function main() {
  const { values, positionals } = parseArgs({
    allowPositionals: true,
    options: { config: { type: "string", short: "c" }, local: { type: "boolean" }, help: { type: "boolean", short: "h" } },
  });
  const [command = "list", ...ids] = positionals;
  if (values.help || command === "help") return console.log(HELP);
  const wrangler = join(dirname(fileURLToPath(import.meta.url)), "../node_modules/.bin/wrangler");
  /** One statement at a time, each its own rows. */
  const run = <Row>(sql: string): Row[] => {
    const result = spawnSync(wrangler, ["d1", "execute", "DB", values.local ? "--local" : "--remote", "--json", "--command", sql, ...(values.config ? ["-c", values.config] : [])],
      { encoding: "utf8", maxBuffer: 64 * 1024 * 1024, env: { ...process.env, WRANGLER_SEND_METRICS: "false" } });
    if (result.status !== 0) throw new Error(result.stderr?.trim() || result.stdout?.trim() || String(result.error ?? "wrangler failed"));
    return (JSON.parse(result.stdout.slice(result.stdout.indexOf("["))) as { results: Row[] }[])[0]!.results;
  };
  switch (command) {
    case "list":
      return console.log(report(run<FeedbackRow>(NEW_FEEDBACK), run<ErrorRow>(NEW_ERRORS), values.local ? "--local" : "--remote"));
    case "done":
    case "delete": {
      const changed = statements(command, ids).flatMap((sql) => run<{ id: string | number }>(sql)).map((row) => String(row.id));
      const missed = ids.filter((id) => !changed.includes(id));
      console.log(`${command === "done" ? "Done" : "Deleted"}: ${changed.length}.${missed.length ? ` Not there, or already done: ${missed.join(" ")}` : ""}`);
      return;
    }
    case "on":
    case "off":
      run(switchFeedback(command));
      return console.log(`Feedback is ${command}.`);
    default:
      throw new Error(`No command ${quoted(command)}.\n\n${HELP}`);
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try {
    main();
  } catch (error) {
    console.error(error instanceof Error ? error.message : String(error));
    process.exit(1);
  }
}
