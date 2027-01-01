import "./chats.css";
import type { ComponentChildren } from "preact";
import { useEffect, useLayoutEffect, useRef, useState } from "preact/hooks";
import { navigate, nameOf, memberOf, myChats, readChats, readyChats, route } from "../app.ts";
import { newest, others, timerName } from "../lib/chats.ts";
import type { Chats, Line, Thread } from "../lib/chats.ts";
import { TIMERS } from "../../../src/protocol/chat-seal.ts";
import type { ChatFile, ChatWords } from "../../../src/protocol/chat-seal.ts";
import { ago } from "../lib/time.ts";
import { Avatar, Icon, Link, useApp } from "./bits.tsx";

/**
 * Chats in the web app (lib/chats.ts): the list, and the one that's open beside it. The same encrypted chats as
 * the iPhone app's. Recording voice messages, locks and backups are the iPhone's alone.
 */

/** A phone or tablet: no pointer to hover, so a tap shows a message's tools, and Return starts a new line. */
const touch = () => matchMedia("(hover: none)").matches;
const REACTIONS = ["❤️", "😂", "👍", "😮", "😢", "🔥"];
const list = (names: string[]) => (names.length < 3 ? names.join(" and ") : `${names.slice(0, -1).join(", ")}, and ${names.at(-1)}`);
const titleOf = (thread: Thread, you: number) => thread.name ?? list(others(thread, you).map(nameOf));
const clock = (time: number) => new Date(time * 1000).toLocaleTimeString(undefined, { hour: "numeric", minute: "2-digit" });
const who = (fid: number, you: number) => (fid === you ? "You" : nameOf(fid));

export function words(line: Line, you: number): string {
  if (line.notice) return `${who(line.fid, you)} ${line.text}`;
  if (line.unsent) return "Message unsent";
  if (line.kind === "photo") return line.text ? `Photo: ${line.text}` : "Photo";
  if (line.kind === "voice") return "Voice message";
  return `${line.kind === "event" ? "Event: " : line.kind === "poll" ? "Poll: " : ""}${line.text}`;
}

/** Words with their web addresses as links and **bold**. Built from parts, never from markup; a link always shows its real address. */
function Said({ text }: { text: string }) {
  return <>{text.split(/(https?:\/\/[^\s<>"]+[^\s<>".,!?;:)\]]|\*\*[^*\n]+\*\*)/g).map((part, at) =>
    at % 2 === 0 ? part : part.startsWith("**") ? <b>{part.slice(2, -2)}</b> : <a href={part} target="_blank" rel="noopener noreferrer">{part}</a>)}</>;
}

function Face({ thread, you, size = 32 }: { thread: Thread; you: number; size?: 24 | 32 }) {
  if (thread.picture) return <img class={`av s${size}`} src={`data:image/jpeg;base64,${thread.picture}`} alt="" width={size} height={size} />;
  const fid = others(thread, you)[0] ?? you;
  return <Avatar fid={fid} username={nameOf(fid)} src={memberOf(fid)?.avatar} size={size} />;
}

export function ChatsColumn() {
  const { path, network, offline, chatMoves } = useApp();
  const [starting, setStarting] = useState(false);
  const [ready, setReady] = useState(!!myChats());
  const open = route(path).chat;
  const chats = myChats();
  void chatMoves;
  useEffect(() => { void readyChats().then((made) => { setReady(!!made); void readChats(true); }); }, [network?.chats]);
  useEffect(() => { void chats?.show(open); return () => void chats?.show(null); }, [open, ready]);
  const thread = open ? chats?.thread(open) : undefined;
  return (
    <main class={`col chats${thread ? " has-open" : ""}`}>
      <div class="chat-list">
        <header class="head"><h1 class="title">Chats</h1><button class="btn small" disabled={!chats} onClick={() => setStarting(true)}>New chat</button></header>
        <div class="scroll">
          {!ready || !chats ? <p class="note meta">{offline ? "Chats need a connection to start." : "Getting your keys ready…"}</p> : <>
            {chats.waiting(chats.fid) ? <Warning action="It's mine" go={() => void chats.accept(chats.fid)}>A new device signed in as you. It can't read your chats until you say it's yours.</Warning> : null}
            {chats.problem && !thread ? <p class="note meta danger" role="alert">{chats.problem}</p> : null}
            {chats.threads.map((each) => <Row key={each.id} thread={each} you={chats.fid} current={each.id === open} />)}
            {!chats.threads.length ? <p class="note meta">No chats yet. Only the people in a chat can read it.</p> : null}
          </>}
        </div>
      </div>
      <section class="chat-open" aria-label="Chat">
        {chats && thread ? <Conversation key={thread.id} chats={chats} thread={thread} />
          : <div class="chat-none"><Icon name="lock" size={24} /><h2>End-to-end encrypted</h2><p>Messages are sealed in your browser for the people in each chat. Whoever runs the network can see who writes to whom and when, never what.</p><p>On the web you also rely on them to serve you this page unchanged. The iPhone app doesn't have that catch.</p></div>}
      </section>
      {starting && chats ? <NewChat chats={chats} close={() => setStarting(false)} /> : null}
    </main>
  );
}

function Row({ thread, you, current }: { thread: Thread; you: number; current: boolean }) {
  const last = newest(thread)!;
  const { now } = useApp();
  return (
    <Link class="item chat-row" href={`/chats/${thread.id}`} current={current}>
      <Face thread={thread} you={you} />
      <span class="stack"><span class="name clip">{titleOf(thread, you)}</span><span class={`meta clip${thread.unread ? " unread" : ""}`}>{last.fid === you && !last.notice ? "You: " : ""}{words(last, you)}</span></span>
      <span class="chat-side"><span class="meta">{ago(last.time, now)}</span>{thread.unread ? <span class="chat-count" aria-label={`${thread.unread} unread`}>{thread.unread > 99 ? "99+" : thread.unread}</span> : null}</span>
    </Link>
  );
}

const Warning = ({ children, action, go }: { children: ComponentChildren; action: string; go: () => void }) =>
  <div class="chat-warning" role="alert"><span class="grow">{children}</span><button class="btn out small" onClick={go}>{action}</button></div>;

/** A dialog over the page: Escape or a click outside closes it. */
function Sheet({ title, close, children }: { title: string; close: () => void; children: ComponentChildren }) {
  const dialog = useRef<HTMLDialogElement>(null);
  useEffect(() => { dialog.current?.showModal(); }, []);
  return (
    <dialog class="chat-sheet" ref={dialog} aria-label={title} onClose={close} onClick={(event) => event.target === dialog.current && dialog.current?.close()}>
      <div><header class="head"><h2 class="title">{title}</h2><button class="tap end" type="button" aria-label="Close" onClick={() => dialog.current?.close()}><Icon name="x" size={16} /></button></header>{children}</div>
    </dialog>
  );
}

function NewChat({ chats, close }: { chats: Chats; close: () => void }) {
  const { members } = useApp();
  const [picked, setPicked] = useState<number[]>([]);
  const [find, setFind] = useState("");
  const shown = members.filter((member) => member.fid !== chats.fid && `${member.username} ${member.displayName}`.toLowerCase().includes(find.trim().toLowerCase()));
  const start = async () => { const id = await chats.open(picked); close(); navigate(`/chats/${id}`); };
  return (
    <Sheet title={picked.length > 1 ? "New group" : "New chat"} close={close}>
      <div class="sheet-body">
        <input class="input" placeholder="Find someone" aria-label="Find someone" value={find} onInput={(event) => setFind(event.currentTarget.value)} />
        <div class="box sheet-list">
          {shown.map((member) => (
            <label class="item" key={member.fid}><Avatar fid={member.fid} username={member.username} src={member.avatar} size={24} /><span class="name grow clip">{member.username}</span>
              <input type="checkbox" checked={picked.includes(member.fid)} disabled={!picked.includes(member.fid) && picked.length >= 15}
                onChange={() => setPicked(picked.includes(member.fid) ? picked.filter((fid) => fid !== member.fid) : [...picked, member.fid])} /></label>
          ))}
          {!shown.length ? <p class="note meta">No one by that name.</p> : null}
        </div>
        <p class="meta">Who's in a chat never changes. A group with someone else in it is another chat.</p>
        <button class="btn start" disabled={!picked.length} onClick={() => void start()}>Start</button>
      </div>
    </Sheet>
  );
}

type Open = "poll" | "event" | "details" | null;

function Conversation({ chats, thread }: { chats: Chats; thread: Thread }) {
  const you = chats.fid;
  const [sheet, setSheet] = useState<Open>(null);
  const [replying, setReplying] = useState<Line | null>(null);
  const [editing, setEditing] = useState<Line | null>(null);
  const [lit, setLit] = useState("");
  /** The message tapped, whose tools show. */
  const [tapped, setTapped] = useState("");
  const scroll = useRef<HTMLDivElement>(null);
  const atEnd = useRef(true);
  const toEnd = () => { const box = scroll.current; if (box && atEnd.current) box.scrollTop = box.scrollHeight; };
  useLayoutEffect(toEnd, [thread.lines.length]);
  // A phone's keyboard takes half the height: the newest message stays above it.
  useEffect(() => {
    const sized = new ResizeObserver(toEnd);
    if (scroll.current) sized.observe(scroll.current);
    return () => sized.disconnect();
  }, []);
  const change = (rest: Omit<ChatWords, "v">) => void chats.change(thread.id, { v: 1, ...rest });
  const show = (id: string) => {
    document.getElementById(id)?.scrollIntoView({ block: "center" });
    setLit(id);
    setTimeout(() => setLit(""), 1500);
  };
  const pinned = thread.pin ? thread.lines.find((line) => line.id === thread.pin) : undefined;
  const people = others(thread, you);
  const verified = people.every((fid) => chats.verified(fid));
  return (
    <>
      <header class="head">
        <Link class="tap chat-back" href="/chats" label="All chats"><Icon name="back" size={16} /></Link>
        <Face thread={thread} you={you} size={24} /><h2 class="title grow clip">{titleOf(thread, you)}</h2>
        {verified ? <span class="chat-verified"><Icon name="check" size={16} />Verified</span> : null}
        <button class="btn out small" onClick={() => setSheet("details")}>Details</button>
      </header>
      {pinned ? <button class="chat-pin" onClick={() => show(pinned.id)}><Icon name="bookmark" size={16} /><span class="clip">{words(pinned, you)}</span></button> : null}
      <div class="scroll chat-lines" ref={scroll} onScroll={(event) => { const box = event.currentTarget; atEnd.current = box.scrollHeight - box.scrollTop - box.clientHeight < 40; }}>
        <p class="chat-lock"><Icon name="lock" size={12} />End-to-end encrypted</p>
        {thread.lines.map((line, at) => {
          const before = thread.lines[at - 1];
          if (line.notice) return <p class="chat-notice" key={line.id}>{words(line, you)}</p>;
          return <Bubble key={line.id} line={line} chats={chats} thread={thread} lit={lit === line.id} tools={tapped === line.id} tap={(on) => setTapped(on ? line.id : "")} named={line.fid !== you && thread.members.length > 2 && (before?.fid !== line.fid || !!before?.notice)}
            change={change} show={show} loaded={toEnd} reply={() => { setEditing(null); setReplying(line); }} edit={() => { setReplying(null); setEditing(line); }} />;
        })}
      </div>
      {chats.holding(thread).map((fid) => <Warning key={fid} action="Check" go={() => setSheet("details")}>{nameOf(fid)} has a new device. You verified them before, so nothing goes until you check.</Warning>)}
      {chats.problem ? <p class="chat-problem meta danger" role="alert">{chats.problem}</p> : null}
      <Writer key={editing?.id ?? "new"} chats={chats} thread={thread} replying={replying} editing={editing} done={() => { setReplying(null); setEditing(null); atEnd.current = true; }} add={setSheet} />
      {sheet === "poll" ? <NewPoll close={() => setSheet(null)} send={(text, options, many) => void chats.send(thread.id, { text, kind: "poll", options, ...(many ? { many } : {}) })} /> : null}
      {sheet === "event" ? <NewEvent close={() => setSheet(null)} send={(text, at, place) => void chats.send(thread.id, { text, kind: "event", at, ...(place ? { place } : {}) })} /> : null}
      {sheet === "details" ? <Details chats={chats} thread={thread} change={change} close={() => setSheet(null)} /> : null}
    </>
  );
}

function Bubble({ line, chats, thread, named, lit, tools, tap, change, show, reply, edit, loaded }: {
  line: Line; chats: Chats; thread: Thread; named: boolean; lit: boolean; tools: boolean; tap: (on: boolean) => void; change: (rest: Omit<ChatWords, "v">) => void; show: (id: string) => void; reply: () => void; edit: () => void; loaded: () => void;
}) {
  const you = chats.fid, yours = line.fid === you;
  const quoted = line.reply ? thread.lines.find((each) => each.id === line.reply) : undefined;
  const reactions = Object.entries(line.reactions);
  return (
    <article class={`chat-line${yours ? " yours" : ""}${lit ? " lit" : ""}${tools ? " tapped" : ""}`} id={line.id}
      onClick={(event) => { const on = event.target as Element; if (touch() && (on.closest(".chat-tools") || !on.closest("a, button, audio"))) tap(!tools && !on.closest(".chat-tools")); }}>
      {named ? <span class="meta strong">{nameOf(line.fid)}</span> : null}
      <div class="chat-hold">
        <div class={`bubble${line.state === "sending" ? " going" : ""}${line.unsent ? " unsent" : ""}`}>
          {line.reply ? <button class="chat-quote" disabled={!quoted} onClick={() => quoted && show(quoted.id)}>{quoted ? `${who(quoted.fid, you)}: ${words(quoted, you)}` : "An earlier message"}</button> : null}
          {line.file ? line.kind === "voice" ? <Voice chats={chats} file={line.file} /> : <Photo chats={chats} file={line.file} loaded={loaded} /> : null}
          {line.kind === "poll" ? <Poll line={line} you={you} vote={(picks) => change({ kind: "vote", text: "", target: line.id, picks })} />
            : line.kind === "event" ? <Event line={line} you={you} answer={(text) => change({ kind: "rsvp", text, target: line.id })} />
            : line.unsent ? <i>Message unsent</i> : line.text ? <p><Said text={line.text} /></p> : null}
        </div>
        {line.state === "sent" && !line.unsent ? (
          <div class="chat-tools" role="group" aria-label="Message">
            {REACTIONS.slice(0, 4).map((emoji) => <button key={emoji} aria-label={`React ${emoji}`} aria-pressed={line.reactions[you] === emoji} onClick={() => change({ kind: "reaction", text: line.reactions[you] === emoji ? "" : emoji, target: line.id })}>{emoji}</button>)}
            <button onClick={reply}>Reply</button>
            <button onClick={() => change({ kind: "pin", text: thread.pin === line.id ? "off" : "on", target: line.id })}>{thread.pin === line.id ? "Unpin" : "Pin"}</button>
            {yours && !line.kind ? <button onClick={edit}>Edit</button> : null}
            {yours ? <button class="danger" onClick={() => change({ kind: "unsend", text: "", target: line.id })}>Unsend</button> : null}
          </div>
        ) : null}
      </div>
      {reactions.length ? <span class="chat-reactions" title={reactions.map(([fid, emoji]) => `${who(Number(fid), you)} ${emoji}`).join(", ")}>{reactions.map(([, emoji]) => emoji).join(" ")}</span> : null}
      {line.state === "failed" ? <span class="meta danger">Not sent. <button class="strong" onClick={() => void chats.retry(thread.id, line.id)}>Try again</button> or <button class="strong" onClick={() => void chats.discard(thread.id, line.id)}>delete</button></span>
        : <span class="chat-time">{clock(line.time)}{line.edited ? " · Edited" : ""}</span>}
      {line.unconfirmed ? <span class="meta danger">From a device you haven't confirmed</span> : null}
    </article>
  );
}

function useFile(chats: Chats, file: ChatFile) {
  const [url, setURL] = useState<string | null | undefined>(undefined);
  useEffect(() => { let here = true; void chats.file(file).then((made) => here && setURL(made)); return () => { here = false; }; }, [file.hash, file.id]);
  return url;
}

function Photo({ chats, file, loaded }: { chats: Chats; file: ChatFile; loaded: () => void }) {
  const url = useFile(chats, file);
  const shape = Math.min(3, Math.max(1 / 3, (file.width ?? 1) / (file.height ?? 1)));
  if (url === null) return <p class="meta">This photo has gone from the network.</p>;
  return <a class="chat-photo" href={url} target="_blank" rel="noopener" style={{ aspectRatio: String(shape) }} aria-label="Open photo">{url ? <img src={url} alt="" onLoad={loaded} /> : null}</a>;
}

function Voice({ chats, file }: { chats: Chats; file: ChatFile }) {
  const url = useFile(chats, file);
  return url === null ? <p class="meta">This voice message has gone from the network.</p> : <audio controls preload="metadata" src={url} aria-label={`Voice message, ${Math.round(file.seconds ?? 0)} seconds`} />;
}

function Poll({ line, you, vote }: { line: Line; you: number; vote: (picks: number[]) => void }) {
  const votes = Object.entries(line.votes ?? {}), mine = line.votes?.[you] ?? [];
  const pick = (at: number) => vote((mine.includes(at) ? mine.filter((each) => each !== at) : line.many ? [...mine, at] : [at]).sort((a, b) => a - b));
  return (
    <div class="chat-poll"><p class="strong">{line.text}</p>
      {line.options!.map((option, at) => {
        const people = votes.filter(([, picks]) => picks.includes(at)).map(([fid]) => who(Number(fid), you));
        return <button key={option} aria-pressed={mine.includes(at)} title={people.length ? list(people) : undefined} onClick={() => pick(at)}>
          <span class="chat-fill" style={{ width: `${votes.length ? (people.length / votes.length) * 100 : 0}%` }} aria-hidden="true" /><span class="grow">{option}</span><span>{people.length}</span></button>;
      })}
      <span class="chat-small">{votes.length ? `${votes.length} voted` : "No votes yet"}{line.many ? " · Pick any" : ""}</span>
    </div>
  );
}

function Event({ line, you, answer }: { line: Line; you: number; answer: (text: string) => void }) {
  const { now } = useApp();
  const at = new Date(line.at! * 1000), answers = Object.entries(line.rsvps ?? {});
  return (
    <div class="chat-event"><p class="strong">{line.text}</p>
      <span>{at.toLocaleString(undefined, { weekday: "short", day: "numeric", month: "short", hour: "numeric", minute: "2-digit" })}{line.place ? ` · ${line.place}` : ""}</span>
      {([["yes", "Going"], ["maybe", "Maybe"], ["no", "Can't"]] as const).map(([key, title]) => { const people = answers.filter(([, said]) => said === key).map(([fid]) => who(Number(fid), you)); return people.length ? <span class="chat-small" key={key}>{title}: {list(people)}</span> : null; })}
      {line.at! > now ? <div class="chat-answers">{([["yes", "Yes"], ["maybe", "Maybe"], ["no", "No"]] as const).map(([key, title]) => <button key={key} aria-pressed={line.rsvps?.[you] === key} onClick={() => answer(key)}>{title}</button>)}</div> : null}
    </div>
  );
}

/** A photo as a fresh JPEG at most 2,048 across, so where it was taken and the rest of its details stay behind. */
async function fresh(file: File): Promise<{ data: Uint8Array; width: number; height: number }> {
  const image = await createImageBitmap(file);
  const scale = Math.min(1, 2048 / Math.max(image.width, image.height));
  const canvas = document.createElement("canvas");
  canvas.width = Math.max(1, Math.round(image.width * scale));
  canvas.height = Math.max(1, Math.round(image.height * scale));
  const ink = canvas.getContext("2d")!;
  ink.fillStyle = "#fff";
  ink.fillRect(0, 0, canvas.width, canvas.height);
  ink.drawImage(image, 0, 0, canvas.width, canvas.height);
  const blob = await new Promise<Blob | null>((done) => canvas.toBlob(done, "image/jpeg", 0.85));
  if (!blob) throw new Error("That picture couldn't be read.");
  return { data: new Uint8Array(await blob.arrayBuffer()), width: canvas.width, height: canvas.height };
}

/** What's typed in each chat and not sent, while this page is open. */
const drafts = new Map<string, string>();

function Writer({ chats, thread, replying, editing, done, add }: { chats: Chats; thread: Thread; replying: Line | null; editing: Line | null; done: () => void; add: (sheet: Open) => void }) {
  const [text, setText] = useState(editing?.text ?? drafts.get(thread.id) ?? "");
  const [problem, setProblem] = useState("");
  const field = useRef<HTMLTextAreaElement>(null), chooser = useRef<HTMLInputElement>(null);
  // Not as a chat opens on a phone, where the keyboard would cover it.
  useEffect(() => { if (!touch() || replying || editing) field.current?.focus(); }, [replying, editing]);
  useLayoutEffect(() => { const box = field.current; if (box) { box.style.height = "auto"; box.style.height = `${Math.min(box.scrollHeight, 160)}px`; } }, [text]);
  const typed = (next: string) => { setText(next); if (!editing) drafts.set(thread.id, next); };
  const go = () => {
    const said = text.trim();
    if (!said) return;
    if (editing) void chats.change(thread.id, { v: 1, kind: "edit", text: said, target: editing.id });
    else void chats.send(thread.id, { text: said, ...(replying ? { reply: replying.id } : {}) });
    if (!editing) typed("");
    done();
  };
  const photos = async (files: FileList | null) => {
    setProblem("");
    const caption = text.trim();
    let first = true;
    for (const file of [...(files ?? [])].slice(0, 10)) {
      try {
        const { data, ...size } = await fresh(file);
        await chats.attach(thread.id, data, { type: "image/jpeg", ...size }, "photo", first ? caption : "", first ? replying?.id : undefined);
        if (first) { typed(""); done(); }
        first = false;
      } catch { setProblem("That picture couldn't be read."); }
    }
    if (chooser.current) chooser.current.value = "";
  };
  return (
    <form class="chat-write" onSubmit={(event) => { event.preventDefault(); go(); }}>
      {replying || editing ? <div class="chat-over"><span class="clip grow">{editing ? "Editing" : `Replying to ${who(replying!.fid, chats.fid)}: ${words(replying!, chats.fid)}`}</span><button type="button" aria-label="Cancel" onClick={done}><Icon name="x" size={12} /></button></div> : null}
      {problem ? <p class="meta danger" role="alert">{problem}</p> : null}
      <textarea ref={field} rows={1} maxLength={4000} placeholder="Message" aria-label="Message" value={text} onInput={(event) => typed(event.currentTarget.value)}
        onPaste={(event) => { const files = event.clipboardData?.files; if (files?.length) { event.preventDefault(); void photos(files); } }}
        onKeyDown={(event) => { if (event.key === "Enter" && !event.shiftKey && !touch() && !event.isComposing) { event.preventDefault(); go(); } else if (event.key === "Escape") done(); }} />
      <div class="chat-bar">
        <input ref={chooser} class="hidden" type="file" accept="image/*" multiple tabIndex={-1} aria-hidden="true" onChange={(event) => void photos(event.currentTarget.files)} />
        {editing ? null : <><button type="button" class="tool" aria-label="Add photos" onClick={() => chooser.current?.click()}><Icon name="photo" size={16} /></button>
          <button type="button" class="tool" aria-label="Make a poll" onClick={() => add("poll")}><Icon name="poll" size={16} /></button>
          <button type="button" class="tool" aria-label="Plan an event" onClick={() => add("event")}><Icon name="calendar" size={16} /></button></>}
        {thread.timer ? <span class="chat-small">Disappears after {timerName(thread.timer)}</span> : null}
        <span class="grow" /><button class="btn small" disabled={!text.trim()}>{editing ? "Save" : "Send"}</button>
      </div>
    </form>
  );
}

function NewPoll({ close, send }: { close: () => void; send: (text: string, options: string[], many: boolean) => void }) {
  const [text, setText] = useState("");
  const [options, setOptions] = useState(["", ""]);
  const [many, setMany] = useState(false);
  const filled = options.map((option) => option.trim()).filter(Boolean);
  const good = text.trim() && filled.length >= 2 && new Set(filled).size === filled.length;
  return (
    <Sheet title="New poll" close={close}>
      <form class="sheet-body" onSubmit={(event) => { event.preventDefault(); if (good) { send(text, filled, many); close(); } }}>
        <input class="input" maxLength={300} placeholder="Ask something" aria-label="Question" value={text} onInput={(event) => setText(event.currentTarget.value)} />
        {options.map((option, at) => <input class="input" key={at} maxLength={80} placeholder={`Choice ${at + 1}`} aria-label={`Choice ${at + 1}`} value={option} onInput={(event) => setOptions(options.map((each, place) => (place === at ? event.currentTarget.value : each)))} />)}
        {options.length < 10 ? <button type="button" class="btn out small start" onClick={() => setOptions([...options, ""])}>Add a choice</button> : null}
        <label class="chat-check"><input type="checkbox" checked={many} onChange={() => setMany(!many)} />Pick more than one</label>
        <button class="btn start" disabled={!good}>Send poll</button>
      </form>
    </Sheet>
  );
}

function NewEvent({ close, send }: { close: () => void; send: (text: string, at: number, place: string) => void }) {
  const [text, setText] = useState(""), [when, setWhen] = useState(""), [place, setPlace] = useState("");
  const at = when ? Math.floor(new Date(when).getTime() / 1000) : 0;
  const good = text.trim() && at > Date.now() / 1000;
  return (
    <Sheet title="New event" close={close}>
      <form class="sheet-body" onSubmit={(event) => { event.preventDefault(); if (good) { send(text, at, place.trim()); close(); } }}>
        <label class="pair"><span class="meta strong">What</span><input class="input" maxLength={120} value={text} onInput={(event) => setText(event.currentTarget.value)} /></label>
        <label class="pair"><span class="meta strong">When</span><input class="input" type="datetime-local" value={when} onInput={(event) => setWhen(event.currentTarget.value)} /></label>
        <label class="pair"><span class="meta strong">Where (optional)</span><input class="input" maxLength={120} value={place} onInput={(event) => setPlace(event.currentTarget.value)} /></label>
        <button class="btn start" disabled={!good}>Send event</button>
      </form>
    </Sheet>
  );
}

function Details({ chats, thread, change, close }: { chats: Chats; thread: Thread; change: (rest: Omit<ChatWords, "v">) => void; close: () => void }) {
  const [name, setName] = useState(thread.name ?? "");
  return (
    <Sheet title="Chat details" close={close}>
      <div class="sheet-body">
        {thread.members.length > 2 ? <form class="chat-name" onSubmit={(event) => { event.preventDefault(); change({ kind: "group", text: name.trim(), ...(thread.picture ? { picture: thread.picture } : {}) }); }}>
          <label class="pair grow"><span class="meta strong">Group name</span><input class="input" maxLength={40} value={name} onInput={(event) => setName(event.currentTarget.value)} /></label>
          <button class="btn out" disabled={name.trim() === (thread.name ?? "")}>Save</button></form> : null}
        <label class="pair"><span class="meta strong">Disappearing messages</span>
          <select class="input" value={thread.timer ?? 0} onChange={(event) => change({ kind: "timer", text: "", ttl: Number(event.currentTarget.value) })}>{TIMERS.map((seconds) => <option key={seconds} value={seconds}>{timerName(seconds)}</option>)}</select></label>
        <h3 class="strong">Safety codes</h3>
        <p class="meta">Compare each code with the one they see, in person or on a call you trust. If they match, nobody has slipped a device in between you.</p>
        {others(thread, chats.fid).map((fid) => <Code key={fid} chats={chats} fid={fid} />)}
      </div>
    </Sheet>
  );
}

function Code({ chats, fid }: { chats: Chats; fid: number }) {
  const [code, setCode] = useState<{ digits: string; theirs: string[] } | null | undefined>(undefined);
  const [problem, setProblem] = useState("");
  useEffect(() => { chats.code(fid).then(setCode, () => setProblem("Couldn't read their devices. Check your connection.")); }, [fid]);
  const verified = chats.verified(fid);
  return (
    <div class="box chat-code"><div class="chat-who"><Avatar fid={fid} username={nameOf(fid)} src={memberOf(fid)?.avatar} size={24} /><span class="name grow clip">{nameOf(fid)}</span>{verified ? <span class="chat-verified"><Icon name="check" size={16} />Verified</span> : null}</div>
      {code ? <code>{code.digits}</code> : <p class="meta">{problem || (code === null ? "They haven't opened Chats yet." : "Loading…")}</p>}
      {code && !verified ? <div class="btns"><button class="btn small" onClick={() => void chats.verify(fid, code.theirs)}>The codes match</button>{chats.waiting(fid) ? <button class="btn out small" onClick={() => void chats.accept(fid)}>Accept the new device without checking</button> : null}</div> : null}
    </div>
  );
}
