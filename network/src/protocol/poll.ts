import { DraftError } from "./messages.ts";
import { byteLength, characterCount, MAX_POLL_OPTION_CHARACTERS, MAX_POLL_OPTIONS, MIN_POLL_OPTIONS } from "./text.ts";

/**
 * A poll's text (docs/NETWORK.md, Polls): the question, a blank line, then one numbered line for each
 * option, `1. Tartine Manufactory`. The same rules as `NetworkPolls` in apple/Shared/NetworkPoll.swift.
 * Rules 1 to 4 work on code points, not a person's characters, so both readers agree.
 */

const CONTROL = /[\u0000-\u001F\u007F-\u009F]/u;
/** What leaves a question empty: U+0020 and U+0009 to U+000D. */
const BLANK = /[ \u0009-\u000D]/gu;

/** What's wrong with one option, or nothing. */
function optionProblem(option: string): string | undefined {
  const count = characterCount(option);
  if (count < 1 || count > MAX_POLL_OPTION_CHARACTERS) return `An option is 1 to ${MAX_POLL_OPTION_CHARACTERS} characters`;
  if (option.startsWith(" ") || option.endsWith(" ")) return "An option can't begin or end with a space";
  if (CONTROL.test(option)) return "An option can't have control characters";
  return undefined;
}

/** The question, a blank line, and the options as numbered lines. Trims nothing; refuses options that break rules 2 to 4. */
export function pollText(question: string, options: string[]): string {
  if (options.length < MIN_POLL_OPTIONS || options.length > MAX_POLL_OPTIONS) {
    throw new DraftError(`A poll has ${MIN_POLL_OPTIONS} to ${MAX_POLL_OPTIONS} options`);
  }
  for (const option of options) {
    const problem = optionProblem(option);
    if (problem) throw new DraftError(problem);
  }
  return `${question}\n\n${options.map((option, index) => `${index + 1}. ${option}`).join("\n")}`;
}

/**
 * The question as signed (mentions out) and the options, or null when `text` isn't a poll's. `positions`
 * are the signed mentions' byte offsets, none past the question's end.
 */
export function readPoll(text: string, positions: number[]): { question: string; options: string[] } | null {
  const split = text.lastIndexOf("\n\n");
  if (split < 0) return null;
  const question = text.slice(0, split);
  const lines = text.slice(split + 2).split("\n");
  if (lines.length < MIN_POLL_OPTIONS || lines.length > MAX_POLL_OPTIONS) return null;
  const options: string[] = [];
  for (const [index, line] of lines.entries()) {
    const prefix = `${index + 1}. `;
    if (!line.startsWith(prefix)) return null;
    const option = line.slice(prefix.length);
    if (optionProblem(option)) return null;
    options.push(option);
  }
  const length = byteLength(question);
  if (positions.some((position) => position > length)) return null;
  if (positions.length === 0 && question.replace(BLANK, "") === "") return null;
  return { question, options };
}
