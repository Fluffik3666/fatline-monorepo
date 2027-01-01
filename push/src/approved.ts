/**
 * Which networks this relay sends for, from the `APPROVED_NETWORKS` setting: addresses separated by commas,
 * such as `*.example.com,book.example.org`. `*.` takes every address under that domain, and the domain.
 * The app reads the same list at `GET /networks` and opens nothing else (README.md, Approved networks).
 */

/** `off`: anyone may send. `watch`: anyone may, and each sender is counted. `on`: only approved networks may. */
export type Approval = "off" | "watch" | "on";

/** Anything unreadable stops the relay rather than letting everyone in, or nobody. */
export function approval(setting: string | undefined): Approval {
  const value = setting?.trim() || "off";
  if (value === "off" || value === "watch" || value === "on") return value;
  throw new Error("APPROVAL should be off, watch or on.");
}

const ADDRESS = /^(\*\.)?(?=[^:]{1,253}(?::|$))[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)+(:\d{1,5})?$/;
/** Domains anyone can have an address on, so approving a sender by one would let in strangers. */
const SHARED = new Set(["workers.dev", "pages.dev"]);

export function approvedNetworks(setting: string | undefined): string[] {
  const all = (setting ?? "").split(",").map((item) => item.trim().toLowerCase()).filter(Boolean);
  for (const item of all) if (!ADDRESS.test(item) || SHARED.has(item.replace(/^\*\./, ""))) throw new Error("APPROVED_NETWORKS has something that isn't a network's address.");
  return [...new Set(all)];
}

/**
 * Whether a Worker on `zone` may send. Cloudflare says only which domain owns the calling Worker, so
 * an approved `book.example.com` lets in Workers on `example.com`, whose owner is the same. Under `*.` a
 * subdomain may be a zone of its own.
 */
export function zoneApproved(zone: string, networks: string[]): boolean {
  if (SHARED.has(zone) || !zone.includes(".")) return false;
  return networks.some((network) => {
    const host = network.replace(/^\*\./, "").replace(/:\d+$/, "");
    return host === zone || host.endsWith(`.${zone}`) || (network.startsWith("*.") && zone.endsWith(`.${host}`));
  });
}

/**
 * What the app downloads: the SHA-256 of each address, so the list doesn't show them. A `*.` entry isn't
 * in it: the app knows its own domain without asking.
 */
export async function hashedNetworks(networks: string[]): Promise<string[]> {
  const exact = networks.filter((network) => !network.startsWith("*."));
  const hashes = await Promise.all(exact.map(async (network) => {
    const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(network)));
    return Array.from(digest, (byte) => byte.toString(16).padStart(2, "0")).join("");
  }));
  return hashes.sort();
}

/** Days a sender's daily count is kept. */
export const SENDER_DAYS = 30;

/** One row per domain per day: how many calls and notes. `sender` is a Worker's domain, or `not-a-worker`, never an address. */
export async function countSender(db: D1Database, sender: string, approved: boolean, notes: number, nowS: number) {
  await db.prepare(`INSERT INTO senders (sender, day, approved, calls, notes) VALUES (?1, ?2, ?3, 1, ?4)
      ON CONFLICT (sender, day) DO UPDATE SET approved = excluded.approved, calls = calls + 1, notes = notes + excluded.notes`)
    .bind(sender, Math.floor(nowS / 86_400), approved ? 1 : 0, notes).run();
}
