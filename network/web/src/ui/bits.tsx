import type { ComponentChildren } from "preact";
import { useEffect, useReducer } from "preact/hooks";
import type { Post } from "../../../src/protocol/api.ts";
import { FEEDBACK_FID, memberOf, navigate, state, subscribe } from "../app.ts";
import type { State } from "../app.ts";
import { shownText } from "../lib/feed.ts";
import { pictureLook } from "../lib/picture.ts";

/** The app's state, read again whenever it changes. */
export function useApp(): State {
  const [, changed] = useReducer((count: number) => count + 1, 0);
  const drawn = state;
  useEffect(() => {
    // Effects run after the first paint, and what's kept on this computer can arrive before that:
    // a change made in between would otherwise never be drawn.
    if (state !== drawn) changed(0);
    return subscribe(() => changed(0));
  }, []);
  return state;
}

const ICONS = {
  bookmark: "M6 3h12v18l-6-4-6 4Z",
  search: "M18 10a8 8 0 1 1-16 0 8 8 0 1 1 16 0M16 16l6 6",
  play: "M7 4v16l13-8Z",
  pause: "M8 5v14M16 5v14",
  send: "M12 20V4M5 11l7-7 7 7",
  bubble: "M12 3.5c5 0 9 3.4 9 7.6s-4 7.6-9 7.6c-1 0-2-.1-2.9-.4L4 20.5l1.4-4.2C4 14.9 3 13.1 3 11.1 3 6.9 7 3.5 12 3.5z",
  /** feedback's picture: the bubble with two lines, as the iPhone's text.bubble. */
  lines: "M12 3.5c5 0 9 3.4 9 7.6s-4 7.6-9 7.6c-1 0-2-.1-2.9-.4L4 20.5l1.4-4.2C4 14.9 3 13.1 3 11.1 3 6.9 7 3.5 12 3.5zM8 9.5h8M8 13h5",
  heart: "M12 20.5s-8.5-5-8.5-11A4.8 4.8 0 0 1 12 6.6a4.8 4.8 0 0 1 8.5 2.9c0 6-8.5 11-8.5 11z",
  tray: "M3 13l3-8h12l3 8v6a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1zM3 13h5l1.5 2.5h5L16 13h5",
  house: "M4 11l8-7 8 7v8a1 1 0 0 1-1 1h-4v-6H9v6H5a1 1 0 0 1-1-1z",
  people: "M9 11a3.5 3.5 0 1 0 0-7 3.5 3.5 0 0 0 0 7zM2.5 20c0-3.6 2.9-6 6.5-6s6.5 2.4 6.5 6M16 4.3a3.5 3.5 0 0 1 0 6.4M18 14.4c2.1.8 3.5 2.8 3.5 5.6",
  sliders: "M4 7h10M18 7h2M4 17h2M10 17h10M16 5v4M8 15v4",
  link: "M10 14a4 4 0 0 0 5.7 0l3-3a4 4 0 0 0-5.7-5.7l-1 1M14 10a4 4 0 0 0-5.7 0l-3 3a4 4 0 0 0 5.7 5.7l1-1",
  x: "M6 6l12 12M18 6L6 18",
  lock: "M6 10.5h12a1 1 0 0 1 1 1V20a1 1 0 0 1-1 1H6a1 1 0 0 1-1-1v-8.5a1 1 0 0 1 1-1zM8 10.5V7a4 4 0 0 1 8 0v3.5",
  calendar: "M4 6.5h16a1 1 0 0 1 1 1V20a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1V7.5a1 1 0 0 1 1-1zM3 11h18M8 3.5v5M16 3.5v5",
  check: "M6 12.5l4 4 8-8.5",
  /** A passkey. */
  key: "M10.4 10a6 6 0 1 1 3.6 3.6L11.6 16H9v3H6v2H3v-3.6ZM17.5 6.5h.01",
  back: "M15 5l-7 7 7 7",
  eye: "M2.5 12S6 5.5 12 5.5 21.5 12 21.5 12 18 18.5 12 18.5 2.5 12 2.5 12ZM12 9.2a2.8 2.8 0 1 0 0 5.6 2.8 2.8 0 0 0 0-5.6Z",
  eyeOff: "M4 4l16 16M9.9 5.7A9 9 0 0 1 12 5.5c6 0 9.5 6.5 9.5 6.5a17 17 0 0 1-2.6 3.3M6.2 7.4A16 16 0 0 0 2.5 12S6 18.5 12 18.5a9 9 0 0 0 4.2-1M10 10a2.8 2.8 0 0 0 4 4",
  next: "M9 5l7 7-7 7",
  out: "M7 17L17 7M8 7h9v9",
  reply: "M10 5l-7 6 7 6v-4c5 0 8 1.5 11 6-.5-7-4-11-11-11.5z",
  at: "M16 12a4 4 0 1 0-8 0 4 4 0 0 0 8 0zm0 0v1.5a2.5 2.5 0 0 0 5 0V12a9 9 0 1 0-3.5 7.1",
  quote: "M4 5h16v11H9l-5 4z",
  person: "M12 12a4 4 0 1 0 0-8 4 4 0 0 0 0 8zM4 21c0-4 3.6-7 8-7s8 3 8 7",
  mute: "M11 5L6 9H3v6h3l5 4zM22 9l-6 6M16 9l6 6",
  laptop: "M5 5h14a1 1 0 0 1 1 1v10H4V6a1 1 0 0 1 1-1zM2 19h20",
  phone: "M8 2h8a2 2 0 0 1 2 2v16a2 2 0 0 1-2 2H8a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2zM11 18h2",
  bang: "M12 6v7M12 17.5h.01",
  /** Signing out, as the iPhone's rectangle.portrait.and.arrow.right. */
  signOut: "M9 21H5a1 1 0 0 1-1-1V4a1 1 0 0 1 1-1h4M16 17l5-5-5-5M21 12H9",
  /** Leaving the network, as the iPhone's person.badge.minus. */
  leave: "M10 12a4 4 0 1 0 0-8 4 4 0 0 0 0 8zM3 21c0-4 3.1-7 7-7s7 3 7 7M16 10h6",
  photo: "M4 5h16a1 1 0 0 1 1 1v12a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1V6a1 1 0 0 1 1-1zM3 16l5-5 4 4 3-3 6 6M15.5 9.5h.01",
  /** A poll in the composer: three horizontal bars from the leading edge, as iPhone's chart.bar turned a quarter. */
  poll: "M4 6h10M4 12h16M4 18h7",
  /** Face ID / passkey icon, 24x24 viewBox. */
  face: "M3.5 8.5V6a2.5 2.5 0 0 1 2.5-2.5h2.5M15.5 3.5H18A2.5 2.5 0 0 1 20.5 6v2.5M20.5 15.5V18a2.5 2.5 0 0 1-2.5 2.5h-2.5M8.5 20.5H6A2.5 2.5 0 0 1 3.5 18v-2.5M9 9v2M15 9v2M12 9v4h-1.2M9 16c1.7 1.4 4.3 1.4 6 0",
} as const;

export function Icon({ name, size = 24, bold, filled }: { name: keyof typeof ICONS; size?: number; bold?: boolean; filled?: boolean }) {
  return (
    <svg class={`icon${bold ? " bold" : ""}${filled ? " filled" : ""}`} width={size} height={size} viewBox="0 0 24 24" aria-hidden="true">
      <path d={ICONS[name]} />
    </svg>
  );
}

/**
 * A link inside the app: it changes the address and the screen without loading a page. With `onHere`,
 * a click while already at its address does that instead, since going nowhere would do nothing.
 * `onGo` runs first on a click it handles, as Reply's does to give its composer the cursor.
 */
export function Link(props: { href: string; class?: string; label?: string; current?: boolean; style?: Record<string, string | number>; onHere?: () => void; onGo?: () => void; children?: ComponentChildren }) {
  const go = (event: MouseEvent) => {
    if (event.metaKey || event.ctrlKey || event.shiftKey || event.button !== 0) return;
    event.preventDefault();
    props.onGo?.();
    if (props.onHere && props.href === state.path) props.onHere();
    else navigate(props.href);
  };
  return (
    <a href={props.href} class={props.class} style={props.style} aria-label={props.label} aria-current={props.current ? "page" : undefined} onClick={go}>
      {props.children}
    </a>
  );
}

/**
 * Someone's picture, or without one their generated picture (`pictureLook`), or for feedback a speech
 * bubble. `size` is 20 (faces behind a stack's replies), 24, 32, 40, 64 or 96.
 */
export function Avatar({ fid, username, src, size = 40 }: { fid?: number; username?: string; src?: string | null; size?: 20 | 24 | 32 | 40 | 64 | 96 }) {
  const cls = `av${size === 40 ? "" : ` s${size}`}`;
  if (fid === FEEDBACK_FID) return <span class={`${cls} symbol`} aria-hidden="true"><Icon name="lines" size={size === 64 ? 32 : size === 40 ? 20 : size === 20 ? 12 : 16} /></span>;
  const member = fid === undefined ? undefined : memberOf(fid);
  const picture = src === undefined ? member?.avatar : src;
  if (picture) return <img class={cls} src={picture} alt="" width={size} height={size} loading="lazy" />;
  const name = username || member?.username;
  if (!name && fid === undefined) return <span class={cls} aria-hidden="true">?</span>;
  // Without a size it's as wide as --avatar, 32.
  const look = pictureLook(name, fid ?? 0, size === 40 ? 32 : size);
  return <span class={`${cls} made`} style={look.style} aria-hidden="true">{look.letter}</span>;
}

/** A network's mark: its picture, or the first letter of its name. */
export function Mark({ name, icon }: { name: string; icon?: string | null; iconDark?: string | null }) {
  if (!icon) return <span class="mark" aria-hidden="true">{(name || "F").slice(0, 1).toUpperCase()}</span>;
  // The app is light whatever the computer's theme, so never the dark mode picture.
  return <img class="mark" src={icon} alt="" />;
}

/**
 * Words of a post, with its mentions in their own green, and its links as links. Built
 * from parts, never from markup. @feedback is never a mention, since no member can have the name, but
 * it's green like one so the words after it read the same way.
 */
function TextParts({ post, text }: { post: Post; text: string }) {
  const names = new Set(["@feedback", ...post.mentions.map((mention) => `@${mention.username.toLowerCase()}`)]);
  const parts = text.split(/(https?:\/\/[^\s]+|@[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?)/g);
  return (
    <>
      {parts.map((part) =>
        /^https?:\/\//.test(part) ? <a href={part} target="_blank" rel="noopener noreferrer">{part.replace(/^https?:\/\//, "")}</a>
        : names.has(part.toLowerCase()) ? <span class="mention">{part}</span>
        : part,
      )}
    </>
  );
}

/**
 * A post's text, with its mentions in their own green and its links as links.
 * A quoted post's link at its end is left out, since the card under it says it (`shownText`).
 */
export function PostText({ post }: { post: Post }) {
  return <p class="text"><TextParts post={post} text={shownText(post, location.host)} /></p>;
}
