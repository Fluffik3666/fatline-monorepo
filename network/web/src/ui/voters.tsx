import { useEffect, useState } from "preact/hooks";
import type { PostVoters } from "../../../src/protocol/api.ts";
import { closeVoters, memberOf, nameOf, navigate, readVoters } from "../app.ts";
import { pollCountLabel, pollTotal } from "../lib/poll.ts";
import { Avatar, Icon, useApp } from "./bits.tsx";

/**
 * Who voted: a section per option in order, each with its label and count from the post, then who chose it
 * newest first, "You" first in yours. An option nobody chose shows its header and count alone. Read when opened
 * and never cached.
 */
export default function VotersModal() {
  const { voters: target, fid: ownFid } = useApp();
  const [list, setList] = useState<PostVoters["voters"]>([]);
  const [loaded, setLoaded] = useState(false);
  const [failure, setFailure] = useState("");

  useEffect(() => {
    if (!target) return;
    let live = true;
    setList([]);
    setLoaded(false);
    setFailure("");
    void readVoters(target.post.hash).then(
      (voters) => {
        if (!live) return;
        setList(voters);
        setLoaded(true);
      },
      (error) => {
        if (!live) return;
        setFailure(error instanceof Error ? error.message : "Couldn't load votes.");
        setLoaded(true);
      },
    );
    return () => { live = false; };
  }, [target?.post.hash]);

  if (!target) return null;
  const { poll } = target;
  const total = pollTotal(poll);
  const title = pollCountLabel(total);

  return (
    <div class="sheet-back" onClick={(event) => event.target === event.currentTarget && closeVoters()}>
      <div
        class="sheet"
        role="dialog"
        aria-modal="true"
        aria-label={title}
        tabIndex={-1}
        onKeyDown={(event) => event.key === "Escape" && closeVoters()}
        ref={(element) => element?.focus()}
      >
        <header class="head">
          <h2 class="title">{title}</h2>
          <button type="button" class="tap end" aria-label="Close" onClick={closeVoters}><Icon name="x" /></button>
        </header>
        <div class="scroll sheet-body">
          {failure && loaded ? <p class="danger" role="alert">{failure}</p> : null}
          {poll.options.map((option, index) => {
            const count = poll.counts[index] ?? 0;
            const others = list.filter((voter) => voter.option === index && voter.fid !== ownFid);
            const you = poll.voted === index && ownFid
              ? (list.find((voter) => voter.fid === ownFid) ?? { fid: ownFid, username: nameOf(ownFid), avatar: memberOf(ownFid)?.avatar ?? null, option: index, time: 0 })
              : null;
            const chose = you ? [you, ...others] : others;
            return (
              <section class="voters-group" key={index}>
                <div class="voters-head">
                  <span class="strong grow">{option}</span>
                  <span class="meta voters-count">{count}</span>
                </div>
                <div class="rule" />
                {!loaded ? (
                  Array.from({ length: Math.min(count, 3) }, (_, i) => (
                    <div class="voter-row" key={i} aria-hidden="true">
                      <span class="av s32" />
                      <span class="voter-sk" />
                    </div>
                  ))
                ) : (
                  chose.map((voter) => (
                    <button
                      type="button"
                      class="voter-row"
                      key={voter.fid}
                      onClick={() => (closeVoters(), navigate(`/members/${voter.fid}`))}
                    >
                      <Avatar fid={voter.fid} username={voter.username} src={voter.avatar} size={32} />
                      <span class="grow clip">{voter.fid === ownFid ? "You" : (memberOf(voter.fid)?.username ?? voter.username)}</span>
                    </button>
                  ))
                )}
              </section>
            );
          })}
        </div>
      </div>
    </div>
  );
}
