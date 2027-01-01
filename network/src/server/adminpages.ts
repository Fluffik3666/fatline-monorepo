import { agentPrompt } from "../protocol/agentfeedback.ts";
import { networkOrigin } from "../protocol/approvals.ts";
import { joinMentions } from "../protocol/text.ts";
import * as admin from "./admin.ts";
import { fatlineAccountOn, iphoneApp, roleOf } from "./env.ts";
import { makeLink } from "./welcomeback.ts";
import type { Context, Viewer } from "./env.ts";
import { base64url, decodePart, escape, hashOfScript, HttpError, json, problemMessage, readBytes, sha256Hex } from "./http.ts";
import { iconDarkPath, iconPath, MAX_ICON_BYTES, removeIcon, saveIcon } from "./icon.ts";
import { displayUsername } from "./identity.ts";
import { KEEPS, settings, usernames } from "./store.ts";

/**
 * The admin pages at /admin, in two tabs: Members, with invite links and any reports waiting, and Settings.
 * Feedback and errors from the apps aren't listed: they're rows in the database, for an agent to read with the
 * prompt Settings copies (docs/NETWORK.md, Feedback). Fatline's Manage Network, or `npm run admin`, makes a one-time link, which
 * signs the browser in with a cookie only HTTPS can read. Every form carries a token tied to that sign-in, and
 * the cookie isn't sent from other sites.
 */

const LINK_LIFETIME = 60;
/** The network key `?5`, of FID `?2`, and its device, still live. */
const LIVE_KEY = `SELECT 1 FROM network_keys n JOIN device_keys d ON d.key = n.device_key
  WHERE n.key = ?5 AND n.fid = ?2 AND n.revoked IS NULL AND d.revoked IS NULL`;
const SESSION_LIFETIME = 12 * 60 * 60;
const COOKIE = "fatline_admin";

/** POST /api/v1/admin-link. */
export async function adminLink(context: Context, viewer: Viewer) {
  const token = base64url(crypto.getRandomValues(new Uint8Array(32)));
  await context.db
    .prepare("INSERT INTO admin_links (token, fid, expires, network_key) VALUES (?, ?, ?, ?)")
    .bind(await sha256Hex(token), viewer.fid, context.now + LINK_LIFETIME, viewer.networkKey)
    .run();
  return json({ url: `${networkOrigin(context.host)}/admin/login?token=${token}` });
}


function ago(now: number, time: number) {
  const seconds = Math.max(0, now - time);
  if (seconds < 60) return "just now";
  if (seconds < 3600) return `${Math.floor(seconds / 60)} min ago`;
  if (seconds < 86400) return `${Math.floor(seconds / 3600)} h ago`;
  const days = Math.floor(seconds / 86400);
  return `${days} ${days === 1 ? "day" : "days"} ago`;
}

const when = (now: number, time: number) => `<time datetime="${new Date(time * 1000).toISOString()}" title="${new Date(time * 1000).toUTCString()}">${ago(now, time)}</time>`;

/** "6 days left", or in hours on the last day. */
function left(now: number, until: number) {
  const hours = Math.max(1, Math.ceil((until - now) / 3600));
  const days = Math.ceil(hours / 24);
  return hours < 24 ? `${hours} h left` : `${days} ${days === 1 ? "day" : "days"} left`;
}

/** @username, or !fid for a member without one. */
const nameOf = (fid: number, username: string | null | undefined) => {
  const name = displayUsername(fid, username ?? null);
  return name.startsWith("!") ? name : `@${name}`;
};

/**
 * The pages' look, on a 4 px grid (control height 32, the 760 column). Light, and dark when the device is.
 */
const STYLE = `
:root { --paper: #FFFFFF; --ink: #1B1C1E; --secondary: #5E6068; --action: #5E6AD2; --action-ink: #FFFFFF; --lit: #4B56B8;
  --quiet: #F4F5F8; --line: #E9E8EA; --outline: #D4D5D9; --danger: #C4001A; --on-danger: #FFFFFF; --hover: rgb(27 28 30 / .05);
  --s1: 4px; --s2: 8px; --s3: 12px; --s4: 16px; --s6: 24px; --s8: 32px; --s12: 48px; --r-s: 6px; --r-m: 8px; --r-cap: 6px; --control: 28px;
  color-scheme: light; }
@media (prefers-color-scheme: dark) {
  :root { --paper: #08090A; --ink: #F7F8F8; --secondary: #9CA0A8; --action: #5E6AD2; --action-ink: #FFFFFF; --lit: #828FFF;
    --quiet: #141516; --line: #1F2023; --outline: #2E2F34; --danger: #FF7B7B; --on-danger: #08090A; --hover: rgb(247 248 248 / .06); color-scheme: dark; }
}
@media (prefers-reduced-motion: no-preference) { .b, nav .b, input, select { transition: background-color .12s ease-out, border-color .12s ease-out, color .12s ease-out; } }
* { box-sizing: border-box; min-width: 0; }
html { scrollbar-gutter: stable; }
body { max-width: 760px; margin: 0 auto; padding: var(--s6) var(--s4) var(--s12); background: var(--paper); color: var(--ink); font: 13px/20px Inter, -apple-system, BlinkMacSystemFont, system-ui, sans-serif; }
button, input, select { font: inherit; color: inherit; }
form { margin: 0; }
header { display: flex; align-items: flex-start; gap: var(--s3); }
header .b { margin: -2px calc(-1 * var(--s4)) 0 0; } /* Centers 32 on the title's 28 line, and its bare text ends on the gutter. */
h1 { flex: 1; font-size: 18px; line-height: 28px; font-weight: 600; margin: 0; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; } /* A network's name runs to 120 characters: one line, then an ellipsis. */
h2 { font-size: 13px; line-height: 20px; font-weight: 600; margin: 0 0 var(--s2); }
h2 .n { font-weight: 400; color: var(--secondary); }
section { margin-top: var(--s8); }
.meta { display: block; color: var(--secondary); font-size: 12px; line-height: 16px; }
.meta a { color: var(--ink); }
a:not(.b):hover { color: var(--lit); }
nav { display: flex; gap: var(--s1); margin-top: var(--s4); padding-bottom: var(--s3); border-bottom: 1px solid var(--line); }
nav .b { border-color: transparent; color: var(--secondary); padding: 0 var(--s3); }
nav .b:hover { background: var(--hover); color: var(--ink); }
nav .b[aria-current] { background: var(--hover); color: var(--ink); }
.count { min-width: 20px; height: 20px; line-height: 20px; padding: 0 var(--s1); margin-left: var(--s1); border-radius: var(--r-s); background: var(--action); color: var(--action-ink); font-size: 12px; text-align: center; }
.b { display: inline-flex; align-items: center; justify-content: center; flex: none; height: var(--control); padding: 0 var(--s4); border: 1px solid var(--outline); border-radius: var(--r-cap); background: none; color: var(--ink); font-weight: 600; white-space: nowrap; text-decoration: none; cursor: pointer; }
.b:hover { background: var(--hover); }
.b.primary { background: var(--action); border-color: var(--action); color: var(--action-ink); }
.b.primary:hover { background: color-mix(in srgb, var(--action), #000 12%); }
.b.danger { background: var(--danger); border-color: var(--danger); color: var(--on-danger); }
.b.danger:hover { background: var(--danger); filter: brightness(.92); }
.b.plain { border-color: transparent; color: var(--secondary); }
:is(.b, summary, select, input, textarea, a):focus-visible, .pick:focus-within { outline: 2px solid var(--lit); outline-offset: 2px; }
.row { display: flex; align-items: center; gap: var(--s3); padding: var(--s3) 0; border-bottom: 1px solid var(--line); }
.row .grow { flex: 1; overflow-wrap: anywhere; }
.list { border-top: 1px solid var(--line); }
.lead { display: flex; align-items: center; gap: var(--s3); padding-bottom: var(--s3); }
.lead .grow { flex: 1; }
.lead h2 { margin: 0; }
strong { font-weight: 600; }
.item { display: grid; gap: var(--s2); padding: var(--s3) 0; border-bottom: 1px solid var(--line); }
.item p { margin: 0; overflow-wrap: anywhere; white-space: pre-line; }
.actions { display: flex; flex-wrap: wrap; gap: var(--s2); }
summary { list-style: none; cursor: pointer; }
summary::-webkit-details-marker { display: none; }
.ask[open] > summary, .all[open] > summary { display: none; }
.actions .ask[open] { flex-basis: 100%; order: 1; }
.actions .ask > .row { border-bottom: 0; padding-bottom: 0; }
.manage[open] > summary { border: 0; }
.manage[open] { border-bottom: 1px solid var(--line); padding-bottom: var(--s2); }
.manage .close, .manage[open] .open { display: none; }
.manage[open] .close { display: inline; }
.panel { background: var(--quiet); border: 1px solid var(--line); border-radius: var(--r-m); padding: 0 var(--s3); }
.panel > :last-child, .panel > :last-child > .row { border-bottom: 0; }
.all > summary { margin-top: var(--s3); }
code { font: 12px/16px ui-monospace, SFMono-Regular, Menlo, monospace; overflow-wrap: anywhere; }
.notice { display: flex; align-items: center; gap: var(--s3); margin: var(--s4) 0 0; padding: var(--s2) var(--s2) var(--s2) var(--s4); min-height: var(--s12); border: 1px solid var(--line); border-radius: var(--r-m); background: var(--quiet); }
.notice span { flex: 1; overflow-wrap: anywhere; }
.notice.error { color: var(--danger); }
input[type=text], select { height: var(--control); padding: 0 var(--s3); border: 1px solid var(--outline); border-radius: var(--r-s); background: var(--paper); }
input[type=text] { width: 240px; }
.set { min-height: 57px; padding: var(--s2) 0; } /* 40 for two lines, 16 padding, 1 line, so every setting is one height. */
.sw { appearance: none; flex: none; position: relative; width: 40px; height: 24px; margin: 0; border-radius: var(--r-cap); background: var(--outline); cursor: pointer; }
.sw::before { content: ""; position: absolute; top: 2px; left: 2px; width: 20px; height: 20px; border-radius: 50%; background: var(--paper); transition: translate .12s; }
.sw:checked { background: var(--action); }
.sw::before { background: #fff; }
.sw:checked::before { translate: var(--s4) 0; }
.sw:disabled { opacity: .5; cursor: default; }
.pic { display: grid; place-items: center; width: var(--control); height: var(--control); border-radius: var(--r-s); object-fit: cover; background: var(--action); color: var(--action-ink); font-weight: 600; flex: none; }
img.pic { background: none; }
.pick { position: relative; }
.pick input { position: absolute; width: 1px; height: 1px; margin: 0; opacity: 0; }
.save { margin-top: var(--s4); }
textarea { display: block; width: 100%; min-height: 64px; margin: var(--s2) 0; padding: var(--s2) var(--s3); font: 12px/16px ui-monospace, SFMono-Regular, Menlo, monospace; color: var(--ink); background: var(--paper); border: 1px solid var(--outline); border-radius: var(--r-s); }
@media (prefers-reduced-motion: reduce) { .sw::before { transition: none; } }
@media (max-width: 480px) {
  .stack { flex-wrap: wrap; }
  .stack > .grow { flex-basis: 100%; }
  input[type=text] { width: 100%; }
}
`;

/**
 * The pages' one script, allowed by its hash: Copy copies a link or a prompt (or shows it to copy by hand,
 * where the clipboard is refused), Cancel closes what it's in, and picking a picture sends it.
 */
const SCRIPT = `document.addEventListener("click", async (event) => {
  const cancel = event.target.closest("[data-cancel]");
  if (cancel) {
    cancel.closest("details").open = false;
    return;
  }
  const copy = event.target.closest("[data-copy]");
  if (!copy) return;
  event.preventDefault();
  try {
    await navigator.clipboard.writeText(copy.dataset.copy);
    copy.textContent = "Copied";
  } catch {
    const box = document.createElement("textarea");
    box.readOnly = true;
    box.value = copy.dataset.copy;
    copy.closest(".row").after(box);
    copy.disabled = true;
    box.select();
  }
});
document.addEventListener("change", (event) => {
  if (event.target.matches(".pick input")) event.target.form.submit();
});`;

interface Page {
  title: string;
  here: string;
  body: string;
}

/** What a form did, or why it didn't, at the top of the page it goes back to. */
interface Notice {
  message?: string | undefined;
  error?: string | undefined;
  /** A form's HTML: the way back, for what can be undone. */
  undo?: string;
}

/** The admin pages' CSP. A signed-in page adds its script's hash. */
const ADMIN_CSP = "default-src 'none'; style-src 'unsafe-inline'; img-src 'self'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'";

const TABS = [["members", "Members"], ["settings", "Settings"]] as const;

async function layout(context: Context, viewer: Viewer | null, csrf: string, page: Page, notice: Notice = {}) {
  const network = await settings(context);
  let nav = "";
  let out = "";
  if (viewer) {
    const waiting = (await context.db.prepare("SELECT COUNT(*) AS n FROM reports WHERE resolved IS NULL").first<{ n: number }>())?.n ?? 0;
    nav = `<nav>${TABS.map(([path, label]) =>
      `<a class="b" href="/admin/${path}"${page.here === path ? ' aria-current="page"' : ""}>${label}${path === "members" && waiting ? `<span class="count">${waiting}</span>` : ""}</a>`).join("")}</nav>`;
    out = button("/admin/logout", "Sign out", csrf, "plain");
  }
  const notices = [
    notice.message ? `<div class="notice" role="status"><span>${escape(notice.message)}</span>${notice.undo ?? ""}</div>` : "",
    notice.error ? `<div class="notice error" role="alert"><span>${escape(notice.error)}</span></div>` : "",
  ].join("");
  return `<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex"><title>${escape(page.title)} · ${escape(network.name)}</title><style>${STYLE}</style></head>
<body><header><h1>${escape(network.name)}</h1>${out}</header>${nav}<main>${notices}${page.body}</main>${viewer ? `<script>${SCRIPT}</script>` : ""}</body></html>`;
}

function htmlResponse(html: string, status = 200, headers: Record<string, string> = {}) {
  return new Response(html, {
    status,
    headers: {
      "content-type": "text/html; charset=utf-8",
      "cache-control": "no-store",
      "content-security-policy": ADMIN_CSP,
      "x-content-type-options": "nosniff",
      // Not no-referrer: with it, browsers send Origin: null on form posts, which the same-site check refuses.
      "referrer-policy": "same-origin",
      ...headers,
    },
  });
}

/** A signed-in page: its CSP lets the pages' script run, by its hash. */
async function signedInResponse(html: string, status = 200) {
  return htmlResponse(html, status, { "content-security-policy": `${ADMIN_CSP}; script-src 'sha256-${await hashOfScript(SCRIPT)}'` });
}

const redirect = (location: string, headers: Record<string, string> = {}, status = 303) =>
  new Response(null, { status, headers: { location, "cache-control": "no-store", ...headers } });

function cookie(request: Request, value: string, maxAge: number) {
  const secure = new URL(request.url).protocol === "https:" ? "; Secure" : "";
  return `${COOKIE}=${value}; Path=/admin; HttpOnly; SameSite=Strict; Max-Age=${maxAge}${secure}`;
}

function cookieToken(request: Request) {
  const header = request.headers.get("cookie") ?? "";
  for (const part of header.split(";")) {
    const [name, value] = part.trim().split("=");
    if (name === COOKIE && value && /^[A-Za-z0-9_-]{20,100}$/.test(value)) return value;
  }
  return null;
}

async function signedOutPage(context: Context, message: string, status = 401) {
  const body = `<section><p>${escape(message)}</p><p class="meta">${iphoneApp(context.env)
    ? "Open Manage Network in Fatline to sign in here." : "To sign in here, run <code>npm run admin</code> where you deployed this network."}</p></section>`;
  return htmlResponse(await layout(context, null, "", { title: "Admin", here: "", body }), status);
}

/** Addresses from when there were more tabs, each sent on to where it is now, or to Members when it's gone. */
const MOVED: Record<string, string> = {
  "/admin/invites": "/admin/members",
  "/admin/reports": "/admin/members",
  "/admin/inbox": "/admin/members",
  "/admin/feedback": "/admin/members",
  "/admin/errors": "/admin/members",
  "/admin/usage": "/admin/settings",
  "/admin/log": "/admin/settings",
};

/** GET /admin/login?token=: trades a one-time link for a browser session. */
async function login(context: Context, request: Request) {
  const token = new URL(request.url).searchParams.get("token") ?? "";
  if (!/^[A-Za-z0-9_-]{20,100}$/.test(token)) return signedOutPage(context, "That link isn't valid.");
  const link = await context.db
    .prepare("DELETE FROM admin_links WHERE token = ? RETURNING fid, expires, network_key")
    .bind(await sha256Hex(token))
    .first<{ fid: number; expires: number; network_key: string | null }>();
  if (!link || link.expires < context.now) return signedOutPage(context, "That link has expired or was already used.");
  const member = await context.db.prepare("SELECT 1 FROM members WHERE fid = ?").bind(link.fid).first();
  if (!member || roleOf(context, link.fid) !== "admin") return signedOutPage(context, "Only the admin can use these pages.", 403);
  const session = base64url(crypto.getRandomValues(new Uint8Array(32)));
  const csrf = base64url(crypto.getRandomValues(new Uint8Array(24)));
  // Only while the key that asked for the link is still live, checked in the statement that writes.
  const started = await context.db
    .prepare(`INSERT INTO admin_sessions (token, fid, csrf, expires, network_key) SELECT ?1, ?2, ?3, ?4, ?5 WHERE EXISTS (${LIVE_KEY})`)
    .bind(await sha256Hex(session), link.fid, csrf, context.now + SESSION_LIFETIME, link.network_key)
    .run();
  if (started.meta.changes === 0) return signedOutPage(context, "That link has expired or was already used.");
  return redirect("/admin/members", { "set-cookie": cookie(request, session, SESSION_LIFETIME) });
}

async function session(context: Context, request: Request): Promise<{ viewer: Viewer; csrf: string; token: string } | null> {
  const token = cookieToken(request);
  if (!token) return null;
  const hash = await sha256Hex(token);
  const row = await context.db
    .prepare(`SELECT s.fid, s.csrf, s.network_key FROM admin_sessions s JOIN members m ON m.fid = s.fid
      JOIN network_keys n ON n.key = s.network_key AND n.fid = s.fid AND n.revoked IS NULL
      JOIN device_keys d ON d.key = n.device_key AND d.revoked IS NULL
      WHERE s.token = ? AND s.expires > ?`)
    .bind(hash, context.now)
    .first<{ fid: number; csrf: string; network_key: string }>();
  // A session started by an admin who no longer is one ends here, and so does one whose device was
  // signed out, or whose FID has a new owner.
  if (!row || roleOf(context, row.fid) !== "admin") return null;
  return { viewer: { fid: row.fid, role: "admin", networkKey: row.network_key, browser: false }, csrf: row.csrf, token: hash };
}

function csrfField(csrf: string) {
  return `<input type="hidden" name="csrf" value="${escape(csrf)}">`;
}

/** A form of one button. */
function button(action: string, label: string, csrf: string, kind = "", fields = "") {
  return `<form method="post" action="${escape(action)}">${csrfField(csrf)}${fields}<button class="b${kind ? ` ${kind}` : ""}">${escape(label)}</button></form>`;
}

/** What `summary` opens in its place: the question once more, before something that can't be undone. */
function ask(summary: string, action: string, title: string, words: string, label: string, csrf: string) {
  return `<details class="ask">${summary}<form class="row stack" method="post" action="${escape(action)}">${csrfField(csrf)}<div class="grow"><strong>${escape(title)}</strong><span class="meta">${escape(words)}</span></div>
    <button type="button" class="b plain" data-cancel>Cancel</button><button class="b danger">${escape(label)}</button></form></details>`;
}

/** A list past `most` rows shows its first `few`, and the rest under Show all. */
function folded(rows: string[], few: number, most: number) {
  if (rows.length <= most) return rows.join("");
  return `${rows.slice(0, few).join("")}<details class="all"><summary class="b">Show all ${rows.length}</summary>${rows.slice(few).join("")}</details>`;
}

const REMOVE_WORDS = "Deletes their posts, replies and likes, and blocks them. This can’t be undone.";

// MARK: Members

/** The page that shows a welcome-back link, once. The admin's own leaves their devices signed in unless they ask. */
function linkPage(context: Context, viewer: Viewer, csrf: string, fid: number, made: { link: string; username: string | null }, signedOut: boolean): Page {
  const name = nameOf(fid, made.username);
  const mine = fid === viewer.fid;
  const opens = iphoneApp(context.env) ? "It opens on an iPhone with Fatline, or in a browser." : "It opens in a computer’s browser.";
  const words = mine
    ? `Open it on the device you want to sign in. Whoever opens it first is signed in as you. ${opens}`
    : `Send it only to ${name}. Whoever opens it first is signed in as them. ${opens}`;
  const devices = mine
    ? signedOut ? "Your devices are signed out, and so is this page. The link is your way back in." : "Your other devices stay signed in."
    : signedOut ? `${name} is signed out everywhere until they open it.` : `${name}’s other devices stay signed in.`;
  return {
    title: "Sign-in link",
    here: "members",
    body: `<section><h2>Sign-in link for ${escape(name)}</h2><p>${escape(words)}</p>
<div class="list"><div class="row"><div class="grow"><code>${escape(made.link)}</code><span class="meta">Works once, for a day. It isn’t shown again.</span></div>
<button type="button" class="b primary" data-copy="${escape(made.link)}">Copy</button></div></div>
<p class="meta">${escape(devices)}</p>
${mine && signedOut ? "" : `<div class="actions"><a class="b" href="/admin/members">Back to Members</a>${signedOut ? "" : button(`/admin/members/${fid}/welcome-back`, "Lost a device? Sign them all out", csrf, "", SIGN_OUT)}</div>`}</section>`,
  };
}
/** Signs the member's devices out as their link is made (welcomeback.ts). */
const SIGN_OUT = `<input type="hidden" name="signOut" value="1">`;

/** Invite links, at the top of Members: a button for each kind, and the ones that still work. */
async function invitesPart(context: Context, csrf: string, alone: boolean) {
  const rows = await context.db.prepare(admin.INVITES_SQL).all<admin.InviteRow>();
  const open = rows.results.filter((row) => row.revoked === null && (row.expires === null || row.expires > context.now) && (row.uses_left === null || row.uses_left > 0));
  // Who it's for, if they said, how many it lets in or has, and until when: "One person · 6 days left".
  const line = (row: admin.InviteRow) => [
    row.note,
    row.uses_left === null ? `A group · ${row.used} joined` : row.used + row.uses_left === 1 ? "One person" : `${row.used} of ${row.used + row.uses_left} joined`,
    row.expires === null ? null : left(context.now, row.expires),
  ].filter((part) => part !== null).map(escape).join(" · ");
  const list = open.map((row) => `<div class="row"><div class="grow"><code>${escape(row.code)}</code><span class="meta">${line(row)}</span></div>
    ${button(`/admin/invites/${encodeURIComponent(row.code)}/revoke`, "Turn off", csrf, "plain")}<button type="button" class="b" data-copy="${escape(admin.inviteLink(context, row.code))}">Copy</button></div>`);
  const kind = (value: string) => `<input type="hidden" name="for" value="${value}">`;
  return `<section id="invites"><div class="lead stack"><div class="grow"><h2>Invite people</h2><span class="meta">${alone
    ? "Nobody else is here yet. Make a link and send it to someone." : "Whoever opens the link picks a username and joins."}</span></div>
    ${button("/admin/invites", "Link for one person", csrf, "primary", kind("one"))}${button("/admin/invites", "Link for a group", csrf, "", kind("group"))}</div>
    ${list.length ? `<div class="list">${folded(list, 3, 5)}</div>` : ""}</section>`;
}

interface ReportRow {
  id: number;
  post: string;
  post_fid: number;
  fid: number;
  note: string;
  created: number;
  text: string | null;
  mentions: string | null;
  deleted: number | null;
}

/** The most reports the page lists. */
const REPORTS_SHOWN = 200;

/** Reports nobody has answered, newest first. Nothing at all when there are none. */
async function reportsPart(context: Context, csrf: string) {
  const reports = (await context.db.prepare(`SELECT r.id, r.post, r.post_fid, r.fid, r.note, r.created, p.text, p.mentions, p.deleted
      FROM reports r LEFT JOIN posts p ON p.hash = r.post WHERE r.resolved IS NULL ORDER BY r.created DESC LIMIT ${REPORTS_SHOWN}`).all<ReportRow>()).results;
  if (!reports.length) return "";
  const names = await usernames(context);
  const item = (row: ReportRow) => {
    const mentions = row.mentions ? (JSON.parse(row.mentions) as { fid: number; position: number }[]) : [];
    const text = row.text !== null && row.deleted === null
      ? joinMentions({ text: row.text, fids: mentions.map((mention) => mention.fid), positions: mentions.map((mention) => mention.position) }, names)
      : null;
    const author = nameOf(row.post_fid, names.get(row.post_fid));
    const actions = text === null
      ? button(`/admin/reports/${row.id}/resolve`, "Done", csrf)
      : `${button(`/admin/reports/${row.id}/resolve`, "Keep post", csrf)}
        ${ask(`<summary class="b">Delete post</summary>`, `/admin/posts/${row.post}/delete`, "Delete this post?", "Replies to it stay. This can’t be undone.", "Delete post", csrf)}
        ${row.post_fid === context.adminFid || !names.has(row.post_fid) ? "" : ask(`<summary class="b">Remove ${escape(author)}</summary>`, `/admin/members/${row.post_fid}/remove`, `Remove ${author}?`, REMOVE_WORDS, "Remove", csrf)}`;
    return `<div class="item" id="r${row.id}"><span class="meta">${escape(nameOf(row.fid, names.get(row.fid)))} reported ${escape(author)} · ${when(context.now, row.created)}</span>
      <p>${text === null ? "The post is gone." : text ? escape(text) : "A post with no words."}</p>${row.note ? `<span class="meta">“${escape(row.note)}”</span>` : ""}
      ${text === null ? "" : `<a class="meta" href="${escape(`${networkOrigin(context.host)}/p/${row.post}`)}">Open post</a>`}<div class="actions">${actions}</div></div>`;
  };
  return `<section id="reports"><h2>Needs you <span class="n">${reports.length}</span></h2><div class="list">${reports.map(item).join("")}</div></section>`;
}

interface MemberRow {
  fid: number;
  username: string | null;
  display_name: string;
  joined: number;
  /** Their newest post, reply, like or vote still here. */
  last: number | null;
  passkey: number;
  /** Whether they've moved to their Fatline passkey. */
  switched: number;
}

async function membersPage(context: Context, viewer: Viewer, csrf: string): Promise<Page> {
  const members = (await context.db
    .prepare(`SELECT m.fid, m.username, m.display_name, m.joined, t.last, EXISTS (SELECT 1 FROM passkeys k WHERE k.fid = m.fid) AS passkey, m.fatline_account IS NOT NULL AS switched
      FROM members m LEFT JOIN (${admin.LAST_TOOK_PART_SQL}) t ON t.fid = m.fid ORDER BY COALESCE(t.last, m.joined) DESC, m.fid`)
    .all<MemberRow>()).results;
  const blocked = (await context.db.prepare("SELECT fid, username, blocked FROM blocks ORDER BY blocked DESC")
    .all<{ fid: number; username: string | null; blocked: number }>()).results;
  // A network that keeps posts 14 or 30 days can't say more than that about who hasn't posted.
  const keep = KEEPS[(await settings(context)).retention];
  const active = (row: MemberRow) => {
    if (row.last !== null) return `Active ${when(context.now, row.last)}`;
    return keep !== null && context.now - row.joined > keep ? `Not active in ${keep / 86400} days` : `Joined ${when(context.now, row.joined)}, not active yet`;
  };
  // While members move to Fatline passkeys, who hasn't is what the admin needs to know.
  const missing = (row: MemberRow) => (fatlineAccountOn(context.env) ? (row.switched ? "" : "Not switched") : row.passkey ? "" : "No passkey");
  const memberRow = (row: MemberRow) => {
    const name = nameOf(row.fid, row.username);
    const mine = row.fid === viewer.fid;
    const isAdmin = mine || roleOf(context, row.fid) === "admin";
    const signIn = mine
      ? "Signs you in on another device. It works once, for a day."
      : `For a lost phone. Signs ${name} out everywhere, and makes a link that lets them back in. Send it only to them: it works once, for a day.`;
    const line = [isAdmin ? "Admin" : "", active(row), missing(row)].filter(Boolean).join(" · ");
    return `<details class="manage" id="m${row.fid}"><summary class="row"><span class="grow"><strong>${escape(name)}</strong> ${escape(row.display_name)}<span class="meta">${line}</span></span>
      <span class="b"><span class="open">Manage</span><span class="close">Close</span></span></summary>
      <div class="panel"><div class="row stack"><div class="grow"><strong>New sign-in link</strong><span class="meta">${escape(signIn)}</span></div>${button(`/admin/members/${row.fid}/welcome-back`, "Make link", csrf, "", mine ? "" : SIGN_OUT)}</div>
      ${isAdmin ? "" : ask(`<summary class="row stack"><span class="grow"><strong>Remove</strong><span class="meta">Deletes what they posted, and blocks them.</span></span><span class="b">Remove</span></summary>`,
        `/admin/members/${row.fid}/remove`, `Remove ${name}?`, REMOVE_WORDS, "Remove", csrf)}</div></details>`;
  };
  const blockedRows = blocked.map((row) => `<div class="row"><div class="grow"><strong>${escape(nameOf(row.fid, row.username))}</strong><span class="meta">Blocked ${when(context.now, row.blocked)}</span></div>
    ${button(`/admin/blocks/${row.fid}/unblock`, "Unblock", csrf)}</div>`);
  return {
    title: "Members",
    here: "members",
    body: `${await invitesPart(context, csrf, members.length === 1)}${await reportsPart(context, csrf)}
      <section id="members"><h2>Members <span class="n">${members.length}</span></h2><div class="list">${folded(members.map(memberRow), 8, 12)}</div></section>
      ${blocked.length ? `<section id="blocked"><h2>Blocked <span class="n">${blocked.length}</span></h2><div class="list">${folded(blockedRows, 8, 12)}</div></section>` : ""}`,
  };
}

// MARK: Settings

async function settingsPage(context: Context, csrf: string): Promise<Page> {
  const current = await settings(context);
  const [icon, dark] = await Promise.all([iconPath(context), iconDarkPath(context)]);
  // The picture's own forms sit among the settings form's fields, so each field names the form it belongs to.
  const network = `form="network"`;
  const set = (label: string, words: string, control: string) =>
    `<div class="row set"><div class="grow">${label}${words ? `<span class="meta">${words}</span>` : ""}</div>${control}</div>`;
  const pick = (name: string, label: string, words: string, options: [string, string][], chosen: string) =>
    set(`<label for="${name}">${label}</label>`, words, `<select id="${name}" name="${name}" ${network}>${options.map(([value, says]) =>
      `<option value="${value}"${chosen === value ? " selected" : ""}>${says}</option>`).join("")}</select>`);
  // An unchecked box sends nothing, so a hidden "off" goes with it.
  const flip = (name: string, label: string, words: string, on: boolean) =>
    set(`<label for="${name}">${label}</label>`, words,
      `<input type="hidden" name="${name}" value="off" ${network}><input type="checkbox" class="sw" role="switch" id="${name}" name="${name}" value="on"${on ? " checked" : ""} ${network}>`);
  const letter = `<span class="pic" aria-hidden="true">${escape([...current.name][0]?.toUpperCase() ?? "")}</span>`;
  const picture = context.env.MEDIA
    ? set("Picture", `A square PNG or JPEG, up to 2 MB.${dark ? " Replacing it also removes the dark mode one." : ""}`, `${icon ? `<img class="pic" src="${escape(icon)}" width="32" height="32" alt="">${button("/admin/icon/remove", "Remove", csrf, "plain")}` : letter}
      <form method="post" action="/admin/icon" enctype="multipart/form-data">${csrfField(csrf)}<label class="b pick">${icon ? "Replace" : "Upload"}<input type="file" name="icon" accept="image/png,image/jpeg,image/gif" required></label><noscript><button class="b">Send</button></noscript></form>`)
    : set("Picture", `Pictures are off here, for everyone: this network has no R2 bucket. <a href="https://dash.cloudflare.com/?to=/:account/r2/overview">Add R2 in Cloudflare</a>, then deploy again.`, letter);
  return {
    title: "Settings",
    here: "settings",
    body: `<section><form id="network" method="post" action="/admin/settings">${csrfField(csrf)}</form><div class="list">
      <div class="row set stack"><div class="grow"><label for="name">Name</label></div><input type="text" id="name" name="name" maxlength="240" value="${escape(current.name === context.host ? "" : current.name)}" placeholder="${escape(context.host)}" ${network}></div>
      ${picture}
      ${pick("retention", "Keep posts", "Shorter deletes older posts for good.", [["forever", "Forever"], ["30 days", "30 days"], ["14 days", "14 days"]], current.retention)}
      ${flip("stories", "Stories", "Pictures and lines that go after a day.", current.stories)}
      ${flip("lobby", "Lobby", "A chat that clears itself every day.", current.lobby)}
      ${pick("screenshots", "Screenshots", "What a member’s screenshot shows.", [["allowed", "Everything"], ["names", "No names"], ["posts", "No posts"]], current.screenshots)}
      </div><button class="b primary save" ${network}>Save</button></section>
      <section><h2>Feedback</h2><div class="list"><div class="row set"><div class="grow">Prompt for an agent<span class="meta">${current.feedback
        ? "Posts that start with @feedback are saved. Paste this to an agent to go through them."
        : "Off. Paste this to an agent, which asks before turning it on. Then posts that start with @feedback are saved."}</span></div>
      <button type="button" class="b" data-copy="${escape(agentPrompt({ host: context.host, on: current.feedback }))}">Copy prompt</button></div></div></section>`,
  };
}

const DAY = 24 * 60 * 60;
/** How long a link for one person works. One for a group works until it's turned off. */
const INVITE_DAYS = 7;

/**
 * What a form's result says. A form sends the browser back with a code, such as `?message=saved` or
 * `?error=name-too-long`, and only these words show, so a link can't put its own on the page.
 */
const MESSAGES = new Map([
  ["made", "Made a link. Copy it and send it."],
  ["revoked", "That link no longer works."],
  ["kept", "Done."],
  ["reopened", "It’s back under Needs you."],
  ["post-deleted", "Deleted the post."],
  ["removed", "Removed and blocked. Their posts are gone."],
  ["unblocked", "Unblocked. They can join again with a link."],
  ["picture-saved", "Picture saved."],
  ["picture-removed", "Picture removed."],
  ["saved", "Saved."],
]);

/** Shown after a form whose action failed for a reason without a code of its own (http.ts). */
const FAILED = "That didn't work. Reload the page and try again.";

/** The tab a form goes back to. */
const homeOf = (path: string) => (path.startsWith("/admin/icon") || path.startsWith("/admin/settings") ? "/admin/settings" : "/admin/members");

/** Runs a form's action. Returns the code of the message to show where it goes back to (with the report Undo reopens), or null for a form that isn't here. */
async function act(context: Context, viewer: Viewer, path: string, form: FormData): Promise<string | null> {
  let match: RegExpExecArray | null;
  if ((match = /^\/admin\/members\/(\d{1,16})\/remove$/.exec(path))) {
    await admin.remove(context, viewer, match[1]!);
    return "removed";
  }
  if ((match = /^\/admin\/blocks\/(\d{1,16})\/unblock$/.exec(path))) {
    await admin.unblock(context, viewer, match[1]!);
    return "unblocked";
  }
  if (path === "/admin/invites") {
    const group = form.get("for") === "group";
    await admin.makeInvite(context, viewer, { uses: group ? null : 1, expires: group ? null : context.now + INVITE_DAYS * DAY });
    return "made";
  }
  if ((match = /^\/admin\/invites\/([A-Za-z0-9\-._~%]{1,400})\/revoke$/.exec(path))) {
    const code = decodePart(match[1]!);
    if (code === null) return null;
    await admin.revokeInvite(context, viewer, code);
    return "revoked";
  }
  if ((match = /^\/admin\/posts\/(0x[0-9a-f]{40})\/delete$/.exec(path))) {
    await admin.deletePost(context, viewer, match[1]!);
    return "post-deleted";
  }
  if ((match = /^\/admin\/reports\/(\d{1,16})\/(resolve|reopen)$/.exec(path))) {
    if (match[2] === "reopen") {
      await admin.reopenReport(context, viewer, match[1]!);
      return "reopened";
    }
    await admin.resolveReport(context, viewer, match[1]!);
    return `kept&report=${match[1]}`;
  }
  if (path === "/admin/icon") {
    await saveIcon(context, viewer, form.get("icon"));
    return "picture-saved";
  }
  if (path === "/admin/icon/remove") {
    await removeIcon(context, viewer);
    return "picture-removed";
  }
  if (path === "/admin/settings") {
    // A choice the form didn't send, as from a page opened before a deploy added it, stays as it was.
    const onOff = (field: string) => (form.has(field) ? form.getAll(field).includes("on") : undefined);
    await admin.changeSettings(context, viewer, {
      name: String(form.get("name") ?? "").trim(),
      retention: form.get("retention") ?? undefined,
      screenshots: form.get("screenshots") ?? undefined,
      stories: onOff("stories"),
      lobby: onOff("lobby"),
    });
    return "saved";
  }
  return null;
}

async function notFoundPage(context: Context, viewer: Viewer, csrf: string) {
  return signedInResponse(await layout(context, viewer, csrf, { title: "Not found", here: "", body: "<section>Not found.</section>" }), 404);
}

/** Everything under /admin. The only way in is a one-time link, which the app asks for (POST /api/v1/admin-link) or `npm run admin` writes, then /admin/login. */
export async function adminPages(context: Context, request: Request, path: string): Promise<Response> {
  if (path === "/admin/login" && request.method === "GET") return login(context, request);
  const signedIn = await session(context, request);
  if (!signedIn) return signedOutPage(context, "You're not signed in.");
  const { viewer, csrf } = signedIn;

  if (request.method === "POST") {
    const origin = request.headers.get("origin");
    const limit = path === "/admin/icon" ? MAX_ICON_BYTES + 16 * 1024 : 16 * 1024;
    const elsewhere = () => signedOutPage(context, "That form came from somewhere else.", 403);
    if (origin !== null && origin !== new URL(request.url).origin) return elsewhere();
    // The bytes that arrive are counted, and reading stops past the limit, since a Content-Length can be missing or wrong.
    let bytes: Uint8Array;
    try {
      bytes = await readBytes(request, limit);
    } catch (error) {
      if (error instanceof HttpError && error.status === 413) return elsewhere();
      throw error;
    }
    const type = request.headers.get("content-type");
    const form = await new Response(bytes, { headers: type ? { "content-type": type } : {} }).formData();
    if (form.get("csrf") !== csrf) return signedOutPage(context, "That form has expired. Go back, reload, and try again.", 403);
    if (path === "/admin/logout") {
      await context.db.prepare("DELETE FROM admin_sessions WHERE token = ?").bind(signedIn.token).run();
      return htmlResponse(await layout(context, null, "", { title: "Signed out", here: "", body: "<section>Signed out.</section>" }), 200,
        { "set-cookie": cookie(request, "", 0) });
    }
    // A welcome-back link is shown once, on the page this form answers with: it's kept nowhere, and
    // never goes in an address.
    const linking = /^\/admin\/members\/(\d{1,16})\/welcome-back$/.exec(path);
    if (linking) {
      try {
        const signOut = form.get("signOut") === "1";
        const made = await makeLink(context, viewer, Number(linking[1]), signOut);
        return signedInResponse(await layout(context, viewer, csrf, linkPage(context, viewer, csrf, Number(linking[1]), made, signOut)));
      } catch (error) {
        if (!(error instanceof HttpError)) throw error;
        return redirect(`/admin/members?error=${problemMessage(error.code) ? error.code : "failed"}`);
      }
    }
    const home = homeOf(path);
    try {
      const message = await act(context, viewer, path, form);
      if (!message) return notFoundPage(context, viewer, csrf);
      return redirect(`${home}?message=${message}`);
    } catch (error) {
      if (!(error instanceof HttpError)) throw error;
      // Only a code goes in the link, and the page shows that code's own words, so no words come from a link.
      return redirect(`${home}?error=${problemMessage(error.code) ? error.code : "failed"}`);
    }
  }

  if (request.method !== "GET") throw new HttpError(405, "That route doesn't take that method.");
  if (path === "/admin" || path === "/admin/") return redirect("/admin/members");
  const params = new URL(request.url).searchParams;
  const moved = MOVED[path];
  if (moved) return redirect(moved, {}, 301);
  const pages: Record<string, () => Promise<Page>> = {
    "/admin/members": () => membersPage(context, viewer, csrf),
    "/admin/settings": () => settingsPage(context, csrf),
  };
  const build = pages[path];
  if (!build) return notFoundPage(context, viewer, csrf);
  const error = params.get("error");
  const message = params.get("message") ?? "";
  const report = params.get("report") ?? "";
  const notice: Notice = {
    message: MESSAGES.get(message),
    error: error === "failed" ? FAILED : problemMessage(error ?? ""),
    ...(message === "kept" && /^\d{1,16}$/.test(report) ? { undo: button(`/admin/reports/${report}/reopen`, "Undo", csrf) } : {}),
  };
  return signedInResponse(await layout(context, viewer, csrf, await build(), notice));
}
