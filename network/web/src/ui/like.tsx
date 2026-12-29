import { useState } from "preact/hooks";
import { createPortal, lazy, Suspense } from "preact/compat";
import type { Post } from "../../../src/protocol/api.ts";
import { toggleLike } from "../app.ts";
import { Icon } from "./bits.tsx";

const Likers = lazy(() => import("./likers.tsx"));

/**
 * Like, and the count that opens who liked. The heart only likes: an emoji reaction an older app sent
 * counts as a like and shows as a heart.
 */
export function Like({ post }: { post: Post }) {
  const [people, list] = useState(false);
  return <>
    <button class={`act like${post.liked ? " lit" : ""}`} aria-label={`${post.liked ? "Unlike" : "Like"}, ${post.likes} likes`}
      aria-pressed={post.liked} onClick={() => void toggleLike(post)}>
      <Icon name="heart" size={18} filled={post.liked} />
    </button>
    {post.likes > 0 && <button class={`act like-count${post.liked ? " lit" : ""}`} aria-label={`Who liked, ${post.likes}`} onClick={() => list(true)}>
      {post.likes}</button>}
    {people && createPortal(<Suspense fallback={null}><Likers hash={post.hash} close={() => list(false)} /></Suspense>, document.body)}
  </>;
}
