import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { runInNewContext } from "node:vm";

test("an open tab can load its signing code after a deploy, then old files expire", async () => {
  const worker = readFileSync(new URL("../web/dist/sw.js", import.meta.url), "utf8");
  const old = "/app/write-before.js";
  const files = new Map([[old, new Response("old signing code")]]);
  const cache = {
    keys: async () => [...files.keys()].map((path) => new Request("https://example.org" + path)),
    match: async (path: string) => files.get(path)?.clone(),
    add: async (path: string) => files.set(path, new Response(path)),
    put: async (path: string, response: Response) => files.set(path, response),
    delete: async (request: Request) => files.delete(new URL(request.url).pathname),
  };
  const page = /\/app\/index-[\w-]+\.js/.exec(readFileSync(new URL("../web/dist/index.html", import.meta.url), "utf8"))![0];
  async function install(code: string, script: string) {
    let done: Promise<void> | undefined;
    runInNewContext(code, {
      URL, Response, caches: { open: async () => cache },
      fetch: async () => new Response(`<script src="${script}"></script>`, { headers: { "content-type": "text/html" } }),
      self: {
        skipWaiting: async () => {},
        addEventListener(name: string, handle: (event: { waitUntil(task: Promise<void>): void }) => void) {
          if (name === "install") handle({ waitUntil(task) { done = task; } });
        },
      },
    });
    assert.ok(done);
    await done;
  }
  await assert.rejects(install(worker, "/app/index-previous.js"), /Another build/, "the last build's page, just after a deploy, isn't kept");
  assert.ok(!files.has("/"));
  await install(worker, page);
  assert.equal(await (await cache.match(old))?.text(), "old signing code");
  const current = [...files.keys()].find((file) => file.startsWith("/app/index-") && file.endsWith(".js"));
  assert.ok(current);
  await install(worker.replaceAll(current, "/app/index-next.js"), "/app/index-next.js");
  assert.ok(files.has(current) && files.has("/app/index-next.js"));
  assert.ok(!files.has(old));
});

test("pictures past a week go from this computer, and newer ones stay", async () => {
  const worker = readFileSync(new URL("../web/dist/sw.js", import.meta.url), "utf8");
  const sent = (days: number) => new Response("picture", { headers: { date: new Date(Date.now() - days * 86_400_000).toUTCString() } });
  const pictures = new Map([["/media/old/thumb", sent(8)], ["/media/new/thumb", sent(1)], ["/media/undated/thumb", new Response("picture")]]);
  const path = (key: Request | string) => (typeof key === "string" ? key : new URL(key.url).pathname);
  const cache = {
    keys: async () => [...pictures.keys()].map((each) => new Request("https://example.org" + each)),
    match: async (key: Request | string) => pictures.get(path(key))?.clone(),
    put: async (key: string, response: Response) => void pictures.set(key, response),
    delete: async (key: Request) => pictures.delete(path(key)),
  };
  type Fetching = { request: Request; respondWith(response: Promise<Response>): void; waitUntil(work: Promise<unknown>): void };
  let onFetch: ((event: Fetching) => void) | undefined;
  runInNewContext(worker, {
    URL, Response, Date, caches: { open: async () => cache }, location: { origin: "https://example.org" }, fetch: async () => sent(0),
    self: { addEventListener(name: string, handle: (event: Fetching) => void) { if (name === "fetch") onFetch = handle; } },
  });
  const work: Promise<unknown>[] = [];
  let answer: Promise<Response> | undefined;
  onFetch!({ request: new Request("https://example.org/media/new/thumb?e=1&s=2"), respondWith: (response) => { answer = response; }, waitUntil: (each) => void work.push(each) });
  assert.equal(await (await answer!).text(), "picture");
  await Promise.all(work);
  assert.deepEqual([...pictures.keys()], ["/media/new/thumb"]);
});
