import type { PostPoll } from "../../../src/protocol/api.ts";

/** Limits mirrored from src/protocol/text.ts so the feed loads without importing the protocol bundle. */
export const MIN_POLL_OPTIONS = 2;
export const MAX_POLL_OPTIONS = 4;
export const MAX_POLL_OPTION_CHARACTERS = 40;
/** Up to 3 other voters' faces on a bar, plus yours first on the option you chose. */
export const POLL_FACES_OTHERS = 3;
const POLL_FIDS_KEPT = 4;

const graphemes = new Intl.Segmenter(undefined, { granularity: "grapheme" });

/** A poll's question alone, without its numbered options block: everything before the last blank line. */
export function pollQuestion(text: string): string {
  const split = text.lastIndexOf("\n\n");
  return split >= 0 ? text.slice(0, split) : text;
}

/** Total votes across all options. */
export const pollTotal = (poll: PostPoll): number => poll.counts.reduce((sum, n) => sum + n, 0);

/** "No votes yet", "1 vote", or "N votes". */
export const pollCountLabel = (total: number): string =>
  total === 0 ? "No votes yet" : total === 1 ? "1 vote" : `${total} votes`;

/**
 * Who chose an option, as faces: up to three others in the order sent, and yours first on the option
 * you chose, whether or not the network named you (matching apple/iPhone/NetworkPollBars.swift).
 */
export function pollFaces(poll: PostPoll, index: number, ownFid: number): number[] {
  const sent = poll.fids[index] ?? [];
  const others = sent.filter((fid) => fid !== ownFid).slice(0, POLL_FACES_OTHERS);
  return poll.voted === index && ownFid ? [ownFid, ...others] : others;
}

/** A poll as it reads once `fid` votes for `option` (or moves their vote there). */
export function votePoll(poll: PostPoll, option: number, fid: number): PostPoll {
  if (option < 0 || option >= poll.options.length || poll.voted === option) return poll;
  const counts = [...poll.counts];
  const fids = poll.fids.map((list) => [...list]);
  if (poll.voted !== null && poll.voted >= 0 && poll.voted < counts.length) {
    counts[poll.voted] = Math.max(0, (counts[poll.voted] ?? 0) - 1);
    fids[poll.voted] = (fids[poll.voted] ?? []).filter((each) => each !== fid);
  }
  counts[option] = (counts[option] ?? 0) + 1;
  fids[option] = [fid, ...(fids[option] ?? []).filter((each) => each !== fid)].slice(0, POLL_FIDS_KEPT);
  return { ...poll, counts, fids, voted: option };
}

/** One line, line breaks turned into spaces, kept to MAX_POLL_OPTION_CHARACTERS graphemes. */
export function cleanOption(raw: string): string {
  const oneLine = raw.replace(/[\r\n]+/g, " ");
  const parts = Array.from(graphemes.segment(oneLine), (part) => part.segment);
  return parts.length <= MAX_POLL_OPTION_CHARACTERS ? oneLine : parts.slice(0, MAX_POLL_OPTION_CHARACTERS).join("");
}
