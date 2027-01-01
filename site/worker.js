// Byte ranges for the home page's clips: Workers static assets answer a Range request with the whole file, and Safari
// won't play an MP4 that way: it asks for bytes 0-1 first and wants a 206. Only the clips run this
// ("run_worker_first" in wrangler.jsonc); everything else is served as files.
export default {
  async fetch(request, env) {
    const response = await env.ASSETS.fetch(request);
    if (request.method !== "GET" || response.status !== 200) return withRanges(response);
    const match = /^bytes=(\d*)-(\d*)$/.exec((request.headers.get("Range") || "").trim());
    if (!match || (match[1] === "" && match[2] === "")) return withRanges(response);

    const body = await response.arrayBuffer();
    const size = body.byteLength;
    let start, end;
    if (match[1] === "") {
      // The last N bytes.
      start = Math.max(0, size - Number(match[2]));
      end = size - 1;
    } else {
      start = Number(match[1]);
      end = match[2] === "" ? size - 1 : Math.min(Number(match[2]), size - 1);
    }
    if (start >= size || start > end) {
      return new Response(null, { status: 416, headers: { "Content-Range": `bytes */${size}` } });
    }
    const headers = new Headers(response.headers);
    headers.set("Accept-Ranges", "bytes");
    headers.set("Content-Range", `bytes ${start}-${end}/${size}`);
    headers.set("Content-Length", String(end - start + 1));
    return new Response(body.slice(start, end + 1), { status: 206, headers });
  },
};

function withRanges(response) {
  const headers = new Headers(response.headers);
  // _headers keeps everything in /m/ for a year, which a missing file mustn't be.
  if (response.status === 404) headers.set("Cache-Control", "no-store");
  headers.set("Accept-Ranges", "bytes");
  return new Response(response.body, { status: response.status, statusText: response.statusText, headers });
}
