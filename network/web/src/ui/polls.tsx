import type { Post } from "../../../src/protocol/api.ts";
import { openVoters, state, vote } from "../app.ts";
import { pollCountLabel, pollFaces, pollTotal } from "../lib/poll.ts";
import { Avatar } from "./bits.tsx";

/**
 * A poll under its question: a bar per option with the faces of who chose it and its
 * count, from the start. Bars keep their outline until you vote; then yours fills darker with semibold
 * label and count. Clicking a bar votes or moves your vote; clicking yours does nothing. Under the bars,
 * the vote count opens who voted.
 */
export function PollBars({ post }: { post: Post }) {
  const poll = post.poll;
  if (!poll) return null;
  const total = pollTotal(poll);
  const label = pollCountLabel(total);
  return (
    <div class="poll">
      <div class="poll-bars">
        {poll.options.map((option, index) => {
          const mine = poll.voted === index;
          const count = poll.counts[index] ?? 0;
          const share = total > 0 ? (count / total) * 100 : 0;
          const faces = pollFaces(poll, index, state.fid);
          return (
            <button
              type="button"
              key={index}
              class={`poll-bar${poll.voted === null ? " open" : ""}${mine ? " mine" : ""}`}
              aria-pressed={mine}
              aria-label={`${option}, ${count === 1 ? "1 vote" : `${count} votes`}`}
              onClick={() => void vote(post, index)}
            >
              <span class="poll-fill" style={{ width: `${share}%` }} aria-hidden="true" />
              <span class="poll-label">{option}</span>
              {faces.length ? (
                <span class="poll-faces" aria-hidden="true">
                  {faces.map((fid, i) => (
                    <span class="person" key={fid} style={{ zIndex: faces.length - i }}>
                      <Avatar fid={fid} size={20} />
                    </span>
                  ))}
                </span>
              ) : null}
              <span class="poll-count">{count}</span>
            </button>
          );
        })}
      </div>
      {total > 0 ? (
        <button type="button" class="poll-total meta" onClick={() => openVoters(post, poll)}>{label}</button>
      ) : (
        <span class="poll-total meta">{label}</span>
      )}
    </div>
  );
}
