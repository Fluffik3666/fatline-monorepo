import type { Store } from "./store.ts";

/** The network answered, and refused: its status, its code (docs/NETWORK.md, Errors), and its words. */
export class ApiError extends Error {
  readonly status: number;
  readonly code: string;
  /** A Fatline passkey was made or used and joining didn't work out: joins with it again (lib/fatline.ts). */
  readonly joinPass: string | undefined;

  constructor(status: number, body: unknown) {
    const fields = typeof body === "object" && body ? (body as { message?: unknown; code?: unknown; joinPass?: unknown }) : {};
    super(typeof fields.message === "string" ? fields.message : `The network answered ${status}.`);
    this.status = status;
    this.code = typeof fields.code === "string" ? fields.code : "";
    this.joinPass = typeof fields.joinPass === "string" ? fields.joinPass : undefined;
  }
}

/** The network couldn't be reached at all. */
export class Offline extends Error {
  constructor() {
    super("You're offline.");
  }
}

/** A read, and whether the network answered it just now or it's what this computer kept. */
export interface Read<T> {
  data: T;
  live: boolean;
}

type Send = (path: string, init: RequestInit) => Promise<Response>;

/**
 * Talks to this page's own network. Reads are kept with the version tag the network gave them, so
 * asking again costs one small answer ("nothing new"), and a read with no connection gives what was
 * kept. Everything is same-origin: the app is served by the network it reads.
 */
export class Api {
  token: string | undefined;
  private readonly store: Store;
  private readonly send: Send;
  // Keep the newest successful result only while reads of this path overlap.
  private forgotten = 0;
  private readonly reads = new Map<string, { active: number; started: number; latest?: { order: number; data: unknown } }>();

  constructor(store: Store, send: Send = (path, init) => fetch(`/api/v1${path}`, init)) {
    this.store = store;
    this.send = send;
  }

  /** Any request. Answers the status too, since signing in means something different at 200 and 202. */
  async request<T>(method: string, path: string, body?: unknown, headers: Record<string, string> = {}): Promise<{ status: number; data: T; etag: string | null }> {
    // Bytes go as they are: a signed message, or a picture, with the type its caller names.
    const raw = body instanceof Uint8Array || (typeof Blob !== "undefined" && body instanceof Blob);
    let response: Response;
    let text: string;
    try {
      response = await this.send(path, {
        method,
        cache: "no-store",
        headers: {
          ...(this.token ? { authorization: `Bearer ${this.token}` } : {}), ...(body === undefined || raw ? {} : { "content-type": "application/json" }), ...headers,
        },
        ...(body === undefined ? {} : { body: raw ? (body as BodyInit) : JSON.stringify(body) }),
      });
      text = response.status === 204 || response.status === 304 ? "" : await response.text();
    } catch {
      throw new Offline();
    }
    let data: unknown = null;
    try {
      data = text ? JSON.parse(text) : null;
    } catch {
      data = null;
    }
    if (response.status >= 400) throw new ApiError(response.status, data);
    return { status: response.status, data: data as T, etag: response.headers.get("etag") };
  }

  /** A GET whose answer is bytes, such as a chat's sealed file. Never kept here. */
  async bytes(path: string): Promise<Uint8Array> {
    let response: Response;
    try {
      response = await this.send(path, { method: "GET", cache: "no-store", headers: this.token ? { authorization: `Bearer ${this.token}` } : {} });
      if (response.ok) return new Uint8Array(await response.arrayBuffer());
    } catch {
      throw new Offline();
    }
    throw new ApiError(response.status, await response.json().catch(() => null));
  }

  /** Signing out: ends the session here, and an answer still on its way isn't kept when it lands. */
  forget() {
    this.token = undefined;
    this.forgotten++;
  }

  /** What this computer kept of a read, if anything. */
  async kept<T>(path: string): Promise<T | undefined> {
    return (await this.store.get<{ data: T }>(`read:${path}`))?.data;
  }

  /** A GET, asked with the kept answer's tag. Offline, the kept answer; with none kept, Offline is thrown. */
  async read<T>(path: string): Promise<Read<T>> {
    const group = this.reads.get(path) ?? { active: 0, started: 0 };
    this.reads.set(path, group);
    group.active++;
    const order = ++group.started;
    const key = `read:${path}`;
    const { forgotten } = this;
    try {
      const kept = await this.store.get<{ etag: string | null; data: T }>(key);
      const answer = await this.request<T>("GET", path, undefined, kept?.etag ? { "if-none-match": kept.etag } : {}).catch(async (error) => {
        if (error instanceof Offline) return null;
        // Gone from the network, so it goes from this computer too.
        if (kept && error instanceof ApiError && error.status === 404) await this.store.delete(key);
        throw error;
      });
      // A poll that predates a confirmed write can bring old data or a 304 for its old tag.
      // Neither may replace the newer result in storage or on screen.
      if (group.latest && order < group.latest.order) return { data: group.latest.data as T, live: true };
      if (!answer) {
        const fallback = group.latest ?? kept;
        if (!fallback) throw new Offline();
        return { data: fallback.data as T, live: false };
      }
      const current = answer.status === 304 && kept ? kept : { etag: answer.etag, data: answer.data };
      // A 304 normally needs no write, unless an overlapping read replaced its cached answer.
      const save = current !== kept || !!group.latest;
      group.latest = { order, data: current.data };
      if (save && forgotten === this.forgotten) await this.store.set(key, current);
      return { data: group.latest.data as T, live: true };
    } finally {
      if (--group.active === 0) this.reads.delete(path);
    }
  }
}
