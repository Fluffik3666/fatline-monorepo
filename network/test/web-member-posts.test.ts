import assert from "node:assert/strict";
import { test } from "node:test";
import type { Post } from "../src/protocol/api.ts";
import { MemberTab } from "../web/src/lib/member-posts.ts";

const post = (hash: string, extra: Partial<Post> = {}): Post =>
  ({ hash, fid: 1, time: 100, text: hash, mentions: [], parent: null, parentFid: null, embeds: [], replies: 0, likes: 0, liked: false, deleted: false, ...extra });

test("a profile tab drops unrelated rows, appends once per hash and stops on cursor cycles", () => {
  const tab = new MemberTab();
  tab.accept({ posts: [post("a"), post("b", { fid: 2 }), post("c", { story: true }), post("d", { deleted: true }),
    post("e", { parent: "a" }), post("f", { ends: 100 })], next: "1" }, 1, "posts", false);
  assert.deepEqual(tab.posts.map(p => p.hash), ["a"]);
  tab.accept({ posts: [post("a"), post("g")], next: "2" }, 1, "posts", false);
  tab.accept({ posts: [post("h")], next: "1" }, 1, "posts", false);
  assert.deepEqual(tab.posts.map(p => p.hash), ["a", "g", "h"]);
  assert.equal(tab.next, null);
  tab.accept({ posts: [post("new")], next: "1" }, 1, "posts", true);
  assert.deepEqual(tab.posts.map(p => p.hash), ["new"]);
  assert.equal(tab.next, "1");
});

test("replies keep their recipient and exclude top-level posts", () => {
  const tab = new MemberTab();
  tab.accept({ posts: [post("a"), post("b", { parent: "a", parentFid: 2 })], next: null }, 1, "replies", true);
  assert.deepEqual(tab.posts.map(p => p.parentFid), [2]);
});
