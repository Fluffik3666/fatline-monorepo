/**
 * A second open of a thread can follow the first before the edge cache has even
 * finished its put. Keep only completed JSON, never a request, stream or promise.
 * The caller checks the session and recomputes the viewer-specific tag in D1 first.
 * FIFO, at most 1 MiB of payload per isolate. Times are Unix seconds.
 */
export class RecentThreads {
  private entries = new Map<string, { body: Uint8Array; expires: number }>();

  get(key: string, now: number) {
    const entry = this.entries.get(key);
    if (!entry) return;
    if (entry.expires > now) return entry.body;
    this.entries.delete(key);
  }

  clear() {
    this.entries.clear();
  }

  encode(key: string, text: string, now: number) {
    const body = new TextEncoder().encode(text);
    if (body.byteLength > 256 * 1024) return body;
    this.entries.delete(key);
    if (this.entries.size >= 4) this.entries.delete(this.entries.keys().next().value!);
    this.entries.set(key, { body, expires: now + 15 });
    return body;
  }
}
