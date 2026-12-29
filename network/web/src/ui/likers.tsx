import { useEffect, useState } from "preact/hooks";
import type { PostLikers } from "../../../src/protocol/api.ts";
import { likers } from "../app.ts";
import { Avatar, Icon } from "./bits.tsx";

/** Who liked a post, newest first, each with a heart, whatever reaction an older app sent. */
export default function Likers({ hash, close }: { hash: string; close: () => void }) {
  const [rows, setRows] = useState<PostLikers["likers"]>([]);
  const [cursor, next] = useState<string | null>();
  const [failure, error] = useState("");
  const [busy, load] = useState(false);
  async function read() {
    load(true);
    error("");
    try {
      const page = await likers(hash, cursor ?? undefined);
      setRows(old => [...old, ...page.likers]);
      next(page.next);
    } catch { error("Couldn’t load likes."); }
    finally { load(false); }
  }
  useEffect(() => { void read(); }, []);
  return <div class="sheet-back" onClick={e => { if (e.target === e.currentTarget) close(); }}>
    <div class="sheet" role="dialog" aria-modal="true" aria-label="Likes" tabIndex={-1}
      ref={el => el?.focus()} onKeyDown={e => { if (e.key === "Escape") close(); }}>
      <header class="head"><h2 class="title">Likes</h2><button class="tap end" aria-label="Close" onClick={close}><Icon name="x"/></button></header>
      <div class="scroll sheet-body"><div>
        {rows.map(r => <div class="voter-row" key={r.fid}>
          <Avatar fid={r.fid} src={r.avatar} username={r.username} size={32}/><b class="grow clip">{r.username}</b>
          <Icon name="heart" size={18} filled />
        </div>)}
        {busy ? "Loading…" : failure ? <button class="strong" onClick={read}>{failure} Retry</button>
          : cursor ? <button class="strong" onClick={read}>More</button> : !rows.length ? "No likes to show." : null}
      </div></div>
    </div>
  </div>;
}
