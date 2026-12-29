import { badRequest, base64url, fromBase64url } from "./http.ts";

/** Where a page of a list ended, as `time:last` in base64url: newest first, `last` breaking a tie. */
const write = (time: number, last: string | number) => base64url(new TextEncoder().encode(`${time}:${last}`));

function read(text: string | null, shape: RegExp): { time: number; last: string } | null {
  if (!text) return null;
  const decoded = fromBase64url(text);
  const match = decoded && shape.exec(new TextDecoder().decode(decoded));
  if (!match) throw badRequest("That cursor isn't valid.");
  return { time: Number(match[1]), last: match[2]! };
}

/** For lists of posts: the last one's time and hash. */
export const cursorFor = (row: { time: number; hash: string }) => write(row.time, row.hash);
export function readCursor(text: string | null): { time: number; hash: string } | null {
  const at = read(text, /^(\d{1,12}):(0x[0-9a-f]{40})$/);
  return at && { time: at.time, hash: at.last };
}

/** For lists of people, a post's likers and a poll's voters: the last one's time and FID. */
export const personCursorFor = (row: { time: number; fid: number }) => write(row.time, row.fid);
export function readPersonCursor(text: string | null): { time: number; fid: number } | null {
  const at = read(text, /^(\d{1,12}):(\d{1,16})$/);
  return at && { time: at.time, fid: Number(at.last) };
}

/** How many people a page names, unless `limit` asks for fewer. */
const PEOPLE = 100;

export function peopleLimit(asked: string | null): number {
  if (asked !== null && !/^(?:[1-9]|[1-9]\d|100)$/.test(asked)) throw badRequest("A limit is 1 to 100.");
  return asked === null ? PEOPLE : Number(asked);
}
