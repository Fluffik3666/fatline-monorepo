import type { Store } from "./store.ts";

/** A new save goes first. Undoing a removal puts it back before its old neighbor, or last. */
export type BookmarkEdit = { hash: string; add: boolean; before?: string | null };

export function editSaved(rows: string[], { hash, add, before }: BookmarkEdit) {
  const index = rows.indexOf(hash);
  if (add === (index >= 0)) return { saved: rows, undo: undefined };
  const saved = rows.slice();
  if (add) {
    const at = before === undefined ? 0 : before === null ? -1 : rows.indexOf(before);
    saved.splice(at < 0 ? saved.length : at, 0, hash);
  } else {
    saved.splice(index, 1);
  }
  return { saved, undo: { hash, add: !add, before: add ? undefined : rows[index + 1] ?? null } };
}

/** Apply the intended change to the latest list, including saves made in other tabs. */
export async function saveBookmark(store: Store, key: string, edit: BookmarkEdit) {
  let undo: BookmarkEdit | undefined;
  const saved = await store.update<string[]>(key, (rows = []) => {
    const change = editSaved(rows, edit);
    undo = change.undo;
    return change.saved;
  });
  return { saved, undo };
}
