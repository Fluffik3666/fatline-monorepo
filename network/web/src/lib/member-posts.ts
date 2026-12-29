import type { MemberPostsPage, Post } from "../../../src/protocol/api.ts";

export type Kind = "posts" | "replies";

/** One tab for one visit. The server cursor describes the rows it returned, even if some are discarded. */
export class MemberTab {
  posts: Post[] = [];
  next: string | null = null;
  loaded = false;
  loading = false;
  error = "";
  retryFirst = false;
  top = 0;
  private cursors = new Set<string>();

  accept(page: MemberPostsPage, fid: number, kind: Kind, reset: boolean) {
    if (reset) {
      this.posts = [];
      this.cursors.clear();
    }
    const hashes = new Set(this.posts.map(post => post.hash));
    for (const post of page.posts) {
      if (hashes.has(post.hash) || post.fid !== fid || post.deleted || post.story || post.storyReply || post.ends != null ||
          (post.parent != null) !== (kind === "replies")) continue;
      hashes.add(post.hash);
      this.posts.push(post);
    }
    this.loaded = true;
    this.next = page.next && !this.cursors.has(page.next) ? page.next : null;
    if (this.next) this.cursors.add(this.next);
  }
}
