/**
 * Where this network's members get an iPhone app that opens it (IPHONE_DOWNLOAD_URL), or undefined on a
 * network with none to offer. The server says so in the page itself (src/server/web.ts, webPage), so
 * it's known before anything is drawn.
 */
export const iphoneApp: string | undefined =
  (typeof document === "undefined" ? null : document.querySelector<HTMLMetaElement>('meta[name="iphone-app"]')?.content) || undefined;
