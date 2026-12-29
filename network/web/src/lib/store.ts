/** What the app keeps on this computer: its keys, its session, and the last answers it read. One key, one value. */
export interface Store {
  get<T>(key: string): Promise<T | undefined>;
  set(key: string, value: unknown): Promise<void>;
  /** Read and replace one value atomically, even between tabs. The edit must be synchronous. */
  update<T>(key: string, edit: (value: T | undefined) => T): Promise<T>;
  delete(key: string): Promise<void>;
  clear(): Promise<void>;
}

/** For tests, and for a browser that refuses IndexedDB, where the app works but forgets on reload. */
export function memoryStore(): Store {
  const map = new Map<string, unknown>();
  return {
    get: async <T>(key: string) => map.get(key) as T | undefined,
    set: async (key, value) => void map.set(key, value),
    update: async <T>(key: string, edit: (value: T | undefined) => T) => {
      const next = edit(map.get(key) as T | undefined);
      map.set(key, next);
      return next;
    },
    delete: async (key) => void map.delete(key),
    clear: async () => map.clear(),
  };
}

/** The browser dropped the connection (Safari does, after a passkey sheet or time in the background), rather than refusing the value. */
const dropped = (error: unknown) => error instanceof Error && (error.name === "InvalidStateError" || error.name === "UnknownError" || error.name === "AbortError");

/**
 * IndexedDB, which keeps keys that script can use but not read (CryptoKey), unlike localStorage. A connection
 * the browser dropped is opened again, once a call: held on to, it would fail everything until a reload.
 */
export function browserStore(name = "fatline"): Store {
  let connection: Promise<IDBDatabase> | undefined;
  const connect = () => {
    const mine = new Promise<IDBDatabase>((resolve, reject) => {
      const request = indexedDB.open(name, 1);
      request.onupgradeneeded = () => request.result.createObjectStore("kv");
      request.onsuccess = () => {
        request.result.onclose = () => { if (connection === mine) connection = undefined; };
        resolve(request.result);
      };
      request.onerror = () => reject(request.error);
    });
    // One that didn't open isn't kept, so the next call tries again.
    mine.catch(() => { if (connection === mine) connection = undefined; });
    return mine;
  };
  const withKv = async <T>(work: (db: IDBDatabase) => Promise<T>): Promise<T> => {
    const used = (connection ??= connect());
    try {
      return await work(await used);
    } catch (error) {
      if (!dropped(error)) throw error;
      if (connection === used) connection = undefined;
      return work(await (connection ??= connect()));
    }
  };
  const run = <T>(mode: IDBTransactionMode, work: (kv: IDBObjectStore) => IDBRequest<T>): Promise<T> =>
    withKv((db) => new Promise<T>((resolve, reject) => {
      const request = work(db.transaction("kv", mode).objectStore("kv"));
      request.onsuccess = () => resolve(request.result);
      request.onerror = () => reject(request.error);
    }));
  connection = connect();
  return {
    get: <T>(key: string) => run<T | undefined>("readonly", (kv) => kv.get(key)),
    set: async (key, value) => void (await run("readwrite", (kv) => kv.put(value, key))),
    update: <T>(key: string, edit: (value: T | undefined) => T) => withKv((db) => new Promise<T>((resolve, reject) => {
      const tx = db.transaction("kv", "readwrite");
      const kv = tx.objectStore("kv");
      const read = kv.get(key);
      let next: T;
      tx.oncomplete = () => resolve(next);
      tx.onabort = () => reject(tx.error);
      read.onsuccess = () => {
        try {
          next = edit(read.result);
          kv.put(next, key);
        } catch (error) {
          tx.abort();
          reject(error);
        }
      };
    })),
    delete: async (key) => void (await run("readwrite", (kv) => kv.delete(key))),
    clear: async () => void (await run("readwrite", (kv) => kv.clear())),
  };
}
