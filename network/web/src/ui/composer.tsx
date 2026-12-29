import { useEffect, useRef, useState } from "preact/hooks";
import type { Post } from "../../../src/protocol/api.ts";
import { loadDraft, nameOf, post, saveDraft, set, state, upload } from "../app.ts";
import { cleanOption } from "../lib/poll.ts";
import type { Picture } from "../lib/write.ts";
import { Avatar, Icon } from "./bits.tsx";

const OPTION_PLACEHOLDERS = ["Option 1", "Option 2", "Option 3, if you like", "Option 4, if you like"] as const;

/** MAX_CHARACTERS in src/protocol/text.ts, copied so the feed loads without it. */
const MAX_CHARACTERS = 1024;
const MAX_PICTURES = 10;
const graphemes = new Intl.Segmenter(undefined, { granularity: "grapheme" });
/** A post's length as the network counts it: by what reads as one character. */
const count = (text: string) => [...graphemes.segment(text.trim())].length;
/** The @name being typed just before the cursor, if any. */
const mentionBefore = (text: string, cursor: number) => /(?:^|\s)@([A-Za-z0-9.-]*)$/.exec(text.slice(0, cursor))?.[1] ?? null;

/**
 * Where a post or a reply is written. The feed's sits at the top of the column, and a reply's in a
 * glass card under the post it answers. The draft is kept on this computer as it's typed. Pictures
 * come from the button, the clipboard, or a drop, and upload as they're added. ⌘ Return sends.
 */
export function Composer({ parent, card }: { parent?: Post; card?: boolean }) {
  const key = parent?.hash ?? "home";
  const [text, setText] = useState("");
  const [pictures, setPictures] = useState<Picture[]>([]);
  const [uploading, setUploading] = useState(0);
  const [pollOn, setPollOn] = useState(false);
  const [options, setOptions] = useState<string[]>(["", "", "", ""]);
  const [problem, setProblem] = useState("");
  const [cursor, setCursor] = useState(0);
  const field = useRef<HTMLTextAreaElement>(null);
  const picker = useRef<HTMLInputElement>(null);
  const optionFields = useRef<(HTMLInputElement | null)[]>([]);

  // The pane mounts a fresh composer per reply target. Never replace typing with
  // a late IndexedDB read, or delete newer edits when signing finishes.
  const edits = useRef(0);
  useEffect(() => {
    let current = true;
    void loadDraft(key).then((kept) => { if (current && !edits.current) setText(kept); });
    return () => void (current = false);
  }, [key]);
  // Reply, clicked on this post, gives its field the cursor once it shows (`replyTo`).
  const asked = state.compose === key;
  useEffect(() => {
    if (!asked) return;
    field.current?.focus();
    set({ compose: null });
  }, [asked]);
  // The field grows with what's typed, up to a third of the window.
  useEffect(() => {
    const area = field.current;
    if (!area) return;
    area.style.height = "auto";
    area.style.height = `${Math.min(area.scrollHeight, Math.round(innerHeight / 3))}px`;
  }, [text]);

  const typed = (value: string, at: number) => {
    edits.current++;
    setText(value);
    setCursor(at);
    saveDraft(key, value);
  };
  const canPoll = !parent && Boolean(state.network?.polls);
  const filled = options.map((each) => each.trim()).filter(Boolean);
  const fullText = pollOn && filled.length
    ? `${text.trim()}\n\n${filled.map((each, i) => `${i + 1}. ${each}`).join("\n")}`
    : text;
  const length = count(fullText);
  // As many as the network takes: none on one deployed without a place to keep them.
  const limit = Math.min(state.network?.maxPictures ?? MAX_PICTURES, MAX_PICTURES);
  // Open also while a poll is on or there's something to say about a picture that didn't upload.
  const open = text !== "" || pictures.length > 0 || uploading > 0 || problem !== "" || pollOn;
  const ready = pollOn
    ? text.trim() !== "" && options[0]!.trim() !== "" && options[1]!.trim() !== "" && length <= MAX_CHARACTERS
    : (length > 0 || pictures.length > 0) && length <= MAX_CHARACTERS && uploading === 0;
  const prefix = mentionBefore(text, cursor);
  const suggestions = prefix === null ? [] : state.members.filter((member) => member.fid !== state.fid && member.username.toLowerCase().startsWith(prefix.toLowerCase())).slice(0, 5);

  const pick = (username: string) => {
    const before = text.slice(0, cursor).replace(/@[A-Za-z0-9.-]*$/, `@${username} `);
    typed(before + text.slice(cursor), before.length);
    field.current?.focus();
  };
  const add = async (files: File[]) => {
    if (pollOn) return;
    setProblem("");
    for (const file of files.filter((each) => each.type.startsWith("image/")).slice(0, Math.max(limit - pictures.length, 0))) {
      setUploading((n) => n + 1);
      try {
        const picture = await upload(file);
        setPictures((list) => (list.length < limit ? [...list, picture] : list));
      } catch (error) {
        setProblem(error instanceof Error ? error.message : "That picture didn't upload.");
      }
      setUploading((n) => n - 1);
    }
  };
  const send = async () => {
    if (!ready) return;
    // Cleared only once it's signed and kept, so nothing typed is lost to an error.
    const revision = edits.current;
    const [sent, withPictures, withPoll] = [text, pictures, pollOn ? filled : undefined];
    if (!(await post(sent, withPoll ? [] : withPictures, parent, withPoll))) return;
    if (edits.current === revision) {
      edits.current++;
      setText("");
      saveDraft(key, "");
    }
    setPictures((now) => (now === withPictures ? [] : now));
    if (withPoll) {
      setPollOn(false);
      setOptions(["", "", "", ""]);
    }
  };
  const setOption = (index: number, raw: string) => {
    const cleaned = cleanOption(raw);
    setOptions((list) => list.map((each, i) => (i === index ? cleaned : each)));
  };
  const optionKeyed = (index: number, event: KeyboardEvent) => {
    if (event.key === "Enter" && (event.metaKey || event.ctrlKey)) return (event.preventDefault(), void send());
    if (event.key === "Enter") {
      event.preventDefault();
      if (index < OPTION_PLACEHOLDERS.length - 1) optionFields.current[index + 1]?.focus();
    }
  };
  const keyed = (event: KeyboardEvent) => {
    if (event.key === "Enter" && (event.metaKey || event.ctrlKey)) return (event.preventDefault(), void send());
    if ((event.key === "Tab" || event.key === "Enter") && suggestions.length) return (event.preventDefault(), pick(suggestions[0]!.username));
  };

  return (
    <form class={`composer${card ? " card-form" : ""}${open ? " open" : ""}`} onSubmit={(event) => (event.preventDefault(), void send())}
      onDragOver={(event) => event.preventDefault()} onDrop={(event) => (event.preventDefault(), void add([...(event.dataTransfer?.files ?? [])]))}>
      {card ? null : <Avatar fid={state.fid} />}
      {/* A reply's own pane answers that reply, never the post above it, and says so. */}
      {card && parent?.parent && !parent.deleted ? <span class="meta replying">Replying to <b>{nameOf(parent.fid)}</b></span> : null}
      <label class="hidden" for={`write-${key}`}>{parent ? "Reply" : "Post"}</label>
      <textarea id={`write-${key}`} ref={field} class="write" rows={1} placeholder={pollOn ? "Ask a question…" : parent ? "Post your reply" : "Write a post…"} value={text}
        onInput={(event) => typed(event.currentTarget.value, event.currentTarget.selectionStart ?? event.currentTarget.value.length)}
        onKeyUp={(event) => setCursor(event.currentTarget.selectionStart ?? 0)} onClick={(event) => setCursor(event.currentTarget.selectionStart ?? 0)}
        onKeyDown={keyed} onPaste={(event) => { if (pollOn) return; const files = [...(event.clipboardData?.files ?? [])]; if (files.length) { event.preventDefault(); void add(files); } }} />
      {suggestions.length ? (
        <div class="suggest" role="listbox" aria-label="People">
          {suggestions.map((member, index) => (
            <button type="button" role="option" aria-selected={index === 0} onClick={() => pick(member.username)}>
              <Avatar fid={member.fid} username={member.username} src={member.avatar} size={24} /><span class="name grow clip">{member.username}</span><span class="meta clip">{member.displayName}</span>
            </button>
          ))}
        </div>
      ) : null}
      {pollOn ? (
        <div class="poll-fields">
          {OPTION_PLACEHOLDERS.map((placeholder, index) => (
            <input
              key={index}
              ref={(element) => { optionFields.current[index] = element; }}
              type="text"
              class="poll-option"
              placeholder={placeholder}
              aria-label={placeholder}
              value={options[index]}
              onInput={(event) => setOption(index, event.currentTarget.value)}
              onKeyDown={(event) => optionKeyed(index, event)}
            />
          ))}
        </div>
      ) : null}
      {!pollOn && (pictures.length || uploading) ? (
        <div class="thumbs">
          {pictures.map((picture) => (
            <span class="thumb">
              <img src={picture.preview} alt="" />
              <button type="button" class="tap" aria-label="Remove picture" onClick={() => setPictures((list) => list.filter((each) => each !== picture))}><span class="dot"><Icon name="x" size={12} bold /></span></button>
            </span>
          ))}
          {/* A reply's 64 square has no room for the words: a spinner there, the words for screen readers. */}
          {uploading ? <span class="thumb meta" role="status">{card ? <><span class="spin" aria-hidden="true" /><span class="hidden">Uploading…</span></> : "Uploading…"}</span> : null}
        </div>
      ) : null}
      <div class="tools">
        <input ref={picker} class="hidden" type="file" accept="image/jpeg,image/png,image/gif" multiple tabIndex={-1} aria-hidden="true"
          onChange={(event) => { void add([...(event.currentTarget.files ?? [])]); event.currentTarget.value = ""; }} />
        {limit > 0 || canPoll ? (
          <span class="tool-icons start">
            {limit > 0 ? <button type="button" class="tap" aria-label="Add pictures" disabled={pollOn || pictures.length >= limit} onClick={() => picker.current?.click()}><Icon name="photo" size={20} /></button> : null}
            {canPoll ? (
              <button type="button" class={`tap${pollOn ? " lit" : ""}`} aria-label={pollOn ? "Remove poll" : "Add poll"} aria-pressed={pollOn} disabled={!pollOn && (pictures.length > 0 || uploading > 0)}
                onClick={() => setPollOn((on) => !on)}><Icon name="poll" size={20} /></button>
            ) : null}
          </span>
        ) : null}
        {open ? <span class={`meta grow${problem ? " danger" : ""}`} role={problem ? "alert" : undefined}>{problem || (card ? "" : pollOn ? "⌘ Return posts." : limit > 0 ? "Paste or drop pictures. ⌘ Return posts." : "⌘ Return posts.")}</span> : null}
        {open ? <span class={`meta${length > MAX_CHARACTERS ? " danger" : ""}`}>{length} / {MAX_CHARACTERS}</span> : null}
        <button class="btn small" disabled={!ready}>{parent ? "Reply" : "Post"}</button>
      </div>
    </form>
  );
}
