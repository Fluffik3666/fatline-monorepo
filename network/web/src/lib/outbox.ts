import type { ActivityPage, FeedThread, Post, Thread, ThreadsPage } from "../../../src/protocol/api.ts";
import { ApiError, Offline } from "./api.ts";
import type { Api } from "./api.ts";
import { votePoll } from "./poll.ts";
import type { Store } from "./store.ts";

/**
 * What this browser has signed and the network hasn't answered for yet. Each is drawn at once, as if
 * it had gone through, and kept on the computer until it does: with no connection it waits, and goes
 * when there's one. A message the network refuses is dropped, which undoes what was drawn.
 */
export interface Pending {
  /** The signed message's hash. */
  id: string;
  kind: "post" | "like" | "unlike" | "remove" | "vote";
  bytes: Uint8Array;
  /** When it was signed, in Unix seconds. */
  time: number;
  /** A post or reply, as it will read. */
  post?: Post;
  /** What it's about: the post replied to, liked, unliked, voted in, or deleted. */
  target?: string;
  /** For a vote: the option index (0 to 3) and the voter's FID. */
  option?: number;
  fid?: number;
  /** The network took it. It stays drawn until the next read has it, so nothing flickers. */
  sent?: boolean;
}

export interface Flushed {
  /** What changed in the list: something was sent, or refused. */
  changed: boolean;
  /** Refusals, in the network's words. */
  refused: string[];
  offline: boolean;
}

export class Outbox {
  private readonly store: Store;
  private readonly api: Api;
  private sending: Promise<Flushed> | null = null;

  constructor(store: Store, api: Api) {
    this.store = store;
    this.api = api;
  }

  async list(): Promise<Pending[]> {
    return (await this.store.get<Pending[]>("outbox")) ?? [];
  }

  add(pending: Pending): Promise<Pending[]> {
    return this.store.update<Pending[]>("outbox", (list = []) => [...list, pending]);
  }

  /** A send that finished during the read still needs its own confirmation. */
  settle(snapshot: Pending[]): Promise<Pending[]> {
    const confirmed = new Set(snapshot.filter(item => item.sent).map(item => item.id));
    return this.store.update<Pending[]>("outbox", (list = []) => list.filter((item) => !item.sent || !confirmed.has(item.id)));
  }

  /** Sends everything waiting, oldest first, one run at a time. Stops at the first with no connection. */
  flush(): Promise<Flushed> {
    this.sending ??= this.run().finally(() => (this.sending = null));
    return this.sending;
  }

  private async run(): Promise<Flushed> {
    const result: Flushed = { changed: false, refused: [], offline: false };
    for (const pending of await this.list()) {
      if (pending.sent) continue;
      try {
        const headers: Record<string, string> = { "content-type": "application/octet-stream" };
        if (pending.kind === "post") headers["fatline-previews"] = "server";
        await this.api.request("POST", "/messages", pending.bytes, headers);
      } catch (error) {
        // A timeout or a server failure can happen after acceptance. Retry the same signed
        // bytes on the next refresh, in order, so the network sees the same post hash.
        if (error instanceof Offline || (error instanceof ApiError && (error.status === 408 || error.status >= 500))) {
          result.offline = true;
          break;
        }
        // Signed out mid-way: it stays, and goes once this browser is signed in again.
        if (error instanceof ApiError && error.status === 401) throw error;
        await this.store.update<Pending[]>("outbox", (list = []) => list.filter((item) => item.id !== pending.id));
        result.refused.push(error instanceof Error ? error.message : "The network refused that.");
        result.changed = true;
        continue;
      }
      await this.store.update<Pending[]>("outbox", (list = []) =>
        list.map((item) => item.id === pending.id ? { ...item, sent: true } : item));
      result.changed = true;
    }
    return result;
  }
}

/** Only reread the copies a like or unlike could have changed. Other writes can move whole rows. */
export function reactionReads(sent: Pending[], feed: ThreadsPage | null, activity: ActivityPage | null,
                              thread: { data: Thread | null; conversation: Thread | null } | null) {
  if (!sent.every(item => (item.kind === "like" || item.kind === "unlike") && item.target)) return null;
  return postReads(new Set(sent.map(item => item.target!)), feed, activity, thread);
}

/** A preview or like can change any visible copy of the post. */
export function postReads(targets: ReadonlySet<string>, feed: ThreadsPage | null, activity: ActivityPage | null,
                          thread: { data: Thread | null; conversation: Thread | null } | null) {
  const affected = (post: Post) => targets.has(post.hash);
  const contains = (row: Thread) => affected(row.post) || row.replies.some(affected);
  return {
    feed: !!feed?.items.some(row => contains(row) || row.run?.some(affected)),
    activity: !!activity?.items.some(item => affected(item.post) || (item.parent && affected(item.parent))),
    thread: !!(thread?.data && contains(thread.data) || thread?.conversation && contains(thread.conversation)),
  };
}

/** A post with what's waiting applied to it: a like or unlike of it, a vote in it, a reply to it, its own delete. */
export function touched(post: Post, pending: Pending[]): Post {
  let next = post;
  for (const each of pending) {
    if (each.target !== post.hash) continue;
    if (each.kind === "like" || each.kind === "unlike") {
      const liked = each.kind === "like";
      next = { ...next, liked, likes: Math.max(0, next.likes + Number(liked) - Number(next.liked)) };
    }
    if (each.kind === "vote" && next.poll && each.option !== undefined && each.fid !== undefined) {
      next = { ...next, poll: votePoll(next.poll, each.option, each.fid) };
    }
    if (each.kind === "post") next = { ...next, replies: next.replies + 1 };
    if (each.kind === "remove") {
      const { poll: _, ...rest } = next;
      next = { ...rest, deleted: true, text: "", embeds: [] };
    }
  }
  return next;
}

/** Hashes already in what the network sent, so a message isn't drawn twice once a read has it. */
const known = (posts: Post[]) => new Set(posts.map((post) => post.hash));

/** The feed with what's waiting drawn in: new posts first, and likes, replies' counts, and deletes where they land. */
export function feedWith(feed: ThreadsPage, pending: Pending[]): ThreadsPage {
  if (!pending.length) return feed;
  const have = known(feed.items.flatMap((item) => [item.post, ...(item.run ?? []), ...item.replies]));
  const posts = pending.filter((each) => each.kind === "post" && each.post && !each.post.parent && !have.has(each.id)).map((each): FeedThread => ({ post: each.post!, replies: [], more: false }));
  // A reply the network already counted isn't counted again.
  const fresh = pending.filter((each) => !(each.kind === "post" && each.sent && each.post?.parent));
  // A run ends before a post of it that's deleted, as the network's next read will end it.
  const runOf = (run: Post[]) => {
    const drawn = run.map((each) => touched(each, fresh));
    const gone = drawn.findIndex((each) => each.deleted);
    return gone < 0 ? drawn : drawn.slice(0, gone);
  };
  const items = [...posts.reverse(), ...feed.items]
    .map((item) => ({ ...item, post: touched(item.post, fresh), replies: item.replies.map((reply) => touched(reply, fresh)), ...(item.run ? { run: runOf(item.run) } : {}) }))
    // A deleted post with nothing under it goes; with replies it stays as its placeholder, as the network keeps it.
    .filter((item) => !(item.post.deleted && !item.replies.length && !item.run?.length && pending.some((each) => each.kind === "remove" && each.target === item.post.hash)));
  return { ...feed, items };
}

/** A post's pane with what's waiting drawn in: new replies last, as the network orders them. */
export function threadWith(thread: Thread, pending: Pending[]): Thread {
  if (!pending.length) return thread;
  const have = known([thread.post, ...thread.replies]);
  const inside = (hash: string | null | undefined) => hash === thread.post.hash || (hash != null && have.has(hash));
  const replies = pending.filter((each) => each.kind === "post" && each.post && inside(each.post.parent) && !have.has(each.id)).map((each) => each.post!);
  const fresh = pending.filter((each) => !(each.kind === "post" && each.sent));
  return { post: touched(thread.post, fresh), replies: [...thread.replies, ...replies].map((reply) => touched(reply, fresh)) };
}

/** Activity's own posts, with likes and deletes of them drawn in. */
export function activityWith(activity: ActivityPage, pending: Pending[]): ActivityPage {
  if (!pending.length) return activity;
  return { ...activity, items: activity.items.map((item) => ({ ...item, post: touched(item.post, pending) })) };
}
