import type { Stories, Story, StoryViews, PostLikers, ActivityPage, Member, MemberPostsPage, MyKey, NetworkInfo, Passkey, PasskeyMakeOptions, Post, PostPoll, PostVoters, ProfileChange, Session, Thread, ThreadsPage, UploadedImage } from "../../src/protocol/api.ts";
import { toHex } from "../../src/protocol/protobuf.ts";
import type { OwnOpening, SignInStart } from "./lib/account.ts";
import type { Linking, Opening } from "./lib/fatline.ts";
import { Api, ApiError, Offline } from "./lib/api.ts";
import { newKey, pqIdentity } from "./lib/keys.ts";
import type { Key } from "./lib/keys.ts";
import { conversationOf, newestActivity, seenAfterRead, xPostLink } from "./lib/feed.ts";
import { askLink, linkURL } from "./lib/link.ts";
import { Outbox, postReads, reactionReads } from "./lib/outbox.ts";
import { XCards } from "./lib/xcards.ts";
import { checkName } from "./lib/names.ts";
import type { NameCheck } from "./lib/names.ts";
import { due, returns, TICK_MS } from "./lib/pace.ts";
import type { Pending } from "./lib/outbox.ts";
import type { Picture } from "./lib/write.ts";
import { browserName, openSession } from "./lib/signin.ts";
import type { Identity } from "./lib/signin.ts";
import { editSaved, saveBookmark } from "./lib/saved.ts";
import type { BookmarkEdit } from "./lib/saved.ts";
import { browserStore, memoryStore } from "./lib/store.ts";
import type { Store } from "./lib/store.ts";

/** What an invite's link says before anyone signs in (GET /invites/{code}). */
export interface InvitePreview {
  code: string;
  name: string;
  icon: string | null;
  iconDark: string | null;
  invitedBy: string | null;
  ticket: string | null;
  /** Whether people join here with their Fatline passkey, from the landing page. */
  fatline: boolean;
  /** Whether a member from before may still have only this network's own passkey. */
  oldPasskeys: boolean;
}

/** Everything the screens show. One object, replaced on each change, so a screen is a function of it. */
export interface State {
  /** loading: reading what's kept. out: no keys here. ended: signed out from elsewhere. left: this person just left. in: reading the network. done: joined, or back in with a new passkey. welcomeback: let in by a welcome-back link, and asked to save a passkey. appsignin: /app-signin. */
  phase: "loading" | "out" | "pending" | "refused" | "ended" | "left" | "in" | "done" | "welcomeback" | "appsignin";
  path: string;
  fid: number;
  network: NetworkInfo | null;
  members: Member[];
  stories: Stories | null;
  story: string | null;
  storyError: string;
  feed: ThreadsPage | null;
  activity: ActivityPage | null;
  /** The post open beside the tab, and for a reply, its conversation's thread, for what it answers. */
  thread: { hash: string; data: Thread | null; gone: boolean; conversation: Thread | null } | null;
  keys: MyKey[] | null;
  invite: InvitePreview | null;
  /** An invite link's answer: still coming, read, dead (404), or why it couldn't be read. */
  inviteState: "loading" | "ready" | "dead" | "offline" | "busy" | "failed";
  /** For a dead invite: the server's code and message. */
  inviteDead: { code: string; message: string } | null;
  /** What the done page shows, after joining (joined) or saving a new passkey (welcomeback). */
  done: { kind: "joined" | "welcomeback"; username: string; name: string; invitedBy: string | null; retention: string; fatline?: "new" | "returning" } | null;
  /** Who is saving a new passkey, after a welcome-back link. */
  welcomeBackUser: { username: string; name: string } | null;
  /** For /app-signin: the app's passkey challenge, from the URL fragment. */
  appSignIn: { challenge: string } | null;
  /** Why the last sign-in ended on the sign-in screen, said there once. */
  signInProblem: string;
  /** Whether the passkey list in `passkeys` failed to be read again, so it may be old. */
  passkeysStale: boolean;
  offline: boolean;
  /** Unix seconds, moved along each minute so "4m" stays true. */
  now: number;
  /** The pictures open in the viewer, and which one. */
  viewer: { pictures: { src: string; width: number; height: number }[]; index: number; caption: { name: string; text: string } } | null;
  /** The poll whose voters are open in the modal, or null. */
  voters: { post: Post; poll: PostPoll } | null;
  /** What this browser signed and the network hasn't shown back yet: drawn at once, sent when it can be. */
  pending: Pending[];
  /** The sign-in screen's code: the link it holds and when it was made, in Unix seconds. */
  link: { url: string; made: number } | null;
  /** One line about the last thing that went wrong, or "Saved", shown for a few seconds. */
  notice: string;
  saved: string[];
  undoSave?: BookmarkEdit;
  /** When Activity was last looked at, in Unix seconds: what's newer is New. */
  seenAt: number;
  /** The network this person just left, by name, for the screen that says so. */
  left: string;
  /** The member's passkeys, once Settings has read them. */
  passkeys: Passkey[] | null;
  /** The network requires the Fatline passkey and this member has none: Set Up is all that shows (`SetUpRequired`). */
  setUp: boolean;
  /** Messages in chats not read yet, and a count that moves with every change to them, which draws them again. */
  chatUnread: number;
  chatMoves: number;
  /** The post whose Reply was just clicked: its pane's composer takes the cursor once it shows. */
  compose: string | null;
}

const seconds = () => Math.floor(Date.now() / 1000);

export let state: State = {
  stories: null, story: null, storyError: "", phase: "loading", path: location.pathname, fid: 0, network: null, members: [], feed: null, activity: null, thread: null, keys: null,
  invite: null, offline: false, now: seconds(), viewer: null, voters: null, pending: [], saved: [], notice: "", seenAt: seconds(), link: null, left: "",
  passkeys: null, inviteState: "ready", inviteDead: null, done: null, welcomeBackUser: null, appSignIn: null,
  signInProblem: "", passkeysStale: false, setUp: false, compose: null, chatUnread: 0, chatMoves: 0,
};

const listeners = new Set<() => void>();
export const subscribe = (listener: () => void) => (listeners.add(listener), () => void listeners.delete(listener));
export function set(patch: Partial<State>) {
  if (patch.notice !== undefined && !patch.undoSave) patch.undoSave = undefined;
  const loadSaves = patch.phase === "in" && (state.phase !== "in" || patch.fid !== undefined && patch.fid !== state.fid);
  state = { ...state, ...patch };
  if (state.phase !== "in" || loadSaves) {
    state.saved = [];
    state.undoSave = undefined;
    if (loadSaves) {
      const key = savedKey(), initial = state.saved;
      void store.get<string[]>(key).then(rows => {
        if (rows && key === savedKey() && initial === state.saved) set({ saved: rows });
      }).catch(() => set({ notice: "Couldn’t read saved posts." }));
    }
  }
  if (state.phase !== "in" || !state.network?.stories) {
    state.stories = null;
    state.story = null;
    state.storyError = "";
  }
  for (const listener of listeners) listener();
}

let store: Store;
try {
  store = browserStore();
} catch {
  store = memoryStore();
}
const api = new Api(store);
const outbox = new Outbox(store, api);
/** Cards for this member's own links to posts on X, from X's oEmbed, since a browser can't read the page (lib/xcards.ts). */
const xCards = new XCards(api);
let identity: Identity | undefined;

/** The feed as conversations (docs/NETWORK.md, Conversations in the feed): a post's run, and faces and a count for the replies behind. */
const FEED = "/feed?threads=2";
/** With the browsers signed in to this account lately, each a line among the rest. */
const ACTIVITY = "/activity?likes=1&quotes=1&browsers=1&joins=1&storyreplies=1";

export const memberOf = (fid: number) => state.members.find((member) => member.fid === fid);
/**
 * FID 0, which no account can have: the network's own `feedback`, which likes a post saved as feedback
 * and replies once its fix is out. It's no member, so it has no card, and nothing of it is signed.
 */
export const FEEDBACK_FID = 0;
/** A member's username, `feedback`, or what to call someone who isn't one any more. */
export const nameOf = (fid: number) => (fid === FEEDBACK_FID ? "feedback" : (memberOf(fid)?.username ?? "someone"));
export const ownKey = () => (identity ? toHex(identity.network.publicKey) : "");

/**
 * What an address shows. The middle column is the tab: Home, Activity (`/activity`), Members, or
 * Settings. The right one is what's open in it: a post (`/p/<hash>` from Home, `/activity/p/<hash>`
 * from Activity), a member (`/members/<fid>`), or from Settings your profile, Browsers, or the question
 * before signing out or leaving.
 * An invite's link is `/i/<code>`. A welcome-back link's page sends its code to `/welcome-back#<code>`.
 */
export const route = (path: string) => ({
  post: /^\/(?:(?:activity|saved|search)\/)?p\/(0x[0-9a-fA-F]{40})$/.exec(path)?.[1]?.toLowerCase() ?? null,
  // Any code, even one a chat app mangled, so its page can say the invite doesn't work.
  invite: /^\/i\/([^/]{1,200})$/.exec(path)?.[1] ?? null,
  member: Number(/^\/members\/(\d{1,16})$/.exec(path)?.[1] ?? 0) || null,
  main: path.startsWith("/saved") ? "saved" as const : path.startsWith("/search") ? "search" as const : path.startsWith("/activity") ? ("activity" as const) : path.startsWith("/members") ? ("members" as const) : path.startsWith("/settings") ? ("settings" as const) : path.startsWith("/chats") ? ("chats" as const) : ("home" as const),
  chat: /^\/chats\/(0x[0-9a-fA-F]{64})$/.exec(path)?.[1]?.toLowerCase() ?? null,
  browsers: path === "/settings/browsers",
  passkeys: path === "/settings/passkeys",
  profile: path === "/settings/profile",
  signOut: path === "/settings/sign-out",
  leave: path === "/settings/leave",
  back: path === "/welcome-back",
  appSignIn: path === "/app-signin",
});

/** A post opened beside the tab it's in, so Activity stays Activity. */
export const postHref = (hash: string) => `${["activity", "saved", "search"].includes(route(state.path).main) ? tabHref() : ""}/p/${hash}`;

/** Where closing what's open on the right goes: back to the tab alone. */
export const tabHref = () => ({ home: "/", saved: "/saved", search: "/search", activity: "/activity", members: "/members", settings: "/settings", chats: "/chats" })[route(state.path).main];

export function navigate(path: string) {
  if (path !== state.path) history.pushState(null, "", path);
  moved(path);
}

/**
 * Leaving Activity means it's been looked at: what was New there is Earlier next time, and the count goes.
 */
function moved(path: string) {
  const leaving = route(state.path).main === "activity" && route(path).main !== "activity";
  // Reply's cursor waits for its own post's pane, and goes with anywhere else.
  set({ path, story: null, ...(state.compose && route(path).post !== state.compose.toLowerCase() ? { compose: null } : {}) });
  if (leaving && state.phase === "in") looked();
  if (route(path).main === "activity" && state.phase === "in") void noteActivitySeen();
  void opened();
}

/** Reads what the address needs beyond the three columns: a post's replies, or the member's keys. */
async function opened() {
  const { post, browsers, passkeys, signOut } = route(state.path);
  if (state.phase !== "in") return;
  if (post) await openThread(post);
  else if (state.thread) set({ thread: null });
  // With the passkeys too, so signing this browser out can ask first when it's the only way in.
  if (browsers) await Promise.all([guarded(async () => set({ keys: (await reading<{ keys: MyKey[] }>("/me/keys")).keys })), readPasskeys()]);
  if (passkeys) {
    void readyNewPasskey();
    await readPasskeys();
  }
  // Signing out asks first when this browser is the only way in, which needs the passkeys.
  if (signOut && changesPasskeys()) await readPasskeys();
}

/** Changes the open post's pane, if `hash` is still what's open. */
function setThread(hash: string, patch: Partial<NonNullable<State["thread"]>>) {
  if (state.thread?.hash === hash) set({ thread: { ...state.thread, ...patch } });
}

async function openThread(hash: string) {
  const opening = state.thread?.hash !== hash;
  if (opening) {
    // The post is already on screen, in the feed, Activity or the pane, so the pane opens with it in the
    // same turn as the click, and a reply with what it answers when that's on screen too. Its replies
    // follow: what this computer kept, then what the network says.
    const shown = onScreen().find((post) => post.hash === hash);
    set({ thread: { hash, data: shown ? { post: shown, replies: [] } : null, gone: false, conversation: shown ? seenConversation(shown) : null } });
    const kept = await api.kept<Thread>(`/posts/${hash}`);
    if (kept) setThread(hash, { data: kept });
  }
  // A reply shows what it answers above it, from its conversation's thread, read beside its own.
  const known = conversationOf(state.thread?.data?.post);
  await Promise.all([
    guarded(async () => {
      try {
        setThread(hash, { data: await reading<Thread>(`/posts/${hash}`) });
      } catch (error) {
        if (!(error instanceof ApiError) || error.status !== 404) throw error;
        setThread(hash, { data: null, gone: true });
      }
    }),
    known ? readConversation(hash, known, opening) : null,
  ]);
  const top = state.thread?.hash === hash ? conversationOf(state.thread.data?.post) : null;
  if (top && top !== known) await readConversation(hash, top, opening);
}

/**
 * The thread of `top`, a reply's conversation, for the pane open on `hash`: on opening, what this
 * computer kept, when it has what the reply answers and the screen didn't; then the network's.
 */
async function readConversation(hash: string, top: string, opening: boolean) {
  if (opening) {
    const kept = await api.kept<Thread>(`/posts/${top}`);
    const post = state.thread?.hash === hash ? state.thread.data?.post : undefined;
    if (kept && post && !answers(state.thread?.conversation, post) && answers(kept, post)) setThread(hash, { conversation: kept });
  }
  // The reply still shows if its conversation's post can't be read: only what it answers is missing.
  await guarded(async () => {
    try {
      setThread(hash, { conversation: await reading<Thread>(`/posts/${top}`) });
    } catch (error) {
      if (!(error instanceof ApiError) || error.status !== 404) throw error;
    }
  });
}

/** Whether `conversation` has the post `post` answers, so what's above it draws whole, not a row at a time. */
const answers = (conversation: Thread | null | undefined, post: Post) =>
  !!conversation && (conversation.post.hash === post.parent || conversation.replies.some((reply) => reply.hash === post.parent));

/** Every post this browser has on screen, once each: in the feed, in Activity, in the pane, and what Activity's replies answer. */
function onScreen(): Post[] {
  const posts = [
    ...(state.feed?.items.flatMap((item) => [item.post, ...(item.run ?? []), ...item.replies]) ?? []),
    ...(state.activity?.items.map((item) => item.post) ?? []),
    ...(state.thread?.data ? [state.thread.data.post, ...state.thread.data.replies] : []),
    ...(state.thread?.conversation ? [state.thread.conversation.post, ...state.thread.conversation.replies] : []),
    // Last, since Activity sends these with only their pictures, so a whole copy wins.
    ...(state.activity?.items.flatMap((item) => (item.parent ? [item.parent] : [])) ?? []),
  ];
  const seen = new Set<string>();
  return posts.filter((post) => !seen.has(post.hash) && seen.add(post.hash));
}

/** A reply's conversation as far as it's on screen, when that has what the reply answers: drawn before its thread is read. */
function seenConversation(post: Post): Thread | null {
  const top = conversationOf(post);
  if (!top) return null;
  const posts = onScreen();
  const root = posts.find((each) => each.hash === top);
  const conversation = root ? { post: root, replies: posts.filter((each) => conversationOf(each) === top) } : null;
  return answers(conversation, post) ? conversation : null;
}

/** A read, which also says whether the network answered: the kept answer, with no connection, shows "Offline". */
async function reading<T>(path: string): Promise<T> {
  const { data, live } = await api.read<T>(path);
  if (state.offline === live) set({ offline: !live });
  return data;
}

/**
 * Runs a read. A session that ended is opened again with this browser's key, once, and the read tried
 * again; a key the network no longer takes ends here, on the signed-out screen. Offline is only noted.
 */
async function guarded(work: () => Promise<void>, again = true): Promise<void> {
  try {
    await work();
  } catch (error) {
    if (error instanceof Offline) return set({ offline: true });
    if (error instanceof ApiError && error.status === 401 && identity && again) {
      const standing = await reopen();
      if (standing === "approved") return guarded(work, false);
      if (standing === "unreachable") return set({ offline: true });
      if (typeof standing === "object") return pqRefused(standing.pqRequired);
      return standing === "pending" ? set({ phase: "pending" }) : ended();
    }
    // Only the network's own refusal ends the keys. Any other 403, such as a page put in front of the
    // network, leaves them, since ending them means signing in from scratch.
    if (error instanceof ApiError && error.status === 403 && error.code === "refused") return ended();
    console.error(error);
  }
}

/**
 * Signs in again with this browser's key. A network that no longer knows the key has signed it out,
 * the same as one that refuses it. Anything else that goes wrong (no connection, a clock that's off)
 * leaves the keys alone, since ending them means scanning a code again.
 */
async function reopen(): Promise<"approved" | "pending" | "refused" | "unreachable" | { pqRequired: string }> {
  try {
    return await openSession(api, store, identity!);
  } catch (error) {
    if (error instanceof ApiError && error.status === 403 && error.code === "pq-required") return { pqRequired: error.message };
    return error instanceof ApiError && error.status === 401 && /know that key/.test(error.message) ? "refused" : "unreachable";
  }
}

/** The network now requires ML-DSA and this browser's session ended before it moved: forget and show its words. */
async function pqRefused(message: string) {
  await forget();
  set({ phase: "out", network: null, members: [], feed: null, activity: null, thread: null, keys: null, passkeys: null, signInProblem: message });
}

/** The service worker keeps each picture it has shown, by its ID (sw.ts). They go when the keys do. */
async function forgetPictures() {
  if (typeof caches === "undefined") return;
  for (const name of await caches.keys().catch(() => [] as string[])) {
    if (name.startsWith("fatline-pictures-")) await caches.delete(name).catch(() => false);
  }
}

/** Forgets this browser's keys and everything it kept: what's stored, and the pictures. */
async function forget() {
  // Another tab may have signed in again since this one loaded. Those keys aren't this tab's to
  // clear, so it starts over and finds them.
  const kept = await store.get<Identity>("identity").catch(() => undefined);
  if (kept && identity && toHex(kept.network.publicKey) !== ownKey()) return void location.reload();
  api.forget();
  await store.clear();
  await forgetPictures();
  identity = undefined;
  chats = undefined;
  set({ chatUnread: 0 });
  toLink = undefined;
  setUpLater = 0;
  pqMovedKey = "";
  document.title = "Fatline";
  set({ pending: [], setUp: false });
}

/**
 * The network stopped taking this browser's key: what was kept goes, and the screen says so. A browser
 * with a device key of its own first tries a new network key with it, since only the network key may
 * have been ended (it was past the most a member keeps). It forgets only when the network itself says
 * the device is done.
 */
async function ended() {
  if (identity?.device) {
    const recovered = await recovering();
    if (recovered === "rejoined") return;
    if (recovered === "unreachable") return set({ offline: true });
  }
  await forget();
  set({ phase: "ended", network: null, members: [], feed: null, activity: null, thread: null, keys: null, passkeys: null });
}

/** A new network key for this browser's device key (entry.ts, `recover`). On "rejoined" the app reads again. */
function recovering(): Promise<"rejoined" | "refused" | "unreachable"> {
  // One at a time: the columns' reads fail side by side, and each would otherwise join and sign in again.
  recovery ??= recoverOnce().finally(() => (recovery = undefined));
  return recovery;
}
let recovery: Promise<"rejoined" | "refused" | "unreachable"> | undefined;

async function recoverOnce(): Promise<"rejoined" | "refused" | "unreachable"> {
  if (!identity) return "refused";
  try {
    const lib = await joining();
    const recovered = await lib.recover(door(), identity);
    if (recovered.result !== "rejoined") return recovered.result;
    identity = recovered.identity;
    if (state.phase !== "in") set({ phase: "in", fid: identity.fid });
    void refresh();
    return "rejoined";
  } catch {
    return "unreachable";
  }
}

const readFeed = () => guarded(async () => set({ feed: await reading<ThreadsPage>(FEED) }));
const readActivity = () => guarded(async () => tookActivity(await reading<ActivityPage>(ACTIVITY)));

/** Asks the network for everything the three columns show, side by side. Each answer lands as it comes. */
export async function refresh() {
  if (state.phase !== "in") return;
  // A reload can interrupt delivery between the send and its confirmation.
  const interrupted = delivering ? [] : state.pending.filter(item => item.sent);
  await Promise.all([
    guarded(async () => {
      const network = await reading<NetworkInfo>("/network");
      set({ network, fid: network.you.fid });
      document.title = network.name;
      if (network.stories) void readStories();
      if (!state.offline) await askSetUp(network);
    }),
    guarded(async () => set({ members: (await reading<{ members: Member[] }>("/members")).members })),
    readFeed(),
    readActivity(),
  ]);
  await opened();
  if (interrupted.length && !state.offline) set({ pending: await outbox.settle(interrupted) });
  void noteSeen();
  void noteActivitySeen();
  if (!state.offline) maybeMovePq();
  void fillXCards();
  // Back online with something waiting: it goes now.
  if (!state.offline && state.pending.some((each) => !each.sent)) void deliver();
}

/** When someone whose Set Up failed went on without it, in Unix seconds: they're asked again a day later. */
const SET_UP_LATER = "setUpLater";
let setUpLater = 0;

/** Shows Set Up, or takes it away once it's done on another device. Never over something they're writing, or that's still to send. */
async function askSetUp(network: NetworkInfo) {
  if (!network.setUpRequired || !identity?.device) return void (state.setUp && set({ setUp: false }));
  if (state.setUp || state.pending.length || [...document.querySelectorAll("textarea")].some((each) => each.value.trim())) return;
  setUpLater ||= (await store.get<number>(SET_UP_LATER).catch(() => undefined)) ?? 0;
  if (seconds() - setUpLater < 24 * 60 * 60) return;
  readyToJoin();
  set({ setUp: true });
}

/** Set Up on a network that requires it: makes the Fatline passkey (`make`) or uses theirs, then on into the network. Answers what went wrong, or null. */
export async function setUpFatline(make: boolean): Promise<FatlineTrouble> {
  const trouble = await linkFatline(make);
  if (trouble) return trouble;
  set({ setUp: false, notice: "You’re set up" });
  void refresh();
  return null;
}

/** On without it for a day, after a try that failed. */
export async function skipSetUp() {
  setUpLater = seconds();
  await store.set(SET_UP_LATER, setUpLater).catch(() => undefined);
  set({ setUp: false });
}

/**
 * Sends a card for each of this member's own posts on screen with a link to a post on X and none yet,
 * then reads again to show it. A post just sent from here goes at once (it's still among `pending`
 * until that read); one from an app waits for that app's own card first.
 */
async function fillXCards() {
  if (state.offline || !state.fid) return;
  const ours = new Set(state.pending.filter((each) => each.kind === "post").map((each) => each.id));
  if (await xCards.fill(onScreen(), state.fid, ours).catch(() => false)) await refresh();
}

/** Once per launch per network key, one move at a time: attaches ML-DSA keys via POST /me/pq. */
let pqMovedKey = "";
let pqMoving: Promise<void> | undefined;

function maybeMovePq() {
  const me = identity;
  if (!me || !api.token || state.offline) return;
  if (me.network.pqOn && (!me.device || me.device.pqOn)) return;
  const keyHex = toHex(me.network.publicKey);
  if (pqMovedKey === keyHex || pqMoving) return;
  pqMovedKey = keyHex;
  pqMoving = (async () => {
    try {
      const lib = await joining();
      await lib.movePq(api, store, me);
    } catch (error) {
      console.error(error);
    } finally {
      pqMoving = undefined;
    }
  })();
}

/**
 * Tells the network the newest post this member has had on screen, so their other devices' summaries
 * leave it out (docs/NETWORK.md, Notifications). Only when it moved, and only while the tab shows.
 */
async function noteSeen() {
  if (state.offline || document.visibilityState !== "visible" || !state.feed) return;
  const newest = Math.max(0, ...state.feed.items.flatMap((item) => [item.post, ...(item.run ?? []), ...item.replies].map((each) => each.time)));
  if (newest <= ((await store.get<number>("toldSeen")) ?? 0)) return;
  await store.set("toldSeen", newest);
  await api.request("PUT", "/me/seen", { time: newest }).catch(() => undefined);
}

/**
 * Whether the reader may not have looked at Activity since the last read of it: true when the app opens,
 * when its tab shows again, and when it's used after five idle minutes. What clears it: the next read of
 * Activity (`tookActivity`).
 */
let away = true;

/**
 * Activity as read, and how far the network says it was read on any device: what came up to that isn't
 * New here either. Not while Activity is being read here, so nothing moves under the reader; leaving it
 * reads it anyway. A tab opened on Activity, or come back to on it, isn't being read yet (`seenAfterRead`).
 */
function tookActivity(activity: ActivityPage) {
  set({ activity });
  const seenAt = seenAfterRead(state.seenAt, activity.seen, route(state.path).main === "activity" && !away);
  away = false;
  if (seenAt === state.seenAt) return;
  void store.set("seenAt", seenAt).catch(() => undefined);
  set({ seenAt });
}

/**
 * Tells the network the newest of Activity this member has had on screen, so their other devices count
 * it read and take its replies and mentions out of Notification Center (docs/NETWORK.md, Notifications).
 * Only when it moved, and only while Activity shows.
 */
async function noteActivitySeen() {
  if (state.offline || document.visibilityState !== "visible" || !state.activity || route(state.path).main !== "activity") return;
  const newest = newestActivity(state.activity);
  if (newest <= Math.max((await store.get<number>("toldActivity")) ?? 0, state.activity.seen ?? 0)) return;
  await store.set("toldActivity", newest);
  await api.request("PUT", "/me/seen", { activity: newest }).catch(() => undefined);
}

/** Signs something, draws it at once, keeps it until the network has it, and tries to send it now. */
async function write(make: (lib: typeof import("./lib/write.ts"), me: Identity) => Promise<Pending>): Promise<boolean> {
  if (!identity) return false;
  try {
    const pending = await make(await import("./lib/write.ts"), identity);
    set({ pending: await outbox.add(pending) });
  } catch (error) {
    set({ notice: error instanceof Error ? error.message : "That couldn't be signed." });
    return false;
  }
  void deliver();
  return true;
}

/** After the signed-in page draws, load signing while this build is still available.
 * An open tab may survive several deploys before the member writes anything. */
export const readyToWrite = () => void import("./lib/write.ts").catch(() => undefined);

// A write during a send or its read-back asks for another pass. Two callers joining the
// same flush must not start duplicate reads, or settle each other's later sends.
let delivering = false;
let deliverAgain = false;
async function deliver() {
  if (delivering) {
    deliverAgain = true;
    return;
  }
  delivering = true;
  try {
    do {
      deliverAgain = false;
      await guarded(sendAndRefresh);
    } while (deliverAgain && state.phase === "in" && !state.offline);
  } finally {
    delivering = false;
  }
}

async function sendAndRefresh() {
  const flushed = await outbox.flush();
  if (flushed.offline) set({ offline: true });
  if (!flushed.changed) return;
  const listed = await outbox.list();
  set({ pending: listed, ...(flushed.refused.length ? { notice: flushed.refused[0]! } : {}) });
  const sent = listed.filter(item => item.sent);
  if (!sent.length || state.phase !== "in") return;
  const reads = reactionReads(sent, state.feed, state.activity, state.thread);
  if (reads) await refreshCopies(reads);
  else await refresh();
  if (state.offline || state.phase !== "in") return;
  set({ pending: await outbox.settle(sent) });
  void watchServerPreviews(new Set(sent.filter(item => item.kind === "post").map(item => item.id)));
}

async function refreshCopies(reads: ReturnType<typeof postReads>) {
  await Promise.all([reads.feed && readFeed(), reads.activity && readActivity(), reads.thread && opened()]);
}

/**
 * After a web post with a non-X link lands, the server fetches its Open Graph card in the background
 * (`Fatline-Previews: server`). Check back briefly so the card appears without waiting for the next poll.
 */
async function watchServerPreviews(hashes: ReadonlySet<string>) {
  if (!hashes.size) return;
  const me = identity;
  const waiting = () => onScreen().filter(post =>
    hashes.has(post.hash) && post.embeds.some(embed => embed.type === "link" && embed.post === undefined && !embed.preview && !xPostLink(embed.url)));
  if (!waiting().length) return;
  for (const delay of [1500, 3000]) {
    await new Promise(resolve => setTimeout(resolve, delay));
    if (me !== identity || state.phase !== "in" || state.offline) return;
    const pending = waiting();
    if (!pending.length) return;
    await refreshCopies(postReads(new Set(pending.map(post => post.hash)), state.feed, state.activity, state.thread));
  }
}

/** A post, a poll when `poll` is given, or a reply when `parent` is given. */
export const post = (text: string, pictures: Picture[], parent?: Post, poll?: string[]) =>
  write((lib, me) => lib.composePost(me.fid, me.network, { text, pictures, parent, poll }, state.members));

/** Opens a post's pane with its composer taking the cursor, answering that post: a reply's own, for Reply on a reply. */
export const replyTo = (to: Post) => set({ compose: to.hash });

/** Likes a post, or takes the like back. */
export const toggleLike = (post: Post) => write((lib, me) => lib.composeLike(me.fid, me.network, post, !post.liked));

const savedKey = () => `saved:${state.fid}:${ownKey()}`;

export function bookmark(hash?: string) {
  const old = state.saved;
  const edit = hash ? { hash, add: !old.includes(hash) } : state.undoSave;
  if (!edit || state.phase !== "in") return;
  const key = savedKey();
  const { saved } = editSaved(old, edit);
  const notice = !hash ? "" : edit.add ? "Saved privately" : "Removed from Saved";
  set({ saved, notice });
  void saveBookmark(store, key, edit).then(result => {
    if (key !== savedKey() || state.saved !== saved) return;
    // Keep the optimistic list when it was right, so Saved needn't load its posts twice.
    const changed = saved.length !== result.saved.length || saved.some((h, i) => h !== result.saved[i]);
    const undoSave = hash && state.notice === notice ? result.undo : undefined;
    if (changed || undoSave) set({ saved: changed ? result.saved : saved, undoSave });
  }).catch(() => {
    if (key === savedKey() && state.saved === saved) set({ saved: old, notice: "Couldn’t save this change." });
  });
}

export async function searchPosts(filters: { q: string; author?: number; media: boolean; hashes?: string[]; cursor?: string }) {
  let page: { posts: Post[]; next: string | null } | undefined;
  const key = ownKey();
  await guarded(async () => {
    if (key === ownKey()) page = (await api.request<NonNullable<typeof page>>("POST", "/search", filters)).data;
  });
  if (!page || key !== ownKey()) throw new Error("Couldn’t load posts.");
  return page;
}

export async function likers(hash: string, cursor?: string) {
  const query = cursor ? `?cursor=${encodeURIComponent(cursor)}` : "";
  return (await api.request<PostLikers>("GET", `/posts/${hash}/likes${query}`)).data;
}

/** Votes in a poll, or moves the vote to another option. Tapping your own option does nothing. */
export const vote = (target: Post, option: number) => {
  if (!target.poll || target.poll.voted === option) return Promise.resolve(false);
  return write((lib, me) => lib.composeVote(me.fid, me.network, target, option));
};

/** Opens the who-voted modal for a poll. */
export const openVoters = (target: Post, poll: PostPoll) => set({ voters: { post: target, poll } });
export const closeVoters = () => set({ voters: null });

/** Asks the network to re-read Open Graph previews for one of this member's own posts and refreshes the view. */
export async function refreshPostPreviews(target: Post): Promise<boolean> {
  let updated = false;
  await guarded(async () => {
    const answer = await api.request<{ updated: boolean }>("POST", `/posts/${target.hash}/previews/fetch`);
    updated = Boolean(answer.data.updated);
    if (updated) await refresh();
    else set({ notice: "No preview found for that link." });
  });
  return updated;
}

/** Reads who voted in a poll (GET /posts/{hash}/votes), paging up to 10 pages, never cached. */
export async function readVoters(hash: string): Promise<PostVoters["voters"]> {
  const all: PostVoters["voters"] = [];
  let cursor: string | null = null;
  for (let page = 0; page < 10; page++) {
    const query: string = cursor ? `?cursor=${encodeURIComponent(cursor)}` : "";
    const answer: { data: PostVoters } = await api.request<PostVoters>("GET", `/posts/${hash}/votes${query}`);
    all.push(...answer.data.voters);
    if (!answer.data.next) break;
    cursor = answer.data.next;
  }
  return all;
}

/** Deletes one of this member's own posts. */
export const remove = (mine: Post) => write((lib, me) => lib.composeRemoval(me.fid, me.network, mine));

/** Whether a post is one of this browser's that hasn't reached the network yet. */
export const waiting = (hash: string) => state.pending.some((each) => each.id === hash && !each.sent);

/** Sends a picture to this network. Needs a connection: a picture isn't kept to send later. */
async function sendPicture(file: File): Promise<UploadedImage> {
  if (!["image/jpeg", "image/png", "image/gif"].includes(file.type)) throw new Error("Use a JPEG, PNG, or GIF.");
  if (file.size > 10 * 1024 * 1024) throw new Error("That picture is over 10 MB.");
  try {
    return (await api.request<UploadedImage>("POST", "/media", file, { "content-type": file.type })).data;
  } catch (error) {
    throw error instanceof Offline ? new Error("Pictures need a connection. Try again when you're back online.") : error;
  }
}

/** Uploads a picture to this network, for a post being written. */
export async function upload(file: File): Promise<Picture> {
  const data = await sendPicture(file);
  return { url: data.url, width: data.width, height: data.height, preview: URL.createObjectURL(file) };
}

/** A picture that moves is sent whole to everyone who sees it, so the network takes 1 MB at most (MAX_AVATAR_GIF_BYTES). */
const MAX_MOVING_PICTURE = 1024 * 1024;

/** Changes this member's profile here, and draws the network's answer everywhere they show. Needs a connection. */
async function changeProfile(change: ProfileChange) {
  try {
    const { data: you } = await api.request<Member>("PATCH", "/me", change);
    set({
      ...(state.network ? { network: { ...state.network, you } } : {}),
      members: state.members.map((member) => (member.fid === you.fid ? { ...you, muted: member.muted } : member)),
    });
  } catch (error) {
    throw error instanceof Offline ? new Error("Your profile needs a connection. Try again when you're back online.") : error;
  }
  // Their picture is beside every post of theirs, and what's kept on this computer should say the same.
  void refresh();
}

/** Keeps a new name and bio. Throws with the network's reason when it refuses. */
export const saveProfile = (displayName: string, bio: string) => changeProfile({ displayName, bio });

/** A new picture, at once. Throws with the reason when it can't be used. */
export async function setPicture(file: File) {
  if (file.type === "image/gif" && file.size > MAX_MOVING_PICTURE) throw new Error("A GIF for your picture can be at most 1 MB. Choose a smaller one, or a picture that doesn't move.");
  await changeProfile({ avatar: (await sendPicture(file)).id });
}

/** Mutes someone, or takes it back, then reads again, since their posts leave or return everywhere. */
export async function mute(fid: number, on: boolean) {
  const me = identity;
  try {
    await api.request(on ? "PUT" : "DELETE", `/mutes/${fid}`);
    if (identity !== me) return false;
    set({ members: state.members.map(m => m.fid === fid ? { ...m, muted: on } : m) });
    await refresh();
    return true;
  } catch (error) {
    set({ notice: error instanceof Error ? error.message : "That didn't go through." });
    return false;
  }
}

/** Profile pages stay out of the saved reads. Use the same session recovery as the feed. */
export async function memberPage(fid: number, kind: "posts" | "replies", cursor: string | null) {
  const me = identity;
  let page: MemberPostsPage | undefined;
  let failure: unknown;
  await guarded(async () => {
    if (identity !== me || route(state.path).member !== fid) return;
    try {
      const query = new URLSearchParams({ kind });
      if (cursor) query.set("cursor", cursor);
      page = (await api.request<MemberPostsPage>("GET", `/members/${fid}/posts?${query}`)).data;
    } catch (error) {
      if (error instanceof ApiError && error.status === 404 && error.code !== "no-member") {
        const network = await reading<NetworkInfo>("/network");
        if (identity === me) set({ network });
      }
      if (error instanceof ApiError && (error.status === 401 || error.status === 403)) throw error;
      failure = error;
    }
  });
  if (identity !== me || !page) throw failure ?? (state.offline ? new Offline() : new Error());
  return page;
}

/** A draft, kept on this computer as it's typed: the feed's, or a reply's by the post it answers. */
export const loadDraft = (key: string) => store.get<string>(`draft:${key}`).then((text) => text ?? "", () => "");
export const saveDraft = (key: string, text: string) => void (text ? store.set(`draft:${key}`, text) : store.delete(`draft:${key}`)).catch(() => undefined);

/** Activity has been looked at up to now: what arrives after this is New. */
function looked() {
  const now = seconds();
  void store.set("seenAt", now).catch(() => undefined);
  set({ seenAt: now });
}

/** Starts the app: what this computer kept goes on screen before the network is asked anything. */
export async function boot() {
  addEventListener("popstate", () => moved(location.pathname));
  addEventListener("online", () => void refresh());
  // Hiding the tab while Activity shows counts as having looked at it, as leaving Activity does.
  // Each minute while the tab shows and the app was used in the last five; left alone, every five
  // (lib/pace.ts). Showing the tab, or the first key, click or scroll after that, checks at once.
  let usedAt = Date.now();
  let checkedAt = 0;
  const check = () => {
    checkedAt = Date.now();
    set({ now: seconds() });
    void refresh();
  };
  const used = () => {
    const back = returns(Date.now(), usedAt);
    usedAt = Date.now();
    if (back && document.visibilityState === "visible") (away = true), check();
  };
  for (const type of ["pointerdown", "pointermove", "keydown", "wheel", "scroll"]) addEventListener(type, used, { capture: true, passive: true });
  document.addEventListener("visibilitychange", () => {
    if (document.visibilityState === "visible") return (usedAt = Date.now()), (away = true), check();
    if (state.phase !== "in") return;
    if (route(state.path).main === "activity") looked();
  });
  setInterval(() => {
    if (document.visibilityState !== "visible") return;
    // The ages on screen still move each minute.
    if (due(Date.now(), usedAt, checkedAt)) check();
    else set({ now: seconds() });
  }, TICK_MS);

  // App-initiated passkey sign-in for self-hosted networks (ASWebAuthenticationSession).
  if (route(state.path).appSignIn) {
    const challenge = new URLSearchParams(location.hash.slice(1)).get("challenge");
    history.replaceState(null, "", "/app-signin");
    set({ phase: "appsignin", appSignIn: challenge ? { challenge } : null });
    return;
  }

  identity = await store.get<Identity>("identity").catch(() => undefined);
  let session = await store.get<Session>("session").catch(() => undefined);
  const invite = route(state.path).invite;
  // A welcome-back link: lets this browser in and asks it to save a new passkey.
  if (route(state.path).back) {
    const code = takeBackCode();
    if (code) {
      await welcomeBack(code);
      return;
    }
  }
  if (!identity) {
    // Drawn at once: the invite's answer changes it as it arrives.
    if (invite) void previewInvite(invite);
    set({ phase: "out" });
    return;
  }
  if (!session) return void (await resume());
  api.token = session.token;
  // A browser that came in via welcome-back and hasn't saved a passkey yet is still asked to across reloads.
  if (identity.device && (await store.get<boolean>("needsPasskey").catch(() => false))) {
    const [net, keys] = await Promise.all([
      networkNow(),
      api.request<{ passkeys: Passkey[] }>("GET", "/passkeys").then((r) => r.data.passkeys).catch(() => null),
    ]);
    if (net && (net.fatlineAccount ? net.you.fatlineLinked : keys && keys.length > 0)) {
      await store.delete("needsPasskey").catch(() => undefined);
      await keepToLink(undefined);
    } else {
      set({
        phase: "welcomeback", fid: identity.fid, network: net,
        welcomeBackUser: { username: net?.you.username ?? "", name: net?.name ?? location.host },
      });
      void readyNewPasskey();
      return;
    }
  }
  // Joined in this browser: visiting an invite link shows the done page rather than the join form.
  if (invite && identity.device) {
    const net = (await networkNow())
      ?? (await api.kept<NetworkInfo>("/network"));
    if (net) {
      set({
        phase: "done", fid: identity.fid, network: net,
        done: { kind: "joined", username: net.you.username, name: net.name, invitedBy: null, retention: net.retention },
      });
      return;
    }
  }
  const [network, members, feed, activity] = await Promise.all([
    api.kept<NetworkInfo>("/network"), api.kept<{ members: Member[] }>("/members"), api.kept<ThreadsPage>(FEED), api.kept<ActivityPage>(ACTIVITY),
  ]);
  const seenAt = (await store.get<number>("seenAt").catch(() => undefined)) ?? seconds();
  if (network) document.title = network.name;
  set({
    phase: "in", fid: identity.fid, network: network ?? null, members: members?.members ?? [], feed: feed ?? null, activity: activity ?? null,
    pending: await outbox.list().catch(() => []), seenAt,
  });
  if (invite) navigate("/");
  await refresh();
}

/** A welcome-back code: 43 base64url characters (welcomeback.ts). */
const BACK_CODE = /^[A-Za-z0-9_-]{43}$/;

/**
 * The code a welcome-back link's page sent here, after the # (links.ts, backPage), taken off the address
 * at once, so it's in no history and no address a page is reloaded from. "" when it isn't a code.
 */
function takeBackCode(): string {
  const code = location.hash.slice(1);
  history.replaceState(null, "", "/welcome-back");
  set({ path: "/welcome-back" });
  return BACK_CODE.test(code) ? code : "";
}

/**
 * A welcome-back link opened here: signs this browser in with a new device key, then shows the Save a Passkey
 * screen so the member makes a new passkey at once.
 */
async function welcomeBack(code: string): Promise<void> {
  if (identity) {
    if (await stillIn()) {
      set({ notice: "You're already signed in here, so the link wasn't used." });
      void enterApp();
      return;
    }
    await forget();
  }
  try {
    const lib = await joining();
    const device = await newKey();
    const account = await lib.openWelcomeBack(api, location.host, code, device);
    const { identity: joined, status } = await lib.joinWithDevice(api, location.host, account.fid, device, { name: browserName(navigator.userAgent) });
    if (!(await letIn(joined, status))) return;
    await store.set("needsPasskey", true).catch(() => undefined);
    const net = await networkNow();
    // Their Fatline passkey still opens this network, so there's nothing to save.
    if (net?.fatlineAccount && net.you.fatlineLinked) {
      set({ fid: joined.fid, network: net });
      await welcomedBack(account.username);
      return;
    }
    set({
      phase: "welcomeback", fid: joined.fid, network: net,
      welcomeBackUser: { username: account.username, name: net?.name ?? location.host },
    });
    void readyNewPasskey();
  } catch (error) {
    history.replaceState(null, "", "/");
    set({ phase: "out", path: "/", signInProblem: plainWords(error) });
  }
}

/**
 * Whether the keys kept here still sign in. Only the network's own word that they're done says no; a
 * key of the browser's own first tries a new network key, as `ended` does. Offline, or anything else, counts as in.
 */
async function stillIn(): Promise<boolean> {
  const standing = await reopen();
  if (standing !== "refused" && typeof standing !== "object") return true;
  if (!identity?.device) return false;
  try {
    const recovered = await (await joining()).recover(door(), identity);
    if (recovered.result === "rejoined") identity = recovered.identity;
    return recovered.result !== "refused";
  } catch {
    return true;
  }
}

/** A browser with keys and no session: waiting for the admin, or back after its session was cleared. */
async function resume() {
  if (!identity) return;
  const standing = await reopen();
  if (standing === "approved") {
    set({ phase: "in", fid: identity.fid, offline: false });
    if (route(state.path).invite) navigate("/");
    return void (await refresh());
  }
  if (standing === "pending") return set({ phase: "pending", offline: false });
  if (standing === "unreachable") return set({ phase: "pending", offline: true });
  if (typeof standing === "object") return pqRefused(standing.pqRequired);
  // A key of its own may still get in with a new network key: it's forgotten only when the network says so.
  if (identity.device) {
    const recovered = await recovering();
    if (recovered === "rejoined") return;
    if (recovered === "unreachable") return set({ phase: "pending", offline: true });
  }
  await forget();
  set({ phase: "refused" });
}

/** Asks again whether the admin has let this browser's person in. */
export const checkAgain = () => resume();

/** Reads an invite's answer for the join screen. A 404 shows the dead-invite screen, with no QR code. */
export async function previewInvite(code: string) {
  set({ invite: null, inviteDead: null, inviteState: "loading" });
  try {
    const { data } = await api.request<{ name: string; icon?: string | null; iconDark?: string | null; invitedBy: string | null; ticket?: string; fatlineAccount?: true; oldPasskeysOff?: true }>("GET", `/invites/${encodeURIComponent(code)}`);
    set({
      invite: { code, name: data.name, icon: data.icon ?? null, iconDark: data.iconDark ?? null, invitedBy: data.invitedBy, ticket: data.ticket ?? null, fatline: data.fatlineAccount === true, oldPasskeys: !data.oldPasskeysOff },
      inviteDead: null,
      inviteState: "ready",
    });
  } catch (error) {
    if (error instanceof ApiError && error.status === 404) {
      return set({ invite: null, inviteDead: { code: error.code, message: error.message }, inviteState: "dead" });
    }
    set({ invite: null, inviteDead: null, inviteState: error instanceof Offline ? "offline" : error instanceof ApiError && error.status === 429 ? "busy" : "failed" });
  }
}

/**
 * Joining and passkeys, loaded only where they're used: on the join screen, the sign-in screen,
 * `/app-signin`, and Settings' Passkeys. Each screen loads it as it opens, so a click goes straight
 * to the browser's passkey prompt.
 */
const joining = () => Promise.all([import("./lib/account.ts"), import("./lib/passkey.ts"), import("./lib/entry.ts"), import("./lib/fatline.ts")]).then(([account, passkey, entry, fatline]) => ({ ...account, ...passkey, ...entry, ...fatline }));
export const readyToJoin = () => void joining().catch(() => undefined);
type Joining = Awaited<ReturnType<typeof joining>>;

/** Whether the username box's text is free here, with the invite's ticket. */
export const checkUsername = (typed: string): Promise<NameCheck> => checkName(api, typed, state.invite?.ticket ?? "");

/** Something that went wrong before the passkey code loaded, in plain words. */
function plainWords(error: unknown): string {
  if (error instanceof Offline) return "You're offline. Try again when you're back.";
  if (error instanceof ApiError) return error.message;
  return "Something went wrong. Try again.";
}

/** What recovering a browser's network key needs. */
const door = (): import("./lib/entry.ts").Door => ({
  api, store, host: location.host, name: browserName(navigator.userAgent),
});

/**
 * Keeps the key this browser just joined with and opens its session. False when the network hasn't let
 * it in, and then the screen says which: waiting, or refused.
 */
async function letIn(joined: Identity, status: string): Promise<boolean> {
  if (status === "refused") {
    set({ phase: "refused" });
    return false;
  }
  identity = joined;
  // In even when this browser won't keep the key: a reload then asks for the passkey again.
  await store.set("identity", joined).catch((error: unknown) => console.error(error));
  const standing = await openSession(api, store, joined);
  if (standing !== "approved") set({ phase: standing === "pending" ? "pending" : "refused" });
  return standing === "approved";
}

/** A phone, where the network's web app isn't served: its people go on in Fatline. */
const onPhone = () => /Mobi|iPhone|iPad|iPod|Android/i.test(navigator.userAgent);

/** The network as this browser's new session sees it, or null when it can't be read. */
const networkNow = () => api.request<NetworkInfo>("GET", "/network").then((answer) => answer.data).catch(() => null);

/** Into the app, at Home, reading the network. */
export async function enterApp() {
  set({ phase: "in", done: null, welcomeBackUser: null });
  navigate("/");
  await refresh();
}

/** The passkey made for an account on this network alone, kept across tries as `opening` is. */
let ownOpening: OwnOpening = {};

/**
 * Join with a Passkey: asks `POST /accounts/options`, creates the passkey, opens the account and passkey
 * together in `POST /accounts`, joins with the new device key, opens a session, and lands on the done page. A
 * cancelled Face ID or error stays on the join form with a message.
 */
export async function joinWithPasskey(typed: string, onBlocked?: () => void): Promise<string | null> {
  const invite = state.invite;
  if (!invite) return "This invite isn't valid.";
  let lib: Joining | undefined;
  try {
    lib = await joining();
    const label = browserName(navigator.userAgent);
    const { account, device } = await lib.openAccountWithPasskey(api, lib.browserCredentials(), location.host, invite.code, typed, label, undefined, ownOpening);
    await arrive(lib, account, device);
    ownOpening = {};
    return null;
  } catch (error) {
    if (lib && error instanceof lib.PasskeyTrouble && error.immediateRefusal) onBlocked?.();
    if (error instanceof NotSignedIn) return NOT_SIGNED_IN;
    return lib ? lib.passkeyWords(error, "make") : plainWords(error);
  }
}

/** A passkey sign-in's device key and challenge, asked as the sign-in screen opens, so a click goes straight to the prompt. */
let signInStart: Promise<SignInStart | undefined> | undefined;

/**
 * The device key a passkey sign-in uses is kept before `POST /passkeys/signin` goes out, so a lost
 * answer asks again with the same key, which the network takes again for the same member, and no
 * second device is let in.
 */
const SIGNIN_DEVICE = "signinDevice";

export function readyPasskeySignIn() {
  if (state.phase !== "out") return;
  signInStart = (async () => {
    const lib = await joining();
    const kept = await store.get<Key>(SIGNIN_DEVICE).catch(() => undefined);
    const start = await lib.startPasskeySignIn(api, kept);
    if (!kept) await store.set(SIGNIN_DEVICE, start.device).catch(() => undefined);
    return start;
  })().catch(() => undefined);
}

/**
 * Signs in with a passkey: the browser's prompt, then the network lets the kept device key in,
 * joins with a network key, opens a session, and enters the app.
 */
export async function signInWithPasskey(conditional?: AbortSignal, selected?: () => void): Promise<string | null> {
  let picked = false;
  // On an invite's page it ends at the done page, and on the sign-in page in the app, whatever invite was read before.
  const invite = route(state.path).invite ? state.invite : null;
  let lib: Joining | undefined;
  try {
    lib = await joining();
    let start = await signInStart;
    signInStart = undefined;
    if (!lib.fresh(start)) {
      const kept = await store.get<Key>(SIGNIN_DEVICE).catch(() => undefined);
      start = await lib.startPasskeySignIn(api, kept);
      await store.set(SIGNIN_DEVICE, start.device).catch(() => undefined);
    }
    if (conditional?.aborted) return null;
    const let_in = await lib.passkeySignIn(api, lib.browserCredentials(), location.host, start, conditional ? {
      signal: conditional,
      selected: () => { picked = true; selected?.(); },
    } : undefined);
    await store.delete(SIGNIN_DEVICE).catch(() => undefined);
    const { identity: joined, status } = await lib.joinWithDevice(api, location.host, let_in.account.fid, let_in.device, { name: browserName(navigator.userAgent) });
    if (!(await letIn(joined, status))) return null;
    set({ fid: joined.fid, seenAt: seconds() });
    if (invite) {
      const net = await networkNow();
      set({ phase: "done", network: net, done: { kind: "joined", username: let_in.account.username,
        name: invite.name, invitedBy: null, retention: net?.retention ?? "forever", ...(invite.fatline ? { fatline: "returning" as const } : {}) } });
    } else void enterApp();
    return null;
  } catch (error) {
    // Autofill is optional. A failed background probe should never show an error before a choice.
    if (conditional && !picked) return null;
    // The kept key is another member's, or was signed out: the next try makes a new one.
    if (error instanceof ApiError && error.code === "device-known") await store.delete(SIGNIN_DEVICE).catch(() => undefined);
    readyPasskeySignIn();
    return lib ? lib.passkeyWords(error, "use") : plainWords(error);
  }
}

/** A Fatline passkey's device key and challenge, asked ahead as `signInStart` is, and what they're for. */
let fatlineStart: { purpose: "join" | "signin"; start: Promise<SignInStart | undefined> } | undefined;
/** Kept until the passkey's answer comes, as SIGNIN_DEVICE is and for the same reason. */
const FATLINE_DEVICE = "fatlineDevice";
/** The account being opened, kept across tries so another username or a lost answer never costs a second passkey. */
let opening: Opening | undefined;
/** Whether a Fatline passkey was made or used on this page. From then on it's used, and none is made. */
let hasFatline = false;

async function askFatline(purpose: "join" | "signin"): Promise<SignInStart> {
  const lib = await joining();
  const kept = await store.get<Key>(FATLINE_DEVICE).catch(() => undefined);
  const start = await lib.startFatline(api, purpose, kept);
  if (!kept) await store.set(FATLINE_DEVICE, start.device).catch(() => undefined);
  return start;
}

export function readyFatline(purpose: "join" | "signin") {
  if (state.phase === "out") fatlineStart = { purpose, start: askFatline(purpose).catch(() => undefined) };
}

/** What a Fatline passkey step came to: in (`null`), or why not, and `taken`, the username they can't have here. */
export type FatlineTrouble = { words: string; taken?: string; cancelled?: true } | null;

/** They have an account here, and this page couldn't sign them in to it. */
class NotSignedIn extends Error {}
const NOT_SIGNED_IN = "Your account is ready, but this page couldn't sign you in. Try again.";

/**
 * Everything after the network took this device: joins, opens a session, and shows the done page. They're a
 * member by now, so a failure here is tried once more, and on a phone, which goes on in the app with the same
 * passkey and never uses this session, it's the done page all the same.
 */
async function arrive(lib: Joining, account: { fid: number; username: string }, device: Key, fatline?: "new" | "returning") {
  const enter = async () => {
    const { identity: joined, status } = await lib.joinWithDevice(api, location.host, account.fid, device, { name: browserName(navigator.userAgent) });
    return letIn(joined, status);
  };
  // What the network itself refused isn't this page's to try again.
  const refused = (error: unknown) => error instanceof ApiError && error.status < 500 && error.status !== 429;
  const entered = await enter().catch((error: unknown) => {
    if (refused(error)) throw error;
    console.error(error);
    return enter();
  }).catch((error: unknown) => {
    if (refused(error)) throw error;
    console.error(error);
    if (onPhone()) return true;
    throw new NotSignedIn();
  });
  // Only now: until the session is open, a lost answer is asked for again with the same key.
  opening = undefined;
  await store.delete(FATLINE_DEVICE).catch(() => undefined);
  if (!entered) return;
  const net = await networkNow();
  set({
    phase: "done", fid: account.fid, network: net, seenAt: seconds(),
    done: { kind: "joined", username: account.username, name: net?.name ?? state.invite?.name ?? location.host, invitedBy: null, retention: net?.retention ?? "forever", ...(fatline ? { fatline } : {}) },
  });
}

async function fatlineTrouble(lib: Joining | undefined, error: unknown, during: "make" | "use", username?: string): Promise<FatlineTrouble> {
  if (error instanceof ApiError) {
    if (error.code === "fatline-unknown" || (during === "make" && error.code === "passkey-refused")) {
      hasFatline = false;
      opening = undefined;
    }
    if (error.code === "device-known") await store.delete(FATLINE_DEVICE).catch(() => undefined);
    if (error.code.startsWith("username-") && username !== undefined) return { words: error.code === "username-taken" ? `@${username} is taken on ${state.invite?.name ?? location.host}.` : error.message, taken: username };
  }
  if (error instanceof NotSignedIn) return { words: NOT_SIGNED_IN };
  const cancelled = lib && error instanceof lib.PasskeyTrouble && error.kind === "cancelled";
  return { words: lib ? lib.passkeyWords(error, during) : plainWords(error), ...(cancelled ? { cancelled: true as const } : {}) };
}

/**
 * Create Account: makes the one Fatline passkey and joins with it. Once one was made or used here, it goes on
 * with that one instead, and asks for it again if what it said has run out.
 */
export async function joinWithFatline(typed: string, onBlocked?: () => void): Promise<FatlineTrouble> {
  const invite = state.invite;
  if (!invite) return { words: "This invite isn't valid." };
  let lib: Joining | undefined;
  try {
    lib = await joining();
    if (!lib.opens(opening)) {
      if (hasFatline) return await useFatline({ typed });
      opening = await lib.makeFatlinePasskey(api, lib.browserCredentials(), invite.code, typed, browserName(navigator.userAgent));
      hasFatline = true;
    }
    const account = await lib.openWithFatline(api, location.host, invite.code, typed, opening!);
    await arrive(lib, account, opening!.device, opening!.returning ? "returning" : "new");
    return null;
  } catch (error) {
    if (lib && error instanceof lib.PasskeyTrouble && error.immediateRefusal) onBlocked?.();
    return fatlineTrouble(lib, error, "make", typed);
  }
}

/**
 * Sign In on an invite's page, or a passkey the keyboard offered (`conditional`): a member here is signed in,
 * and anyone else with a Fatline passkey joins as `typed`, or as what they're usually called. It never makes a passkey.
 */
export async function useFatline(options: { typed?: string; conditional?: AbortSignal; selected?: () => void } = {}): Promise<FatlineTrouble> {
  const { conditional } = options;
  const invite = state.invite;
  let picked = false;
  let name = options.typed;
  let lib: Joining | undefined;
  try {
    lib = await joining();
    const ahead = fatlineStart?.purpose === "join" ? await fatlineStart.start : undefined;
    const start = lib.fresh(ahead) ? ahead : await askFatline("join");
    if (conditional?.aborted) return null;
    const answer = await lib.checkFatline(api, lib.browserCredentials(), location.host, start, conditional && {
      signal: conditional, selected: () => { picked = true; options.selected?.(); },
    });
    fatlineStart = undefined;
    hasFatline = true;
    if ("signedIn" in answer) {
      await arrive(lib, answer.signedIn, start.device, "returning");
      return null;
    }
    opening = answer.opening;
    name ??= answer.name;
    if (!invite) return { words: "This invite isn't valid." };
    await arrive(lib, await lib.openWithFatline(api, location.host, invite.code, name, opening), start.device, "returning");
    return null;
  } catch (error) {
    if (conditional && !picked) return null;
    const trouble = await fatlineTrouble(lib, error, "use", name);
    // The challenge may be spent, and a device key the network knows is replaced.
    readyFatline("join");
    return trouble;
  }
}

/** Signs a member in with their Fatline passkey from the sign-in page, and enters the app. */
export async function signInWithFatline(): Promise<string | null> {
  let lib: Joining | undefined;
  try {
    lib = await joining();
    const ahead = fatlineStart?.purpose === "signin" ? await fatlineStart.start : undefined;
    fatlineStart = undefined;
    const start = lib.fresh(ahead) ? ahead : await askFatline("signin");
    const account = await lib.fatlineSignIn(api, lib.browserCredentials(), location.host, start);
    const { identity: joined, status } = await lib.joinWithDevice(api, location.host, account.fid, start.device, { name: browserName(navigator.userAgent) });
    const entered = await letIn(joined, status);
    await store.delete(FATLINE_DEVICE).catch(() => undefined);
    if (!entered) return null;
    set({ fid: joined.fid, seenAt: seconds() });
    void enterApp();
    return null;
  } catch (error) {
    const trouble = await fatlineTrouble(lib, error, "use");
    readyFatline("signin");
    return trouble?.words ?? null;
  }
}

/**
 * App-initiated passkey sign-in (`/app-signin`, for self-hosted networks in `ASWebAuthenticationSession`):
 * asks for the passkey with the app's challenge and hands its answer back to the app, which sends
 * `POST /passkeys/signin` itself. This page never sends it: anyone can make a link here with a
 * challenge for a device key of their own, and sending the answer would let their device in.
 */
export async function runAppSignIn(): Promise<string | null> {
  const params = state.appSignIn;
  if (!params) return "This sign-in link isn't complete. Go back to Fatline and try again.";
  let lib: Joining | undefined;
  try {
    lib = await joining();
    location.href = await lib.answerForApp(lib.browserCredentials(), location.host, params.challenge);
    return null;
  } catch (error) {
    return lib ? lib.passkeyWords(error, "use") : plainWords(error);
  }
}

/**
 * Whether this browser may make or remove passkeys: only one with a device key of its own. One a phone
 * signed in by scanning holds only a network key, and the network refuses it (403).
 */
export const changesPasskeys = () => !!identity?.device;

/** The options for a new passkey, asked ahead as the Save a Passkey screen or the Passkeys pane opens. A challenge lasts 5 minutes. */
let newPasskey: { options: Promise<PasskeyMakeOptions | undefined>; asked: number } | undefined;

async function readyNewPasskey() {
  if (changesPasskeys()) newPasskey = { options: joining().then((lib) => lib.passkeyOptions(api)).catch(() => undefined), asked: Date.now() };
}

/** Reads the member's passkeys. Until a read succeeds the list is marked stale, so nothing trusts an old one. */
async function readPasskeys() {
  set({ passkeysStale: true });
  await guarded(async () => set({ passkeys: (await api.request<{ passkeys: Passkey[] }>("GET", "/passkeys")).data.passkeys, passkeysStale: false }));
}

/** Makes a passkey on this browser, with options asked ahead when there are fresh ones. Answers what went wrong, or null. */
export async function addPasskey(): Promise<string | null> {
  const ahead = newPasskey && Date.now() - newPasskey.asked < 4 * 60_000 ? await newPasskey.options : undefined;
  newPasskey = undefined;
  let lib: Joining | undefined;
  try {
    lib = await joining();
    await lib.makePasskey(api, lib.browserCredentials(), browserName(navigator.userAgent), ahead);
    set({ notice: "Passkey saved" });
    return null;
  } catch (error) {
    return lib ? lib.passkeyWords(error, "make") : plainWords(error);
  } finally {
    void readyNewPasskey();
    if (state.phase === "in") await readPasskeys();
  }
}

/** Saves a new passkey after welcome-back, then shows the done page. */
export async function saveWelcomeBackPasskey(): Promise<string | null> {
  const trouble = await addPasskey();
  if (trouble) return trouble;
  await welcomedBack();
  return null;
}

/**
 * A Fatline passkey made or used after welcome-back that isn't on the member yet, kept across tries and reloads:
 * `linking` is what to send again, and once there's one at all it's used, and none is made.
 */
let toLink: { linking?: Linking } | undefined;
const TO_LINK = "toLink";

async function keepToLink(next: typeof toLink) {
  toLink = next;
  await (next ? store.set(TO_LINK, next) : store.delete(TO_LINK)).catch(() => undefined);
}

/**
 * After welcome-back, where the network takes the Fatline passkey: makes theirs (`make`), or uses one they have
 * already, and puts it on them here. One made earlier goes first, whichever they tap.
 */
export async function linkWelcomeBack(make: boolean): Promise<string | null> {
  const trouble = await linkFatline(make);
  if (trouble) return trouble.words;
  await welcomedBack();
  return null;
}

/** The same for anyone signed in here, who stays where they are. */
async function linkFatline(make: boolean): Promise<FatlineTrouble> {
  let lib: Joining | undefined;
  let making = make;
  try {
    lib = await joining();
    toLink ??= await store.get<NonNullable<typeof toLink>>(TO_LINK).catch(() => undefined);
    if (make && !toLink) await keepToLink({ linking: await lib.makeLinkPasskey(api, lib.browserCredentials(), browserName(navigator.userAgent)) });
    if (toLink?.linking) {
      making = true;
      const trouble = await lib.linkMade(api, toLink.linking);
      if (trouble) {
        await keepToLink(trouble.again ? { linking: trouble.again } : trouble.exists ? {} : undefined);
        throw trouble.error;
      }
    } else {
      making = false;
      await lib.useToLink(api, lib.browserCredentials(), await lib.startFatline(api, "link", identity?.device), () => void keepToLink({}));
    }
    await keepToLink(undefined);
    return null;
  } catch (error) {
    if (error instanceof ApiError && error.code === "fatline-linked") {
      // An answer that was lost: it went through, and there's nothing left to save.
      if ((await networkNow())?.you.fatlineLinked) {
        await keepToLink(undefined);
        return null;
      }
      // Someone else's here, as on a shared computer: they still need one of their own.
      await keepToLink(undefined);
    }
    if (error instanceof ApiError && error.code === "fatline-unknown") {
      await keepToLink(undefined);
      return { words: "That passkey isn't in use any more. Create a new one." };
    }
    if (error instanceof ApiError && error.code === "passkey-copied") await keepToLink(undefined);
    // Create asked for the one they have and got nothing: they closed it, or it's gone, which some browsers say at once. The next Create makes a new one, and says so.
    if (make && !making && lib && error instanceof lib.PasskeyTrouble && error.kind === "cancelled") {
      await keepToLink(undefined);
      return { words: "No passkey was used. To make a new one, tap Create passkey again.", cancelled: true };
    }
    const cancelled = lib && error instanceof lib.PasskeyTrouble && error.kind === "cancelled";
    return { words: lib ? lib.passkeyWords(error, making ? "make" : "use") : plainWords(error), ...(cancelled ? { cancelled: true as const } : {}) };
  }
}

/** Reads the network again for someone back by a welcome-back link, when it didn't answer. No reload, which could lose a key this browser couldn't store. */
export async function retryWelcomeBack(): Promise<void> {
  let net = await networkNow();
  if (!net) {
    if (!(await stillIn())) {
      await forget();
      return set({ phase: "out", path: "/", signInProblem: "You've been signed out. Ask for a new link." });
    }
    net = await networkNow();
  }
  if (!net) return;
  set({ network: net, welcomeBackUser: { username: net.you.username, name: net.name } });
  if (net.fatlineAccount && net.you.fatlineLinked) await welcomedBack();
  else void readyNewPasskey();
}

/** The done page, for someone back by a welcome-back link with a passkey that opens this network. */
async function welcomedBack(username?: string) {
  await store.delete("needsPasskey").catch(() => undefined);
  await keepToLink(undefined);
  set({
    phase: "done",
    done: {
      kind: "welcomeback",
      username: username ?? state.welcomeBackUser?.username ?? state.network?.you.username ?? "",
      name: state.welcomeBackUser?.name ?? state.network?.name ?? location.host,
      invitedBy: null,
      retention: state.network?.retention ?? "forever",
      ...(state.network?.fatlineAccount ? { fatline: "returning" as const } : {}),
    },
  });
}

/** Removes one of the member's passkeys. Devices it let in stay signed in. Answers what went wrong, or null. */
export async function removePasskey(id: string): Promise<string | null> {
  try {
    await api.request("DELETE", `/passkeys/${id}`);
  } catch (error) {
    if (!(error instanceof ApiError && error.status === 404)) return (await joining().catch(() => null))?.passkeyWords(error, "make") ?? plainWords(error);
  }
  set({ passkeys: (state.passkeys ?? []).filter((each) => each.id !== id) });
  void readyNewPasskey();
  return null;
}

/** Ready for the last-way-in question: this browser's passkey options asked ahead, so Save a Passkey there goes straight to the prompt. */
export const readyLastWayIn = () => void readyNewPasskey();

/** Where a sign-in by scanning lands: in the network, waiting for its admin, or turned away. */
async function entered(standing: "approved" | "pending" | "refused") {
  if (standing === "approved" && identity) {
    set({ phase: "in", fid: identity.fid, seenAt: seconds() });
    navigate("/");
    return void (await refresh());
  }
  if (standing === "refused") await forget();
  set({ phase: standing === "approved" ? "out" : standing });
}

/** A code lasts two minutes, then a new one replaces it, so an old picture of the screen opens nothing. */
const LINK_SECONDS = 120;
const ASK_EVERY_MS = 2000;
let linkKey: Key | undefined;
let linkTimer: ReturnType<typeof setTimeout> | undefined;
let linkRun = 0;

/**
 * Shows a fresh code on the sign-in screen: a new key and its link. Then
 * asks the network every two seconds, while the tab shows, whether an iPhone has approved the key.
 */
export async function startLink() {
  clearTimeout(linkTimer);
  const run = ++linkRun;
  if (state.phase !== "out") return;
  const key = await newKey();
  const { hash } = await pqIdentity(key.pqSeed!);
  if (run !== linkRun || state.phase !== "out") return;
  linkKey = key;
  const made = seconds();
  const url = linkURL(location.origin, key.publicKey, browserName(navigator.userAgent), made, route(state.path).invite ?? undefined, hash);
  set({ link: { url, made } });
  linkTimer = setTimeout(() => void askAgain(), ASK_EVERY_MS);
}

/** Stops asking, and forgets the key no phone approved. */
export function stopLink() {
  linkRun++;
  clearTimeout(linkTimer);
  linkKey = undefined;
  if (state.link) set({ link: null });
}

async function askAgain() {
  const key = linkKey;
  if (!key || state.phase !== "out" || !state.link) return;
  if (seconds() - state.link.made > LINK_SECONDS) return void startLink();
  if (document.visibilityState === "visible") {
    try {
      const answer = await askLink(api, location.host, key);
      if (linkKey !== key) return;
      // The phone's device key vouches for this one, so the browser keeps only its own key and whose it is.
      identity = { fid: answer.fid, host: location.host, network: key };
      await store.set("identity", identity);
      stopLink();
      return void (await entered(answer.status === "approved" ? await openSession(api, store, identity) : "pending"));
    } catch (error) {
      if (error instanceof Offline) {
        if (!state.offline) set({ offline: true });
      } else if (error instanceof ApiError && error.status === 404) {
        if (state.offline) set({ offline: false });
      } else if (error instanceof ApiError && error.status === 403) {
        if (error.code === "pq-required") {
          await pqRefused(error.message);
          return;
        }
        // The key was ended before it ever signed in: a new code.
        return void startLink();
      } else {
        console.error(error);
      }
    }
  }
  linkTimer = setTimeout(() => void askAgain(), ASK_EVERY_MS);
}

/** Ends one of the member's keys. Ending this browser's own signs it out for good and forgets what it kept. */
export async function endKey(key: string) {
  const own = key === ownKey();
  try {
    await api.request("DELETE", `/me/keys/${key}`);
  } catch (error) {
    // Signing this browser out doesn't wait for a connection: its key can't leave this computer, so
    // forgetting it here ends it, and the network's copy only waits to expire.
    if (error instanceof Offline) {
      if (!own) return set({ offline: true });
    } else if (!(error instanceof ApiError) || (error.status !== 404 && error.status !== 401)) return console.error(error);
  }
  if (!own) {
    set({ keys: (state.keys ?? []).filter((entry) => entry.key !== key) });
    // Its line in Activity now says it was signed out.
    return guarded(async () => tookActivity(await reading<ActivityPage>(ACTIVITY)));
  }
  await forget();
  history.replaceState(null, "", "/");
  set({ phase: "out", path: "/", network: null, members: [], feed: null, activity: null, thread: null, keys: null, passkeys: null });
}

/**
 * Leaves the network: the member's posts, replies and likes there are deleted, and every key of theirs
 * ends, this browser's too. So what this browser kept goes, as when it signs out. Needs a connection.
 */
export async function leave() {
  const left = state.network?.name ?? "";
  try {
    await api.request("POST", "/leave");
  } catch (error) {
    return set({ notice: error instanceof Offline ? "Leaving needs a connection. Try again when you're back online." : error instanceof Error ? error.message : "That didn't go through." });
  }
  await forget();
  history.replaceState(null, "", "/");
  set({ phase: "left", left, path: "/", network: null, members: [], feed: null, activity: null, thread: null, keys: null, passkeys: null });
}

/** Back to the sign-in step, from a screen that ends one: not approved, signed out, or left. */
export function startOver() {
  set({ phase: "out", link: null });
}

export function view(pictures: { src: string; width: number; height: number }[], index: number, caption: { name: string; text: string }) {
  set({ viewer: { pictures, index, caption } });
}

// Stories stay in memory only. A late read cannot resurrect a deleted story or another account's tray.
let storyRead = 0;
export async function readStories() {
  const id = ++storyRead, me = identity;
  if (!state.network?.stories || !me) return;
  try {
    const { data } = await api.request<Stories>("GET", "/stories");
    if (id !== storyRead || me !== identity) return;
    set({ stories: data, storyError: "" });
  } catch (e) {
    if (id === storyRead && me === identity) set({ storyError: e instanceof Error ? e.message : "Couldn’t load stories." });
  }
}

export const storyViews = async (hash: string) => (await api.request<StoryViews>("GET", `/stories/${hash}/views`)).data;
export async function watched(story: Story) {
  if (story.seen || story.fid === state.fid) return;
  await api.request("POST", `/stories/${story.hash}/seen`);
  if (state.stories) {
    const people = state.stories.people.map(person => ({ ...person, stories: person.stories.map(s =>
      s.hash === story.hash ? { ...s, seen: true } : s) }));
    set({ stories: { people } });
  }
}

// A reply quotes the story in the signed message. The server gives the entire thread its expiry.
// Don't enqueue time-limited writes in the persistent outbox.
export type StoryAction = { kind: "create"; text: string; file: File | null } | { kind: "like" | "delete" | "reply"; story: Story; text?: string };
export async function writeStory(action: StoryAction) {
  const me = identity;
  if (!me || !state.network?.stories) throw new Error("Sign in to share a story.");
  const lib = await import("./lib/write.ts");
  const image = action.kind === "create" && action.file ? (await sendPicture(action.file)).url : undefined;
  const message = await lib.storyMessage(me.fid, me.network, action, state.members, image);
  if (me !== identity) throw new Error("Sign in again.");
  await api.request("POST", "/messages", message.bytes, { "content-type": "application/octet-stream" });
  if (me !== identity) return;
  if (action.kind === "reply") {
    set({ notice: "Reply posted in Home." });
    void refresh();
  } else {
    if (action.kind === "create" && state.story === "new") set({ story: null, notice: "Story shared for 24 hours." });
    if (action.kind === "delete" && state.story === action.story.hash) set({ story: null });
    await readStories();
  }
}

// MARK: Chats

/** Loaded once someone's in, apart from the first view: its sealing is a good part of the app's size. */
let chats: import("./lib/chats.ts").Chats | undefined;
let chatsComing: Promise<import("./lib/chats.ts").Chats | null> | undefined;
export const myChats = () => chats;

export function readyChats(): Promise<import("./lib/chats.ts").Chats | null> {
  const me = identity;
  if (!me || state.phase !== "in" || !state.network?.chats) return Promise.resolve(null);
  if (chats?.isFor(me)) return Promise.resolve(chats);
  chatsComing ??= import("./lib/chats.ts").then(async ({ Chats }) => {
    const made = new Chats({ api, store, identity: me, onChange: () => { if (chats === made) set({ chatUnread: made.unread, chatMoves: state.chatMoves + 1 }); } });
    await made.load();
    chats = made;
    return made;
  }).catch(() => null).finally(() => (chatsComing = undefined));
  return chatsComing;
}

/** Read every 4 seconds with Chats open and every 30 otherwise, while the page shows. */
let chatsReadAt = 0;
export async function readChats(now = false) {
  if (state.phase !== "in" || state.offline || document.visibilityState !== "visible") return;
  const every = route(state.path).main === "chats" ? 4_000 : 30_000;
  if (!now && Date.now() - chatsReadAt < every) return;
  chatsReadAt = Date.now();
  await (await readyChats())?.sync();
}
if (typeof document !== "undefined") setInterval(() => void readChats(), 2_000);
