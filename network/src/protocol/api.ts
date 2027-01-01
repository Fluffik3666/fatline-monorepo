/** The JSON a network server answers with. See docs/NETWORK.md. */

export type JoinStatus = "approved" | "pending" | "refused";

/** A passkey as WebAuthn's `create` answered, base64url. */
export interface PasskeySubmission {
  clientDataJSON: string;
  attestationObject: string;
  label?: string;
}

/** POST /accounts/options, as WebAuthn's `create` takes it, with bytes as base64url. */
export interface AccountOptions {
  challenge: string;
  rp: { id: string; name: string };
  user: { id: string; name: string; displayName: string };
  pubKeyCredParams: { type: "public-key"; alg: number }[];
  authenticatorSelection: { residentKey: "required"; userVerification: "required" };
  attestation: "none";
  timeout: number;
}

/** POST /accounts: opens an account on a network that keeps its own. The signature is the device key's, over `accountText`. */
export interface AccountRequest {
  invite: string;
  username: string;
  deviceKey: string;
  issued: number;
  signature: string;
  devicePqKey?: string;
  devicePqSignature?: string;
  passkey: PasskeySubmission;
}

export interface Account {
  fid: number;
  username: string;
  role: "admin" | "member";
  pq?: true;
}

/** POST /passkeys/options, as WebAuthn's `create` takes it, with bytes as base64url. */
export interface PasskeyMakeOptions {
  challenge: string;
  rp: { id: string; name: string };
  user: { id: string; name: string; displayName: string };
  pubKeyCredParams: { type: "public-key"; alg: number }[];
  excludeCredentials: { type: "public-key"; id: string }[];
  authenticatorSelection: { residentKey: "required"; userVerification: "required" };
  attestation: "none";
  timeout: number;
}

/** POST /passkeys/signin/options, as WebAuthn's `get` takes it. */
export interface PasskeyUseOptions {
  challenge: string;
  rpId: string;
  userVerification: "required";
  timeout: number;
}

/** One of a member's own passkeys, in GET /passkeys. */
export interface Passkey {
  id: string;
  label: string | null;
  added: number;
  used: number | null;
  synced: boolean;
}

export interface JoinRequest {
  fid: number;
  deviceKey: string;
  devicePqKey?: string;
  networkKey: string;
  networkApproval: { issued: number; signature: string; pq?: string; pqSignature?: string };
  push?: PushTarget;
  /** A name for the network key, such as "Chrome on Mac", when a device approves a browser's key. At most 64 characters. */
  label?: string;
  /**
   * What a device the network took itself calls its own key, such as "Chrome on Mac", for its member's
   * list of keys. At most 64 characters. It names the key and limits nothing, unlike `label`.
   */
  name?: string;
}

/** Whose key it is, and where they stand: "approved" can sign in, "pending" is waiting for the admin. */
export interface LinkAnswer {
  fid: number;
  status: "approved" | "pending";
}

/** One of the signed-in member's own network keys: a device's, or a browser's a device approved. */
export interface MyKey {
  key: string;
  /** The name it was approved with, or null for an app's own key. */
  label: string | null;
  /** What a device with a key of its own called this one, such as a browser that signed in with a passkey. Left out when it gave none. */
  name?: string;
  /** When the network first saw it, in Unix seconds. */
  added: number;
  /** The key this request's session belongs to. */
  current: boolean;
  /** It has a session that hasn't ended. */
  signedIn: boolean;
  /** Whether this network key has an ML-DSA-65 key attached. Left out by older servers. */
  pq?: boolean;
}

/** One half of `POST /me/pq`: a new ML-DSA-65 public key signed by both halves over `pqKeyText`. */
export interface PqKeyAttachment {
  pqKey: string;
  signature: string;
  pqSignature: string;
}

export interface PqMoveRequest {
  issued: number;
  network: PqKeyAttachment;
  device?: PqKeyAttachment;
}

export interface PqMoveAnswer {
  network: boolean;
  device: boolean;
}

/**
 * Where a device hears from a network: a relay this network lists, its handle there, the 32-byte key
 * notes are sealed with, as hex, and the time zone its twice-a-day summaries follow.
 */
export interface PushTarget {
  relay: string;
  handle: string;
  key: string;
  tz?: string;
}

/**
 * `PUT /me/push`. Unless given, a device hears new posts twice a day and replies and mentions at once,
 * and the admin also join requests and reports.
 */
export interface PushSettings extends PushTarget {
  level?: "digest" | "all" | "replies" | "off";
  requests?: boolean;
  reports?: boolean;
  /** Lobby alerts, where GET /network says `lobbyAlerts`: off unless `true`. */
  lobby?: boolean;
  /** Whether the app can show a `device` note, that a new device signed in: off unless `true`. */
  devices?: boolean;
  /** Whether the app can show a `chat` note, that a chat has a message, which says none of it: off unless `true`. */
  chats?: boolean;
}

/** One device that can read chats, in `GET /chats/keys`. Apps check both signatures (docs/NETWORK.md, Chats). */
export interface ChatDevice {
  /** Its network key. */
  key: string;
  /** The device key that approved it, and that approval. */
  deviceKey: string;
  approved: number;
  approval: string;
  /** What messages for it are sealed for, base64url, and the network key's signature of it. */
  chat: string;
  issued: number;
  signature: string;
}

export interface ChatKeys {
  members: { fid: number; username: string; devices: ChatDevice[] }[];
}

/** A sealed message, as `GET /chats/messages` answers it to one device. */
export interface ChatMessage {
  /** Its place among everything this network has taken. */
  seq: number;
  chat: string;
  /** Everyone in the chat, which hash to `chat`. */
  members: number[];
  id: string;
  fid: number;
  key: string;
  time: number;
  secret: string;
  body: string;
  signature: string;
  /** How `key` was approved. */
  sender: { deviceKey: string; approved: number; approval: string };
  /** The secret, sealed for the device asking. */
  wrap: string;
}

export interface ChatMessages {
  messages: ChatMessage[];
  /** Ask again with `after` the last one's `seq`. */
  more: boolean;
}

/** `POST /me/push/test`: what the relay said of the test note. */
export interface TestPushResult {
  result: "sent" | "gone" | "failed";
  /** The relay's reason, such as `BadDeviceToken`, or `relay-<status>` and `relay-unreachable`. */
  reason?: string;
}

export interface SessionRequest {
  fid: number;
  networkKey: string;
  issued: number;
  nonce: string;
  signature: string;
  pqKey?: string;
  pqSignature?: string;
}

export interface Session {
  token: string;
  expires: number;
  pq?: true;
}

export interface LinkPreview {
  title?: string;
  /** May hold line breaks, as a post on X's text does. */
  description?: string;
  image?: string;
  /** The picture's size in pixels, with `image`, so an app can lay out its card before it loads. */
  width?: number;
  height?: number;
}

export type PostEmbed =
  | { type: "image"; url: string; width: number; height: number; src: string; full: string; thumbhash?: string; loop?: { url?: string; bytes: number } }
  /** A link to a post on this network comes with that post, or null once it's gone, and no preview. */
  | { type: "link"; url: string; preview?: LinkPreview | null; post?: Post | null }
  | { type: "post"; hash: string; post: Post | null };

export interface Post {
  hash: string;
  fid: number;
  time: number;
  text: string;
  mentions: { fid: number; username: string }[];
  parent: string | null;
  /** Who wrote the post a reply answers, or null for a post. */
  parentFid: number | null;
  /** The post a reply's conversation started from, or null for a post. Older networks leave it out. */
  root?: string | null;
  embeds: PostEmbed[];
  replies: number;
  likes: number;
  liked: boolean;
  /** Non-heart reaction counts by signed type. Hearts are the remainder of likes. */
  reactions?: Record<string, number>;
  /** The viewer's non-heart type. Absent for a plain like or no like. */
  reaction?: number;
  deleted: boolean;
  /** The signed message, base64. Missing on a deleted post. */
  message?: string;
  /** Set on a story (Stories, below). Feeds, threads, and activity without `stories=1` never have one. */
  story?: true;
  /**
   * Set on a reply to a story (Stories, below): the story it answers, which its signed message quotes.
   * Kept after the story ends; the story itself isn't, and isn't among `embeds`.
   */
  storyReply?: { fid: number; hash: string };
  /**
   * Unix seconds: when a reply to a story, or a reply under one, goes with its story. Apps hide it from then;
   * the server deletes it within the hour. Absent on everything else.
   */
  ends?: number;
  /**
   * Set on a poll (docs/NETWORK.md, Polls); its `text` is still the whole post, question and numbered lines.
   * Never on a quoted post, in Activity, or on a deleted post.
   */
  poll?: PostPoll;
}

/**
 * A poll's options and votes. `counts` are everyone's; `fids` name up to 4 who chose each option, newest
 * vote first, without anyone you muted; `voted` is your option, from 0, or null.
 */
export interface PostPoll {
  options: string[];
  counts: number[];
  fids: number[][];
  voted: number | null;
}

/**
 * `GET /keys/{key}`: how a network key that signed a post was approved. `signature` is the device key's
 * Ed25519 signature of the network key approval text, and `deviceApproval` the device key's own approval
 * as the network took it: the device's signature of `accountText` or `deviceText`, or, for an older
 * member's device, its custody address's EIP-712 signature. See docs/NETWORK.md, Keys.
 */
export interface KeyApproval {
  fid: number;
  key: string;
  issued: number;
  signature: string;
  deviceKey: string;
  deviceApproval: { issuedAt: number; signature: string };
  /**
   * How the network came to trust the device key: "invite", "passkey", "admin" (a welcome-back link), or
   * "custody", an older member's custody address approval. Either way the
   * network's word is the whole of it, and there is nobody else to ask.
   */
  how?: string;
}

export interface Member {
  fid: number;
  username: string;
  displayName: string;
  bio: string;
  /** A signed link to the picture's thumb size, or null for a generated picture (pictures.ts). */
  avatar: string | null;
  /** Whether the picture was uploaded here, rather than the one an older deploy copied in for an older member. */
  ownAvatar: boolean;
  role: "admin" | "member";
  joined: number;
  muted: boolean;
  /**
   * In `GET /members` only: when they last posted, replied, liked or spoke in the Lobby, or null if they
   * haven't. Missing from an older network.
   */
  active?: number | null;
  /** In `you` only, on a network with Fatline accounts: whether their Fatline passkey signs them in here. */
  fatlineLinked?: boolean;
}

export interface NetworkInfo {
  name: string;
  icon: string | null;
  /** The picture for dark mode, shown in place of `icon` on a dark screen; null without one. Left out by older servers. */
  iconDark?: string | null;
  retention: "14 days" | "30 days" | "forever";
  /** How many pictures a post can have, besides 2 links or quoted posts. Left out by older servers, which take 2 attachments in all. */
  maxPictures?: number;
  /** How many characters a post can have, as people count them, with mentions as @username. Left out by older servers, which take 280. */
  maxCharacters?: number;
  /**
   * Whether posts that say @feedback are copied for the admin, and liked by FID 0, named feedback, as the
   * receipt (docs/NETWORK.md, Feedback). Apps offer @feedback first when it's true. Left out by older servers,
   * which have no feedback.
   */
  feedback?: boolean;
  /**
   * What a screenshot or screen recording of the network shows in its apps (docs/NETWORK.md, Screenshots):
   * everything, posts without names and pictures, or no posts. Left out by older servers, which allow them.
   */
  screenshots?: "allowed" | "names" | "posts";
  /** Set while the admin has Stories on. */
  stories?: true;
  /** Set by every network that takes polls (docs/NETWORK.md, Polls). Apps offer a poll only where it's set. */
  polls?: true;
  /** Members have separate pages of posts and replies. */
  memberPosts?: true;
  reactions?: true;
  /** Set while the admin has the Lobby on. */
  lobby?: true;
  /** Set too where the Lobby has its live room, GET /lobby/live. */
  lobbyLive?: true;
  /** Set too where the network sends Lobby alerts, `lobby` in PUT /me/push. */
  lobbyAlerts?: true;
  /** End-to-end encrypted chats (docs/NETWORK.md, Chats). Every network says so. */
  chats?: true;
  /** Browsers can sign in here. Every network says so. */
  web?: true;
  /** Set only by a network that keeps what its members choose to send for improving the app (DIAGNOSTICS=on). */
  diagnostics?: true;
  /** Set only by a network that requires ML-DSA-65 signatures on every way in (PQ_REQUIRED=on). */
  pqRequired?: true;
  /** Set only by a network people join and sign in to with their Fatline passkey (FATLINE_ACCOUNT=on). */
  fatlineAccount?: true;
  /** Set too once that network's own passkeys are over, for everyone (OLD_PASSKEYS=off) or for this member, who set up their Fatline one. */
  oldPasskeysOff?: true;
  /** Set only to a member with no Fatline passkey on a network that requires one (SET_UP_REQUIRED=on): apps ask for it before anything else. */
  setUpRequired?: true;
  you: Member;
}

/** One of `GET /stories`'s stories: a Post with `story`, and whether the viewer watched it. */
export interface Story extends Post {
  story: true;
  seen: boolean;
  /** On your own stories only: how many others watched it. */
  views?: number;
}

/** `GET /stories`: the viewer first, then everyone else by their newest story. Each person's stories run oldest first. */
export interface Stories {
  people: { fid: number; username: string; avatar: string | null; stories: Story[] }[];
}

/** A line in the Lobby (docs/NETWORK.md, Lobby). Not a signed message. `ends` is 24 hours after `time`, or six or one for an app without `lobby-24h`. */
export interface LobbyLine {
  id: number;
  fid: number;
  username: string;
  avatar: string | null;
  time: number;
  text: string;
  ends: number;
  /** The line it answers, while that's still there and its author isn't muted. */
  reply?: { id: number; fid: number; username: string; text: string };
}

/**
 * `GET /lobby`: the last 24 hours' lines after `after` (six or one hour's without `lobby-24h`), oldest
 * first, who has had the room open in the last five minutes, and who of those with it open is typing.
 */
export interface Lobby {
  lines: LobbyLine[];
  /** Those with the room open first, then those `away`: it closed, or no read in a minute. */
  here: { fid: number; username: string; avatar: string | null; away?: true }[];
  /** Who's typing a line, but you, until `until` unless they say so again. */
  typing: { fid: number; username: string; avatar: string | null; until: number }[];
  /** Without `here=1` only: two or more others talking in the last five minutes. */
  talk?: LobbyTalk;
}

/** `talk` in `GET /lobby`: when the conversation's oldest line in the window was said, up to three of those talking, most recent first, and the newest line. */
export interface LobbyTalk {
  since: number;
  people: { fid: number; username: string; avatar: string | null }[];
  line: { fid: number; username: string; text: string };
}

/**
 * `GET /posts/{hash}/likes`: who liked a post, newest first, without anyone you muted. `next` is the
 * cursor for the page after, or null. Any member may ask about any post but a story.
 */
export interface PostLikers {
  likers: { fid: number; username: string; avatar: string | null; time: number; reaction?: number }[];
  next: string | null;
}

/**
 * `GET /posts/{hash}/votes`: who voted in a poll and for which option (from 0), newest vote first, without
 * anyone you muted. `next` is the cursor for the page after, or null.
 */
export interface PostVoters {
  voters: { fid: number; username: string; avatar: string | null; option: number; time: number }[];
  next: string | null;
}

/** `GET /stories/{hash}/views`, for the story's author: who watched it, newest first. */
export interface StoryViews {
  viewers: { fid: number; username: string; avatar: string | null; time: number; liked: boolean }[];
  count: number;
}

/**
 * Someone who joined in the window an Activity page covers, for a "sam joined" line placed by `time`.
 * Not you, nor anyone you muted, and only joins since the network started showing them.
 */
export interface FeedJoin {
  fid: number;
  username: string;
  /** A signed link to the picture's thumb size, or null for initials. */
  avatar: string | null;
  time: number;
}

/** GET /members/{fid}/posts?kind=posts|replies */
export interface MemberPostsPage {
  posts: Post[];
  next: string | null;
}

export interface FeedPage {
  posts: Post[];
  /** Always empty: joins are in Activity. Kept for older apps, which read it here. */
  joins: FeedJoin[];
  next: string | null;
}

export interface Thread {
  post: Post;
  replies: Post[];
}

/** One conversation in the feed with `threads=1` or `threads=2`, placed by its newest post the viewer can see. */
export interface FeedThread {
  /** The post, or its placeholder if it was deleted while it had replies. */
  post: Post;
  /** Its newest reply the viewer can see, after that reply's parent when the parent is another reply: 0 to 2. */
  replies: Post[];
  /** Whether other replies the viewer could see are behind it, for "Show more". */
  more: boolean;
  /**
   * `threads=2` only: the post's author's own replies continuing it, oldest first, up
   * to 20: their oldest reply to the post, then their oldest reply to that, and so on. Apps show them
   * with the post as one. `replies` and `behind` leave them out.
   */
  run?: Post[];
  /**
   * `threads=2` only: the replies the viewer can see that aren't shown, how many and whose (up to 5
   * fids, newest first), for faces and "N replies". With `threads=2`, `replies` holds every other reply
   * when there are one or two.
   */
  behind?: { count: number; fids: number[] };
}

export interface ThreadsPage {
  items: FeedThread[];
  /** As in FeedPage: always empty. */
  joins: FeedJoin[];
  next: string | null;
}

/**
 * A reply to one of your posts, a post that mentions you, with `quotes=1` a post that quotes yours, or
 * with `storyreplies=1` a reply to one of your stories.
 */
export interface PostActivity {
  kind: "reply" | "mention" | "quote" | "storyReply";
  post: Post;
  /**
   * For a reply, the post it answers; for a quote, your post it quotes; for a story reply, your story
   * while it's live, or null after. With its pictures and none of its other embeds.
   */
  parent: Post | null;
}

/**
 * Likes on one of your posts, with `likes=1`: one item a post, placed by its newest like. Your own like
 * and likes from people you muted don't count.
 */
export interface LikeActivity {
  kind: "like";
  /** The post that was liked, one of yours. */
  post: Post;
  /** For a reply, the post it answers, with its pictures and none of its other embeds. */
  parent: Post | null;
  /** The newest likers, newest first, up to 3. */
  likers: { fid: number; username: string }[];
  /** How many people liked it. */
  count: number;
  /** When the newest like was made. */
  time: number;
}

export type ActivityItem = PostActivity | LikeActivity;

export interface ActivityPage {
  items: ActivityItem[];
  next: string | null;
  /** With `joins=1`: who joined, newest first. Each join is on one page: the one whose items surround it. */
  joins?: FeedJoin[];
  /** With `browsers=1`, on the first page: the browsers signed in to your account in the last 30 days, newest first. */
  browsers?: BrowserNote[];
  /**
   * On the first page: the newest of Activity the member has had on screen on any device, by its time
   * (PUT /me/seen's `activity`), 0 before any device said. Anything after it is new. Left out by older servers.
   */
  seen?: number;
}

/**
 * A browser one of your devices signed in: "Chrome on Mac signed in", in Activity on every device.
 * A browser asking gets its own key too, and leaves it out.
 */
export interface BrowserNote {
  /** The browser's network key: what `DELETE /me/keys/{key}` signs out. */
  key: string;
  /** The name it was approved with. */
  label: string;
  /** When it was approved, in Unix seconds. */
  added: number;
  /** When it was signed out for good, or null while it can still sign in. */
  ended: number | null;
}

/** What `POST /errors` takes: one line, the request it came from, and the status, when there was one. */
export interface AppError {
  message: string;
  request?: string;
  status?: number;
}

export interface UploadedImage {
  id: string;
  url: string;
  width: number;
  height: number;
  thumbhash?: string;
}

export interface ProfileChange {
  displayName?: string;
  bio?: string;
  /** An uploaded image's ID, or "farcaster" (a kept token) for the picture an older deploy copied in, where there is one. */
  avatar?: string;
}

/** A link's preview, which the post's author's app read from the page and sends. `image` is an uploaded image's ID. */
export interface SentPreview extends LinkPreview {
  url: string;
}

