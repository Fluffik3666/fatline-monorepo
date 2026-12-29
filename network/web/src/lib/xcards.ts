import type { Post, SentPreview } from "../../../src/protocol/api.ts";
import { hidesText, withoutHidden } from "../../../src/protocol/text.ts";
import type { Api } from "./api.ts";
import { xPostLink } from "./feed.ts";

/**
 * Cards for links to posts on X in posts written here. The apps read a link's page and send its card after the
 * post (apple/Shared/NetworkPreviews.swift), but a browser can't read x.com's page, so a post from the web
 * would have a bare link. X's own oEmbed does answer this page: the author's name and handle, and the post's
 * text. The card says what X's page says, in its title "Name (@handle) on X", so every app draws it as a post.
 * oEmbed has no picture, so the card shows the handle's letter.
 *
 * Only a post's author can send its cards, and only for a post the network has, so this looks at what
 * a read brought: this member's own posts with a link to X and no card. That's a post just sent from
 * here, and any other that has none because X didn't answer.
 */

/** X's oEmbed, the one other site this app talks to (connect-src in WEB_CSP, network/src/server/web.ts). */
export const X_OEMBED = "https://publish.x.com/oembed";

/** What a network takes in a preview's title or description (TEXT in network/src/server/http.ts). */
const MAX_CHARACTERS = 300;
const MAX_UNITS = 1200;
/** A longer name is cut, so the title still ends "(@handle) on X". X allows 50. */
const MAX_NAME = 100;
/** How long a post from an app waits for that app's own card, which has the picture, before this sends one. */
export const APP_WAIT_SECONDS = 120;
/** How long a link X didn't answer for waits before it's asked about again. */
export const RETRY_MS = 15 * 60_000;
/** How long X has to answer. */
const TIMEOUT_MS = 8000;

const segmenter = new Intl.Segmenter("en", { granularity: "grapheme" });
const ENTITIES: Record<string, string> = {
  amp: "&", lt: "<", gt: ">", quot: '"', apos: "'", nbsp: " ", mdash: "—", ndash: "–", hellip: "…", lsquo: "‘", rsquo: "’", ldquo: "“", rdquo: "”",
};

/** Named and numeric entities, as X writes them in oEmbed's HTML. One it doesn't know stays as written. */
export function decodeEntities(text: string): string {
  return text.replace(/&(?:#[xX]([0-9a-fA-F]{1,6})|#(\d{1,7})|([a-zA-Z]+));/g, (whole, hex: string | undefined, decimal: string | undefined, name: string | undefined) => {
    if (name !== undefined) return ENTITIES[name] ?? whole;
    const code = hex !== undefined ? parseInt(hex, 16) : Number(decimal);
    return code > 0 && code <= 0x10ffff && !(code >= 0xd800 && code <= 0xdfff) ? String.fromCodePoint(code) : "�";
  });
}

/**
 * Text from X as a network takes it, the same rules as the apps' `LinkPreview.networkText`: nothing
 * that hides or reverses text, spaces collapsed, at most 300 characters. With `lineBreaks`, as a post's
 * text, its lines stay, with one blank line at most between them. Undefined when nothing is left.
 */
export function previewText(text: string, lineBreaks: boolean, max = MAX_CHARACTERS): string | undefined {
  const lines = (lineBreaks ? text.replace(/\r\n?/g, "\n").split("\n") : [text]).map((line) => withoutHidden(line).replace(/\s+/g, " ").trim());
  let characters = Array.from(segmenter.segment(lines.join("\n").replace(/\n{3,}/g, "\n\n").trim()), (piece) => piece.segment).slice(0, max);
  // Only piles of marks reach a network's other cap, 1,200 UTF-16 units.
  while (characters.join("").length > MAX_UNITS) characters = characters.slice(0, -1);
  // Cutting and trimming can leave a variation selector first, with nothing to vary.
  const cleaned = characters.join("").trim().replace(/^[︀-️\u{E0100}-\u{E01EF}]+/u, "").trim();
  return cleaned && !hidesText(cleaned, { lineBreaks }) ? cleaned : undefined;
}

/**
 * A card for `link` from X's oEmbed answer, or null when it isn't one. The title is X's page's, "Name
 * (@handle) on X". The description is the post's text from its `<p>`, with its line breaks, and without
 * the pic.twitter.com link at its end, which X's page leaves out too since the photo isn't text.
 */
export function previewFromOEmbed(link: string, answer: unknown): SentPreview | null {
  if (typeof answer !== "object" || answer === null) return null;
  const { author_name: name, author_url: author, html } = answer as Record<string, unknown>;
  const handle = typeof author === "string" ? /^https:\/\/(?:www\.)?(?:x|twitter)\.com\/([A-Za-z0-9_]{1,15})\/?$/i.exec(author)?.[1] : undefined;
  if (!handle) return null;
  const shown = (typeof name === "string" ? previewText(name, false, MAX_NAME) : undefined) ?? handle;
  const title = previewText(`${shown} (@${handle}) on X`, false);
  if (!title) return null;
  const paragraph = typeof html === "string" ? /<p\b[^>]*>([\s\S]*?)<\/p>/i.exec(html)?.[1] : undefined;
  const text = paragraph === undefined ? undefined : previewText(decodeEntities(paragraph
    .replace(/<a\b[^>]*>\s*pic\.(?:twitter|x)\.com\/[^<]*<\/a>/gi, "")
    .replace(/<br\s*\/?>/gi, "\n")
    .replace(/<[^>]*>/g, "")), true);
  return { url: link, title, ...(text ? { description: text } : {}) };
}

/** Where to ask X about `link`, by its handle and ID alone, or null when it isn't a post on X. */
export function oembedAddress(link: string): string | null {
  const post = xPostLink(link);
  if (!post) return null;
  return `${X_OEMBED}?${new URLSearchParams({ url: `https://x.com/${post.handle}/status/${post.id}`, omit_script: "1", dnt: "true" })}`;
}

export type Get = (address: string, init: RequestInit) => Promise<Response>;

/**
 * Asks X's oEmbed for a card for `link`. No cookies go, so X can't tie it to an account signed in on
 * this browser, and no referrer, so X doesn't learn the network's address. Null for anything else than
 * a post X answers for: a deleted post, a protected account, or no answer within 8 seconds.
 */
export async function readXPost(link: string, get: Get = (address, init) => fetch(address, init)): Promise<SentPreview | null> {
  const address = oembedAddress(link);
  if (!address) return null;
  try {
    const response = await get(address, { credentials: "omit", referrerPolicy: "no-referrer", signal: AbortSignal.timeout(TIMEOUT_MS) });
    return response.ok ? previewFromOEmbed(link, await response.json()) : null;
  } catch {
    return null;
  }
}

/**
 * `fid`'s own posts in `posts` with a link to a post on X and no card, once each. `ours` are posts this
 * browser sent. One from elsewhere, an app, waits APP_WAIT_SECONDS for that app's own card.
 */
export function missingXCards(posts: Post[], fid: number, ours: ReadonlySet<string>, now = Date.now()): { hash: string; url: string }[] {
  const seen = new Set<string>();
  return posts.flatMap((post) => {
    if (post.fid !== fid || post.deleted || (!ours.has(post.hash) && now / 1000 - post.time < APP_WAIT_SECONDS)) return [];
    return post.embeds.flatMap((embed) => {
      if (embed.type !== "link" || embed.post !== undefined || embed.preview || !xPostLink(embed.url)) return [];
      const key = `${post.hash} ${embed.url}`;
      return seen.has(key) || !seen.add(key) ? [] : [{ hash: post.hash, url: embed.url }];
    });
  });
}

/**
 * Sends the missing cards, each link at most once while this page is open, or again after RETRY_MS
 * when X didn't answer or the network refused.
 */
export class XCards {
  private readonly api: Api;
  private readonly get: Get | undefined;
  /** When each post's link was last asked about. One whose card went is never asked about again. */
  private readonly asked = new Map<string, number>();

  constructor(api: Api, get?: Get) {
    this.api = api;
    this.get = get;
  }

  /** Answers whether any card went, so the caller can read again and show it. */
  async fill(posts: Post[], fid: number, ours: ReadonlySet<string> = new Set(), now = Date.now()): Promise<boolean> {
    const due = missingXCards(posts, fid, ours, now).filter(({ hash, url }) => now - (this.asked.get(`${hash} ${url}`) ?? -Infinity) >= RETRY_MS);
    if (!due.length) return false;
    for (const { hash, url } of due) this.asked.set(`${hash} ${url}`, now);
    const byPost = new Map<string, string[]>();
    for (const { hash, url } of due) byPost.set(hash, [...(byPost.get(hash) ?? []), url]);
    let sent = false;
    for (const [hash, links] of byPost) {
      const previews = (await Promise.all(links.map((link) => readXPost(link, this.get)))).filter((preview): preview is SentPreview => preview !== null);
      if (!previews.length) continue;
      try {
        await this.api.request("PUT", `/posts/${hash}/previews`, { previews });
        for (const preview of previews) this.asked.set(`${hash} ${preview.url}`, Infinity);
        sent = true;
      } catch {
        // Asked about again after RETRY_MS, like a link X didn't answer for.
      }
    }
    return sent;
  }
}
