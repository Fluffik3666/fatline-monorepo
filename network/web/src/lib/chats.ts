import type { ChatDevice, ChatKeys, ChatMessages } from "../../../src/protocol/api.ts";
import { base64, deviceIsGenuine, isLine, isSound, openFile, openMessage, rotated, safetyCode, sealFile, sealMessage } from "../../../src/protocol/chat-seal.ts";
import type { ChatFile, ChatKey, ChatKind, ChatWords } from "../../../src/protocol/chat-seal.ts";
import { chatID, chatKeyText, chatMembers } from "../../../src/protocol/chats.ts";
import { toHex } from "../../../src/protocol/protobuf.ts";
import { ApiError } from "./api.ts";
import type { Api } from "./api.ts";
import { signText } from "./keys.ts";
import type { Identity } from "./signin.ts";
import type { Store } from "./store.ts";

/**
 * Chats in the browser (docs/NETWORK.md, Chats), by the iPhone app's rules (NetworkChats.swift): what was sealed
 * for this browser is opened, checked and kept here, and what you say is sealed for each device of everyone in
 * the chat. Everything kept is one value, changed only by synchronous edits inside one IndexedDB transaction, so
 * two tabs can't lose each other's messages.
 */

export interface Line {
  id: string; fid: number; time: number; text: string; kind?: ChatKind; reply?: string; reactions: Record<number, string>;
  file?: ChatFile; at?: number; place?: string; rsvps?: Record<number, string>; options?: string[]; many?: boolean; votes?: Record<number, number[]>;
  ttl?: number; expires?: number; edited?: number; unsent?: true; state: "sent" | "sending" | "failed"; unconfirmed?: true; notice?: true;
}
export interface Thread { id: string; members: number[]; lines: Line[]; unread: number; name?: string; picture?: string; named?: number; timer?: number; timed?: number; pin?: string; pinned?: number }
/** The devices seen for someone, by device key: trusted, and new ones waiting for you to say they're theirs, or yours. */
export interface Person { devices: string[]; waiting: string[]; verified: boolean }
export interface Kept { cursor: number; threads: Thread[]; people: Record<number, Person> }

const MOST = 2000;
const empty = (): Kept => ({ cursor: 0, threads: [], people: {} });
export const newest = (thread: Thread) => thread.lines.at(-1);
export const others = (thread: Thread, you: number) => thread.members.filter((fid) => fid !== you);

// MARK: Edits, each on a fresh copy of what's kept

/** Takes the devices someone was seen with, as ChatTrust.saw: first seen, trusted; later ones are said aloud, and wait when they're yours or someone's you verified. */
export function saw(kept: Kept, fid: number, devices: string[], me: { fid: number; device: string | null }, now: number) {
  if (!devices.length) return;
  const person = (kept.people[fid] ??= { devices: [], waiting: [], verified: false });
  if (fid === me.fid && me.device && !person.devices.includes(me.device)) person.devices.push(me.device);
  const first = fid !== me.fid && !person.devices.length;
  const fresh = devices.filter((device) => !person.devices.includes(device) && !person.waiting.includes(device));
  if (!fresh.length) return;
  (person.verified || fid === me.fid ? person.waiting : person.devices).push(...fresh);
  if (first || fid === me.fid) return;
  for (const thread of kept.threads) if (thread.members.includes(fid)) add(thread, notice(fid, now, "has a new device"));
}

const notice = (fid: number, time: number, text: string): Line => ({ id: `notice-${crypto.randomUUID()}`, fid, time, text, reactions: {}, state: "sent", notice: true });
function add(thread: Thread, line: Line) {
  thread.lines.push(line);
  if (thread.lines.length > MOST) thread.lines.splice(0, thread.lines.length - MOST);
}

export function threadOf(kept: Kept, host: string, members: number[]): Thread {
  const sorted = chatMembers(members), id = chatID(host, sorted);
  let thread = kept.threads.find((each) => each.id === id);
  if (!thread) kept.threads.push((thread = { id, members: sorted, lines: [], unread: 0 }));
  return thread;
}

export const timerName = (seconds: number) => ({ 3600: "1 hour", 86400: "1 day", 604800: "1 week", 2419200: "4 weeks" })[seconds] ?? "Off";

/** What changes something already said, or the chat itself. Only its author takes a line back or edits it. */
export function apply(thread: Thread, words: ChatWords, fid: number, time: number) {
  if (words.kind === "group") {
    if (thread.members.length < 3 || time < (thread.named ?? 0)) return;
    const renamed = words.text !== (thread.name ?? "");
    thread.name = words.text || undefined;
    thread.picture = words.picture;
    thread.named = time;
    return add(thread, notice(fid, time, !renamed ? "changed the group's picture" : words.text ? `named the group “${words.text}”` : "took the group's name off"));
  }
  if (words.kind === "timer") {
    if (time < (thread.timed ?? 0)) return;
    thread.timer = words.ttl;
    thread.timed = time;
    return add(thread, notice(fid, time, words.ttl ? `set messages to disappear after ${timerName(words.ttl)}` : "turned disappearing messages off"));
  }
  const line = thread.lines.find((each) => each.id === words.target && !each.notice);
  if (!line) return;
  switch (words.kind) {
    case "pin":
      if (time < (thread.pinned ?? 0) || line.unsent) return;
      thread.pin = words.text === "on" ? line.id : undefined;
      thread.pinned = time;
      return add(thread, notice(fid, time, words.text === "on" ? "pinned a message" : "unpinned a message"));
    case "reaction":
      if (words.text) line.reactions[fid] = words.text; else delete line.reactions[fid];
      return;
    case "rsvp":
      if (line.kind === "event") (line.rsvps ??= {})[fid] = words.text;
      return;
    case "vote": {
      const picks = words.picks ?? [];
      if (!line.options || picks.some((pick) => pick >= line.options!.length) || (picks.length > 1 && !line.many)) return;
      const votes = (line.votes ??= {});
      if (picks.length) votes[fid] = picks; else delete votes[fid];
      return;
    }
    case "edit":
      if (line.fid !== fid || line.unsent || (line.kind && line.kind !== "photo") || time < (line.edited ?? 0)) return;
      line.text = words.text;
      line.edited = time;
      return;
    case "unsend": {
      if (line.fid !== fid) return;
      const { id, time: said, state, expires } = line;
      for (const key of Object.keys(line)) delete (line as unknown as Record<string, unknown>)[key];
      Object.assign(line, { id, fid, time: said, state, text: "", reactions: {}, unsent: true, ...(expires ? { expires } : {}) });
      if (thread.pin === id) thread.pin = undefined;
    }
  }
}

/** Takes out lines past their time. Answers whether there were any. */
export function tidy(kept: Kept, now: number): boolean {
  let any = false;
  for (const thread of kept.threads) {
    const left = thread.lines.filter((line) => !line.expires || line.expires > now);
    if (left.length === thread.lines.length) continue;
    any = true;
    thread.lines = left;
    thread.unread = Math.min(thread.unread, left.length);
  }
  return any;
}

const wordsOf = (line: Line): ChatWords => ({
  v: 1, kind: line.kind ?? "text", text: line.text, ...(line.reply ? { target: line.reply } : {}), ...(line.file ? { file: line.file } : {}), ...(line.at ? { at: line.at } : {}),
  ...(line.place ? { place: line.place } : {}), ...(line.ttl ? { ttl: line.ttl } : {}), ...(line.options ? { options: line.options } : {}), ...(line.many ? { many: true } : {}),
});
const newID = () => toHex(crypto.getRandomValues(new Uint8Array(16)));

export interface Door { api: Api; store: Store; identity: Identity; now?: () => number; onChange?: () => void }

export class Chats {
  kept: Kept = empty();
  problem = "";
  /** The chat on screen, whose new lines are read as they come. */
  onScreen: string | null = null;
  readonly fid: number;
  private readonly door: Door;
  private readonly key: string;
  private readonly device: string | null;
  private readonly now: () => number;
  private keys: ChatKey[] = [];
  private published = "";
  private syncing: Promise<void> | undefined;
  private sends: Promise<void> = Promise.resolve();
  private readonly tried = new Set<string>();
  private readonly pictures = new Map<string, Promise<string | null>>();

  constructor(door: Door) {
    this.door = door;
    this.fid = door.identity.fid;
    this.key = toHex(door.identity.network.publicKey);
    this.device = door.identity.device ? toHex(door.identity.device.publicKey) : null;
    this.now = door.now ?? (() => Math.floor(Date.now() / 1000));
  }

  private get host() { return this.door.identity.host; }
  isFor(identity: Identity) { return identity.fid === this.fid && toHex(identity.network.publicKey) === this.key; }
  get unread() { return this.kept.threads.reduce((total, thread) => total + thread.unread, 0); }
  get threads() { return this.kept.threads.filter((thread) => thread.lines.length).sort((a, b) => newest(b)!.time - newest(a)!.time); }
  thread(id: string) { return this.kept.threads.find((thread) => thread.id === id); }

  private async edit(change: (kept: Kept) => void) {
    this.kept = await this.door.store.update<Kept>("chats", (kept) => {
      const next = structuredClone(kept ?? empty());
      change(next);
      return next;
    });
    this.door.onChange?.();
  }

  async load() {
    // A line still going when the page closed never got its answer.
    await this.edit((kept) => {
      tidy(kept, this.now());
      for (const thread of kept.threads) for (const line of thread.lines) if (line.state === "sending" && line.time < this.now() - 60) line.state = "failed";
    });
  }

  // MARK: Reading

  sync(): Promise<void> {
    this.syncing ??= this.syncOnce().finally(() => (this.syncing = undefined));
    return this.syncing;
  }

  private async syncOnce() {
    try {
      // Another tab may have read since.
      this.kept = (await this.door.store.get<Kept>("chats")) ?? this.kept;
      if (tidy(structuredClone(this.kept), this.now())) await this.edit((kept) => void tidy(kept, this.now()));
      await this.publish();
      await this.read();
      this.say("");
    } catch (error) {
      this.say(error instanceof Error ? error.message : "Couldn't read your chats.");
    }
  }

  private say(problem: string) {
    this.problem = problem;
    this.door.onChange?.();
  }

  private async publish() {
    const now = this.now();
    // Kept before the network hears of it, under the network key it's for: a new one starts over.
    const held = await this.door.store.update<{ key: string; keys: ChatKey[] }>("chatKeys", (held) => {
      const turned = rotated(held?.key === this.key ? held.keys : [], now);
      return turned.isNew || turned.keys.length !== held?.keys.length ? { key: this.key, keys: turned.keys } : held!;
    });
    this.keys = held.keys;
    const mine = this.keys[0]!, name = toHex(mine.publicKey.subarray(0, 32));
    if (this.published === name) return;
    const signature = await signText(this.door.identity.network, chatKeyText(this.host, this.fid, this.key, mine.publicKey, now));
    await this.door.api.request("PUT", "/chats/key", { chat: base64(mine.publicKey).replaceAll("+", "-").replaceAll("/", "_").replace(/=+$/, ""), issued: now, signature });
    this.published = name;
  }

  private async read() {
    for (;;) {
      const after = this.kept.cursor;
      const { data: page } = await this.door.api.request<ChatMessages>("GET", `/chats/messages?after=${after}`);
      if (!page.messages.length) return;
      // Someone's devices all together, before a message names one alone as their first.
      const strangers = [...new Set(page.messages.map((message) => message.fid))].filter((fid) => !this.kept.people[fid]).slice(0, 16);
      if (strangers.length) await this.devices(strangers);
      const opened: { message: ChatMessages["messages"][number]; words: ChatWords }[] = [];
      for (const message of page.messages) {
        const words = await openMessage(message, { host: this.host, fid: this.fid, key: this.key, keys: this.keys });
        // One that doesn't check out is dropped: anything shown for it would be the network's word.
        if (words) opened.push({ message, words });
      }
      const now = this.now(), last = Math.max(...page.messages.map((message) => message.seq));
      await this.edit((kept) => {
        for (const { message, words } of opened) this.take(kept, message, words, now);
        kept.cursor = Math.max(kept.cursor, last);
      });
      if (!page.more || last <= after) return;
    }
  }

  private take(kept: Kept, message: ChatMessages["messages"][number], words: ChatWords, now: number) {
    const thread = threadOf(kept, this.host, message.members);
    // Not from this browser itself: one a phone signed in was approved by the phone's device, which isn't news.
    if (message.key !== this.key) saw(kept, message.fid, [message.sender.deviceKey], { fid: this.fid, device: this.device }, now);
    const trusted = message.key === this.key || !!kept.people[message.fid]?.devices.includes(message.sender.deviceKey);
    if (!isLine(words.kind)) {
      // From a device that may not be theirs, a change to what they said is worth nothing.
      if (trusted) apply(thread, words, message.fid, message.time);
      return;
    }
    const known = thread.lines.find((line) => line.id === message.id);
    if (known) {
      if (known.fid === message.fid) known.state = "sent";
      return;
    }
    const expires = words.ttl ? message.time + words.ttl : undefined;
    if (expires && expires <= now) return;
    add(thread, {
      id: message.id, fid: message.fid, time: message.time, text: words.text, reactions: {}, state: "sent", ...(words.kind === "text" ? {} : { kind: words.kind }),
      ...(words.target ? { reply: words.target } : {}), ...(words.file ? { file: words.file } : {}), ...(words.at ? { at: words.at } : {}), ...(words.place ? { place: words.place } : {}),
      ...(words.ttl ? { ttl: words.ttl, expires } : {}), ...(words.options ? { options: words.options } : {}), ...(words.many ? { many: true } : {}), ...(trusted ? {} : { unconfirmed: true as const }),
    });
    if (message.fid !== this.fid && this.onScreen !== thread.id) thread.unread++;
  }

  /** The chat is on screen, or none is. */
  async show(id: string | null) {
    this.onScreen = id;
    if (id && this.thread(id)?.unread) await this.edit((kept) => { const thread = kept.threads.find((each) => each.id === id); if (thread) thread.unread = 0; });
  }

  // MARK: Who's who

  private async devices(fids: number[]): Promise<Map<number, ChatDevice[]>> {
    const { data } = await this.door.api.request<ChatKeys>("GET", `/chats/keys?fids=${fids.join(",")}`);
    const genuine = new Map(fids.map((fid) => [fid, (data.members.find((member) => member.fid === fid)?.devices ?? []).filter((device) => deviceIsGenuine(device, this.host, fid))]));
    await this.edit((kept) => {
      for (const [fid, devices] of genuine) saw(kept, fid, [...new Set(devices.filter((device) => device.key !== this.key || this.device).map((device) => device.deviceKey))], { fid: this.fid, device: this.device }, this.now());
    });
    return genuine;
  }

  private trusts(device: ChatDevice, fid: number) { return device.key === this.key || !!this.kept.people[fid]?.devices.includes(device.deviceKey); }
  waiting(fid: number) { return this.kept.people[fid]?.waiting.length ?? 0; }
  verified(fid: number) { const person = this.kept.people[fid]; return !!person?.verified && !person.waiting.length; }
  /** People you verified whose new devices hold a chat up. */
  holding(thread: Thread) { return others(thread, this.fid).filter((fid) => this.waiting(fid)); }

  accept(fid: number) {
    return this.edit((kept) => {
      const person = kept.people[fid];
      if (!person) return;
      person.devices.push(...person.waiting);
      person.waiting = [];
      if (fid !== this.fid) person.verified = false;
    });
  }

  /** The code you and someone compare, and the devices of theirs it covers; null when either has none that reads chats. */
  async code(fid: number): Promise<{ digits: string; theirs: string[] } | null> {
    await this.publish();
    const listed = await this.devices([this.fid, fid]);
    const yours = (listed.get(this.fid) ?? []).filter((device) => this.trusts(device, this.fid)).map((device) => device.deviceKey);
    const theirs = [...new Set((listed.get(fid) ?? []).map((device) => device.deviceKey))];
    return yours.length && theirs.length ? { digits: safetyCode(this.host, { fid: this.fid, devices: yours }, { fid, devices: theirs }), theirs } : null;
  }

  /** You compared codes and they match: the devices that code covered are theirs, and no others. */
  verify(fid: number, theirs: string[]) { return this.edit((kept) => void (kept.people[fid] = { devices: theirs, waiting: [], verified: true })); }

  // MARK: Saying

  async open(fids: number[]): Promise<string> {
    let id = "";
    await this.edit((kept) => void (id = threadOf(kept, this.host, [...fids, this.fid]).id));
    return id;
  }

  async send(chat: string, said: Partial<Line> & { text: string }) {
    const now = this.now();
    const line: Line = { ...said, id: newID(), fid: this.fid, time: now, text: said.text.trim(), reactions: {}, state: "sending" };
    const ttl = this.thread(chat)?.timer;
    if (ttl) Object.assign(line, { ttl, expires: now + ttl });
    const words = wordsOf(line);
    // A file has no ID until it's gone up, and nothing else about it can be wrong: it was sealed here.
    if (!isSound(words.file ? { ...words, file: { ...words.file, id: "A".repeat(22) } } : words)) return;
    await this.edit((kept) => { const thread = kept.threads.find((each) => each.id === chat); if (thread) add(thread, line); });
    if (line.kind === "event") await this.change(chat, { v: 1, kind: "rsvp", text: "yes", target: line.id }, this.queue(words, line.id, chat));
    else await this.queue(words, line.id, chat);
  }

  async attach(chat: string, data: Uint8Array, file: Omit<ChatFile, "id" | "key" | "hash">, kind: "photo", text: string, reply?: string) {
    const { key, hash, sealed } = await sealFile(data);
    await this.door.store.set(`chatfile:${hash}`, sealed);
    await this.send(chat, { text, kind, file: { id: "", key, hash, ...file }, ...(reply ? { reply } : {}) });
  }

  /** Something that isn't a line: done here at once, and told to the rest without a notification. */
  async change(chat: string, words: ChatWords, after: Promise<void> = Promise.resolve()) {
    if (!isSound(words)) return;
    await this.edit((kept) => { const thread = kept.threads.find((each) => each.id === chat); if (thread) apply(thread, words, this.fid, this.now()); });
    await after;
    await this.queue(words, newID(), chat);
  }

  async retry(chat: string, id: string) {
    const line = this.thread(chat)?.lines.find((each) => each.id === id && each.state === "failed");
    if (!line) return;
    await this.mark(chat, id, "sending");
    await this.queue(wordsOf(line), id, chat);
  }

  discard(chat: string, id: string) {
    return this.edit((kept) => { const thread = kept.threads.find((each) => each.id === chat); if (thread) thread.lines = thread.lines.filter((line) => line.id !== id || line.state !== "failed"); });
  }

  private mark(chat: string, id: string, state: Line["state"]) {
    return this.edit((kept) => { const line = kept.threads.find((each) => each.id === chat)?.lines.find((each) => each.id === id); if (line) line.state = state; });
  }

  /** One at a time, so lines arrive in the order they were said. */
  private queue(words: ChatWords, id: string, chat: string): Promise<void> {
    return (this.sends = this.sends.then(async () => {
      try {
        await this.go(words, id, chat);
        await this.mark(chat, id, "sent");
        this.say("");
      } catch (error) {
        await this.mark(chat, id, "failed");
        this.say(error instanceof Error ? error.message : "Not sent.");
      }
    }));
  }

  private async go(words: ChatWords, id: string, chat: string) {
    const thread = this.thread(chat);
    if (!thread) return;
    await this.publish();
    // Asked for each time: someone's new phone gets the next message, and one they signed out doesn't.
    const listed = await this.devices(thread.members);
    if (this.holding(thread).length) throw new Error("Not sent. Someone here has a new device. Check their safety code first.");
    const devices = [...listed].flatMap(([fid, each]) => each.filter((device) => this.trusts(device, fid)));
    if (![...listed].some(([fid, each]) => fid !== this.fid && each.length)) throw new Error("Not sent. Nobody else here can read chats yet. They need to open Chats once.");
    const keep = isLine(words.kind) && words.ttl ? words.ttl : undefined;
    if (words.file && !words.file.id) {
      const sealed = await this.door.store.get<Uint8Array>(`chatfile:${words.file.hash}`);
      if (!sealed) throw new Error("Not sent. That picture isn't in this browser any more.");
      const { data } = await this.door.api.request<{ id: string }>("POST", `/chats/files${keep ? `?keep=${keep}` : ""}`, sealed, { "content-type": "application/octet-stream" });
      words = { ...words, file: { ...words.file, id: data.id } };
      await this.edit((kept) => { const line = kept.threads.find((each) => each.id === chat)?.lines.find((each) => each.id === id); if (line?.file) line.file.id = data.id; });
    }
    const body = await sealMessage(words, {
      id, host: this.host, members: thread.members, fid: this.fid, key: this.key, now: this.now(), devices, sign: (text) => signText(this.door.identity.network, text),
    });
    await this.door.api.request("POST", "/chats/messages", { ...body, ...(isLine(words.kind) ? {} : { quiet: true }), ...(keep ? { keep } : {}) });
  }

  // MARK: Files

  /** A file as a page can show it, from this browser or the network, opened and checked. Null once it's gone. */
  file(file: ChatFile): Promise<string | null> {
    let made = this.pictures.get(file.hash);
    if (!made) this.pictures.set(file.hash, (made = this.load1(file).catch(() => null)));
    return made;
  }

  private async load1(file: ChatFile): Promise<string | null> {
    let sealed = await this.door.store.get<Uint8Array>(`chatfile:${file.hash}`);
    if (!sealed) {
      if (!file.id || this.tried.has(file.hash)) return null;
      this.tried.add(file.hash);
      sealed = await this.door.api.bytes(`/chats/files/${file.id}`).catch((error) => {
        if (!(error instanceof ApiError)) { this.tried.delete(file.hash); this.pictures.delete(file.hash); }
        return undefined;
      });
    }
    const data = sealed && (await openFile(sealed, file));
    if (!sealed || !data) return null;
    await this.door.store.set(`chatfile:${file.hash}`, sealed);
    return URL.createObjectURL(new Blob([data as Uint8Array<ArrayBuffer>], { type: file.type }));
  }
}
