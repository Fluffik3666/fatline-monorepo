import type { ComponentChildren } from "preact";
import { useEffect, useRef, useState } from "preact/hooks";
import { checkAgain, checkUsername, enterApp, joinWithFatline, joinWithPasskey, linkWelcomeBack, previewInvite, readyFatline, readyPasskeySignIn, readyToJoin, retryWelcomeBack, route, runAppSignIn, saveWelcomeBackPasskey, setUpFatline, signInWithFatline, signInWithPasskey, skipSetUp, startLink, startOver, stopLink, useFatline } from "../app.ts";
import type { FatlineTrouble } from "../app.ts";
import { DOORWAY, tileColors } from "../../../src/protocol/tile.ts";
import { iphoneApp } from "../lib/iphone.ts";
import { nameAtOnce, nameLine } from "../lib/names.ts";
import type { NameCheck } from "../lib/names.ts";
import { Avatar, Icon, Mark, useApp } from "./bits.tsx";

/** True on iPhone, iPad, or iPod (where Get Fatline is shown on the done page, on a network with an app to offer). */
function onApplePhone(): boolean {
  if (typeof navigator === "undefined") return false;
  return /iPhone|iPad|iPod/.test(navigator.userAgent) || (/Macintosh/.test(navigator.userAgent) && navigator.maxTouchPoints > 1);
}

/** Android has no Fatline app, and the web app is for computers: someone there would join and have no way in. */
const onAndroid = () => typeof navigator !== "undefined" && /Android/i.test(navigator.userAgent);

/** A phone or tablet that says so, which the server never gives the web app (web.ts, onPhone). */
const onPhone = () => typeof navigator !== "undefined" && /Mobi|iPhone|iPad|iPod|Android/i.test(navigator.userAgent);

/** An iPhone whose Safari is from before the iOS the app needs. Safari says its own version truly, and iOS's not. */
const oldPhone = () => onApplePhone() && Number(/Version\/(\d+)/.exec(navigator.userAgent)?.[1] ?? 99) < 27;

/** True when opened by the Fatline iOS app in ASWebAuthenticationSession (`?in=app`). */
const inApp = () => typeof location !== "undefined" && new URLSearchParams(location.search).get("in") === "app";

/** Copies `value` synchronously before navigation so leaving the page for TestFlight can't cut it short. */
function copyText(value: string) {
  const field = document.createElement("textarea");
  field.value = value;
  field.setAttribute("readonly", "");
  field.style.position = "fixed";
  field.style.opacity = "0";
  document.body.append(field);
  field.select();
  field.setSelectionRange(0, value.length);
  let copied = false;
  try {
    copied = document.execCommand("copy");
  } catch {
    // Fallback below.
  }
  field.remove();
  if (copied) return Promise.resolve(true);
  return navigator.clipboard?.writeText(value).then(() => true, () => false) ?? Promise.resolve(false);
}

type Welcome = { name?: string; icon?: string | null; iconDark?: string | null; retention?: string; fatlineAccount?: true; oldPasskeysOff?: true };
function useWelcome() {
  const [info, setInfo] = useState<Welcome>({});
  useEffect(() => {
    const controller = new AbortController();
    void fetch("/api/v1/", { signal: controller.signal }).then(r => r.json() as Promise<Welcome>).then(setInfo).catch(() => {});
    return () => controller.abort();
  }, []);
  return info;
}

function Help({ retention }: { retention?: string }) {
  const card = useRef<HTMLDialogElement>(null);
  return <>
    <button class="ob-help" aria-label="Help" onClick={() => card.current?.showModal()}>?</button>
    <dialog class="ob-card" ref={card} onClick={event => { if (event.target === card.current) card.current?.close(); }}>
      <div>
        <h2 class="title">Help</h2>
        <p>Only members can see what you post.</p>
        <p>A passkey signs you in with Face ID or Touch ID. No email or password.</p>
        <p>iCloud Keychain makes your passkey available on your Mac and iPhone. In Chrome, choose iCloud Keychain when asked.</p>
        {iphoneApp && <p>On iPhone, get Fatline from TestFlight. Return here and tap Open Fatline to sign in.</p>}
        {retention && retention !== "forever" && <p>Posts disappear after {retention}.</p>}
        <button class="ob-btn" onClick={() => card.current?.close()}>Done</button>
      </div>
    </dialog>
  </>;
}

const openApp = () => `fatline://open?network=${encodeURIComponent(location.host)}`;

function PhoneActions({ joined = false }: { joined?: boolean }) {
  if (inApp() && joined) return <div class="ob-step"><a class="ob-btn" href={`fatline://joined?network=${encodeURIComponent(location.host)}`}>Back to Fatline</a></div>;
  return <div class="ob-step">
    <a class="ob-btn" href={openApp()}>Open Fatline</a>
    {iphoneApp && <a class="ob-quiet" href={iphoneApp} onClick={() => copyText(location.origin)}>Get Fatline</a>}
  </div>;
}

export function PhonePage() {
  const info = useWelcome();
  const name = info.name ?? location.hostname;
  return <div class="ob"><Help retention={info.retention} /><main class="ob-col">
    <div class="ob-mark"><Mark name={name} icon={info.icon} iconDark={info.iconDark} /></div>
    <h1 class="ob-disp">{name}</h1>
    {iphoneApp ? <PhoneActions /> : <p class="ob-det">{COMPUTERS}</p>}
  </main></div>;
}

function Code({ url, caption, icon }: { url?: string; caption: string; icon?: string | null }) {
  const [code, setCode] = useState<{ d: string; size: number } | null | "failed">(null);
  useEffect(() => {
    let current = true;
    setCode(null);
    if (url) void import("../lib/qr.ts").then(({ qrMatrix, qrPath }) => {
      const matrix = qrMatrix(url);
      if (current) setCode({ d: qrPath(matrix), size: matrix.length });
    }).catch(() => { if (current) setCode("failed"); });
    return () => void (current = false);
  }, [url]);
  if (code === "failed") return <p class="ob-det">Couldn’t load the QR code. Reload to try again.</p>;
  return <div class="ob-code">
    <div class="qr small" role="img" aria-label={caption} data-link={url}>
      {code && <svg viewBox={`0 0 ${code.size} ${code.size}`} shape-rendering="crispEdges"><path d={code.d} /></svg>}
      {code && icon && <img src={icon} alt="" onError={event => { event.currentTarget.hidden = true; }} />}
    </div>
    <p class="meta">{code ? caption : "Loading…"}</p>
  </div>;
}

export function SignIn() {
  const { link, offline, signInProblem } = useApp();
  const info = useWelcome();
  const [busy, setBusy] = useState(false);
  const [problem, setProblem] = useState(signInProblem);
  // A network with Fatline accounts takes that passkey first, and its own from before while they last.
  const [older, setOlder] = useState(false);
  const fatline = info.fatlineAccount === true;
  useEffect(() => {
    void startLink();
    readyPasskeySignIn();
    return stopLink;
  }, []);
  useEffect(() => { if (fatline) readyFatline("signin"); }, [fatline]);
  const usePasskey = async (own = false) => {
    setBusy(true);
    setProblem("");
    const trouble = fatline && !own ? await signInWithFatline() : await signInWithPasskey();
    if (trouble && fatline && !info.oldPasskeysOff) setOlder(true);
    setBusy(false);
    if (trouble) setProblem(trouble);
  };
  // Name-only networks already serve the browser tab's picture at /icon.
  const icon = info.icon === undefined && info.name ? "/icon" : info.icon;
  const name = info.name && info.name !== location.host ? info.name : "Fatline";
  return <div class="ob sign-in"><main class="ob-col">
    <h1 class="ob-disp">Sign in to {name}</h1>
    <div class="ob-step">
      <button class="ob-btn" disabled={busy || offline} onClick={() => void usePasskey()}>
        <Icon name="key" size={20} />{busy ? "Signing in…" : "Sign In with Passkey"}
      </button>
      {problem && <p class="ob-fn ob-err" role="alert">{problem}</p>}
      {older && <button class="ob-quiet" disabled={busy || offline} onClick={() => void usePasskey(true)}>Use an older passkey</button>}
    </div>
    {offline ? <p class="ob-det">You're offline. Try again when you're back.</p> : iphoneApp && <Code url={link?.url} icon={icon} caption="Or scan with Fatline" />}
  </main></div>;
}

function SafariPage({ name }: { name: string }) {
  const { invite } = useApp();
  const [copied, setCopied] = useState(false);
  return <div class="ob"><main class="ob-col">
    <div class="ob-mark"><Mark name={name} icon={invite?.icon} iconDark={invite?.iconDark} /></div>
    <h1 class="ob-disp">{name}</h1>
    <div class="ob-step">
      <a class="ob-btn" href={`x-safari-https://${location.host}${location.pathname}`}>Open in Safari</a>
      <button class="ob-quiet" onClick={() => void copyText(location.origin + location.pathname).then(setCopied)}>{copied ? "Copied" : "Copy link"}</button>
    </div>
  </main></div>;
}

/** An invite opened on a phone that has no way into this network, before a passkey is made there. */
function NoAppPage({ name, line }: { name: string; line: string }) {
  const { invite } = useApp();
  const [copied, setCopied] = useState(false);
  return <div class="ob"><main class="ob-col">
    <div class="ob-mark"><Mark name={name} icon={invite?.icon} iconDark={invite?.iconDark} /></div>
    <h1 class="ob-disp">{name}</h1>
    <p class="ob-det">{line}</p>
    <div class="ob-step"><button class="ob-btn" onClick={() => void copyText(location.origin + location.pathname).then(setCopied)}>{copied ? "Copied" : "Copy link"}</button></div>
  </main></div>;
}

export function JoinAccount() {
  const { invite, offline } = useApp();
  const info = useWelcome();
  const [typed, setTyped] = useState("");
  const [check, setCheck] = useState<NameCheck>({ state: "empty" });
  const [busy, setBusy] = useState(false);
  const [problem, setProblem] = useState("");
  const [blocked, setBlocked] = useState(onApplePhone() && !inApp() && !/Safari\//.test(navigator.userAgent));
  const asked = useRef("");
  const conditional = useRef<AbortController | null>(null);
  const signingIn = useRef(false);
  useEffect(readyToJoin, []);
  useEffect(() => {
    if (blocked || busy || typeof PublicKeyCredential === "undefined" || !PublicKeyCredential.isConditionalMediationAvailable) return;
    const controller = new AbortController();
    conditional.current = controller;
    void PublicKeyCredential.isConditionalMediationAvailable().then(async available => {
      if (!available || controller.signal.aborted) return;
      const error = await signInWithPasskey(controller.signal, () => {
        signingIn.current = true;
        setBusy(true);
      });
      if (error) {
        signingIn.current = false;
        setBusy(false);
        setProblem(error);
      }
    }).catch(() => {});
    return () => controller.abort();
  }, [blocked, busy]);
  useEffect(() => {
    const now = nameAtOnce(typed);
    asked.current = typed;
    if (now) return void setCheck(now);
    setCheck({ state: "checking", name: typed.trim().replace(/^@/, "").toLowerCase() });
    const timer = setTimeout(() => void checkUsername(typed).then(answer => asked.current === typed && setCheck(answer)), 300);
    return () => clearTimeout(timer);
  }, [typed]);
  const join = async (event: Event) => {
    event.preventDefault();
    if (busy || signingIn.current || check.state === "empty" || check.state === "problem") return;
    conditional.current?.abort();
    setBusy(true);
    setProblem("");
    const trouble = await joinWithPasskey(typed, () => { if (onApplePhone() && !inApp()) setBlocked(true); });
    setBusy(false);
    if (trouble) setProblem(trouble);
  };
  const name = invite?.name ?? location.host;
  if (onPhone() && !inApp() && !iphoneApp) return <NoAppPage name={name} line={COMPUTERS} />;
  if (onAndroid()) return <NoAppPage name={name} line={NO_ANDROID} />;
  if (blocked) return <SafariPage name={name} />;
  return <div class="ob"><Help retention={info.retention} /><main class="ob-col">
    <div class="ob-mark"><Mark name={name} icon={invite?.icon} iconDark={invite?.iconDark} /></div>
    <h1 class="ob-disp">{name}</h1>
    <form class="ob-form" onSubmit={event => void join(event)}>
      <div class="ob-fld">
        <span class="at" aria-hidden="true">@</span>
        <input id="join-username" type="text" placeholder="username" aria-label="Username" value={typed} maxLength={40} autocomplete="username webauthn" autocapitalize="none" spellcheck={false} aria-describedby="join-username-line" onInput={event => { setTyped(event.currentTarget.value); setProblem(""); }} />
        {check.state === "free" && <span class="ok" role="img" aria-label="Free"><Icon name="check" size={20} /></span>}
      </div>
      <p class="ob-meta" id="join-username-line" aria-live="polite">{nameLine(check)}</p>
      <button class="ob-btn" type="submit" disabled={busy || check.state === "empty" || check.state === "problem"}>
        <Icon name="face" size={20} />{signingIn.current ? "Signing in…" : busy ? "Joining…" : "Create a passkey"}
      </button>
      {(problem || offline) && <p class="ob-meta ob-err" role="alert">{problem || "You're offline. Try again when you're back."}</p>}
    </form>
    <a class="ob-quiet" href="/">Sign in</a>
  </main></div>;
}

/** Fatline's own mark, the app's icon. */
function FatlineMark() {
  return <svg class="mark" viewBox="0 0 128 128" aria-hidden="true"><path fill="#0A2F1D" d="M0 0h128v128H0z"/>
    <path fill="#FDFBF7" d="M30 96V59a34 34 0 0 1 68 0v37H30Z"/><path fill="#17462F" d="M39 87h50V59a25 25 0 0 0-50 0v28Z"/>
    <circle fill="#D4AF37" cx="69" cy="53" r="6"/><path fill="#759581" d="M39 78.5c15-8.5 34-10.5 50-4.5v13H39Z"/></svg>;
}

/** A network's picture, or for one without, its letter over an arch and a sun in colors its name picks. */
function JoinMark({ name, icon, iconDark }: { name: string; icon?: string | null; iconDark?: string | null }) {
  if (icon) return <Mark name={name} icon={icon} iconDark={iconDark} />;
  const { sun, arch, letter, paper } = DOORWAY;
  const colors = tileColors(name);
  return <svg class="mark" viewBox="0 0 96 96" aria-hidden="true">
    <path fill={colors.ground} d="M0 0h96v96H0z" /><circle fill={colors.sun} cx={sun.x} cy={sun.y} r={sun.r} />
    <path fill={colors.arch} d={`M${arch.x - arch.r} 96V${arch.y}a${arch.r} ${arch.r} 0 0 1 ${2 * arch.r} 0V96Z`} />
    <text x="48" y={letter.baseline} text-anchor="middle" fill={paper}>{([...name.trim()][0] ?? "F").toUpperCase()}</text>
  </svg>;
}

/**
 * One page of joining with a Fatline passkey: the network's picture, a title and a line, then the main button and
 * what's under it. Each has one place on every page, whatever else the page holds. A field sits halfway between
 * the title and the main button. Two text sizes, two weights.
 */
function JoinStep({ title, about, line, wrong, children, field, height, onBack, onSubmit }: {
  title: string; about?: string; line?: ComponentChildren; wrong?: boolean; children: ComponentChildren; field?: ComponentChildren; height?: number; onBack?: () => void; onSubmit?: (event: Event) => void;
}) {
  const { done, network, invite } = useApp();
  const says = <div id="join-line" class={`join-say${wrong ? " ob-err" : ""}`} role={wrong ? "alert" : "status"}>{line}</div>;
  const inside = <>
    {onBack && <button class="join-back" type="button" aria-label="Back" onClick={onBack}><Icon name="back" /></button>}
    <header>
      <JoinMark name={done?.name ?? invite?.name ?? location.host} icon={network?.icon ?? invite?.icon} iconDark={network?.iconDark ?? invite?.iconDark} />
      <h1>{title}</h1>
    </header>
    {field ? <div class="join-mid field"><p class="join-say join-about">{about}</p>{field}{says}</div> : <div class="join-mid">{says}</div>}
    <footer>{children}</footer>
  </>;
  const look = { class: `join-step${height ? height < 340 ? " typing tight" : " typing" : ""}`, style: height ? { "--h": `${height}px` } : undefined };
  return <div class="ob join">{onSubmit ? <form {...look} onSubmit={onSubmit}>{inside}</form> : <main {...look}>{inside}</main>}</div>;
}

const COMPUTERS = "This network works on a computer. Open this link there.";
const NO_ANDROID = "There’s no Android app yet. Use an iPhone or a computer.";
const NEEDS_IOS = "Fatline needs iOS 27. Update your iPhone first.";

/** What Fatline can and can't see. The privacy page says the same: change them together. */
function HowItWorks({ words = "How it works" }: { words?: string }) {
  const card = useRef<HTMLDialogElement>(null);
  return <>
    <button type="button" onClick={() => card.current?.showModal()}>{words}</button>
    <dialog class="ob-card" ref={card} aria-label="How it works" onClick={event => { if (event.target === card.current) card.current?.close(); }}>
      <div class="how">
        <header><h2>How it works</h2><button class="how-x" type="button" aria-label="Close" onClick={() => card.current?.close()}><Icon name="x" /></button></header>
        <p>Each network is privately hosted. A universal passkey is used to sign in to all of your networks.</p>
        <section><Icon name="eye" size={20} /><div><h3>Fatline can see</h3><p>Your username</p><p>Which networks you join and when</p></div></section>
        <section><Icon name="eyeOff" size={20} /><div><h3>Fatline can’t see</h3><p>Your posts</p><p>Your passkey or your face</p><p>Your email or phone</p></div></section>
        <footer>Each network’s admin can see its posts.</footer>
      </div>
    </dialog>
  </>;
}

/**
 * How much of the page shows above the keyboard, so the buttons at its foot ride over it. As the keyboard opens,
 * iOS also moves the page up to show the field, which would leave the title under the bar at the top: the page
 * goes back to its start, and `--top` follows what iOS still shows lower down.
 */
function useShownHeight() {
  const [height, setHeight] = useState<number | undefined>(undefined);
  useEffect(() => {
    const view = window.visualViewport;
    if (!view) return;
    const page = document.documentElement;
    const look = () => {
      // By the zoom too, so zooming in isn't taken for a keyboard.
      const typing = page.clientHeight - view.height * view.scale > 100;
      setHeight(typing ? view.height : undefined);
      // On a phone on its side there's less room than the title, field and button need, so it stays free to move.
      const held = typing && view.height >= 193;
      if (held && scrollY > 0) scrollTo(0, 0);
      page.style.setProperty("--top", held ? `${view.offsetTop}px` : "0px");
    };
    view.addEventListener("resize", look);
    view.addEventListener("scroll", look);
    return () => {
      view.removeEventListener("resize", look);
      view.removeEventListener("scroll", look);
      page.style.removeProperty("--top");
    };
  }, []);
  return height;
}

/**
 * An invite to a network with Fatline accounts: new to Fatline, or using it already. The second asks for the
 * Fatline passkey, and goes on to making one when none was given: members of a network from before Fatline
 * passkeys have none. That page always offers to use one again, so nobody is led into a second.
 */
export function FatlineJoin() {
  const { invite, offline } = useApp();
  const [step, setStep] = useState<"land" | "create" | "rename">("land");
  const [typed, setTyped] = useState("");
  const [check, setCheck] = useState<NameCheck>({ state: "empty" });
  const [busy, setBusy] = useState(false);
  const [problem, setProblem] = useState("");
  /** Why the account's usual username won't do here. */
  const [taken, setTaken] = useState("");
  /** How many times they've said they use Fatline and given no passkey. The page offers their Fatline one, then this network's own, by turns. */
  const [tries, setTries] = useState(0);
  const [blocked, setBlocked] = useState(onApplePhone() && !inApp() && !/Safari\//.test(navigator.userAgent));
  const asked = useRef("");
  const conditional = useRef<AbortController | null>(null);
  const picking = useRef(false);
  const height = useShownHeight();
  useEffect(() => {
    readyToJoin();
    readyFatline("join");
  }, []);
  const refused = () => { if (onApplePhone() && !inApp()) setBlocked(true); };
  const settle = (trouble: FatlineTrouble, from: typeof step) => {
    picking.current = false;
    setBusy(false);
    if (!trouble) return;
    if (trouble.taken !== undefined && from === "land") {
      setTaken(trouble.words);
      setTyped("");
      setStep("rename");
    } else if (trouble.cancelled && from === "land") {
      setTries(now => now + 1);
      if (step === "land") go("create");
    }
    else setProblem(trouble.words);
  };
  // The offer's challenge lasts five minutes. It's asked for again as they type, when no prompt can be open to close.
  const [round, setRound] = useState(0);
  const offered = useRef(0);
  const renew = () => {
    if (step !== "create" || busy || picking.current || Date.now() - offered.current < 4 * 60_000) return;
    offered.current = Date.now();
    readyFatline("join");
    setRound(now => now + 1);
  };
  // The keyboard offers a saved passkey over the username, for someone who has an account and tapped Create Account.
  useEffect(() => {
    if (step !== "create" || blocked || busy || typeof PublicKeyCredential === "undefined" || !PublicKeyCredential.isConditionalMediationAvailable) return;
    const controller = new AbortController();
    conditional.current = controller;
    void PublicKeyCredential.isConditionalMediationAvailable().then(async available => {
      if (!available || controller.signal.aborted) return;
      const trouble = await useFatline({ conditional: controller.signal, selected: () => {
        picking.current = true;
        setBusy(true);
      } });
      if (trouble) settle(trouble, "land");
    }).catch(() => {});
    return () => { if (!picking.current) controller.abort(); };
  }, [step, blocked, busy, round]);
  useEffect(() => {
    const now = nameAtOnce(typed);
    asked.current = typed;
    if (now) return void setCheck(now);
    setCheck({ state: "checking", name: typed.trim().replace(/^@/, "").toLowerCase() });
    const timer = setTimeout(() => void checkUsername(typed).then(answer => asked.current === typed && setCheck(answer)), 300);
    return () => clearTimeout(timer);
  }, [typed]);
  const name = invite?.name ?? location.host;
  const go = (next: typeof step) => {
    setProblem("");
    if (next === "create") {
      offered.current = Date.now();
      readyFatline("join");
    }
    setStep(next);
  };
  const signIn = async () => {
    if (busy) return;
    conditional.current?.abort();
    setBusy(true);
    setProblem("");
    const trouble = await useFatline();
    settle(trouble, "land");
  };
  // Asked ahead, so the tap goes straight to the prompt.
  const offersOlder = !!invite?.oldPasskeys && (step === "rename" || (step === "create" && tries > 0 && tries % 2 === 0));
  useEffect(() => { if (offersOlder) readyPasskeySignIn(); }, [offersOlder]);
  // A member from before Fatline passkeys has only this network's own, and mustn't join twice.
  const useOlder = async () => {
    if (busy) return;
    setBusy(true);
    setProblem("");
    const trouble = await signInWithPasskey();
    setBusy(false);
    if (!trouble) return;
    setProblem(trouble);
    setTries(now => now + 1);
  };
  const older = offersOlder && <button class="join-text" type="button" disabled={busy} onClick={() => void useOlder()}>I’m already in {name}</button>;
  const join = async (event: Event) => {
    event.preventDefault();
    if (busy || picking.current || check.state === "empty" || check.state === "problem") return;
    conditional.current?.abort();
    setBusy(true);
    setProblem("");
    settle(await joinWithFatline(typed, refused), step);
  };
  if (onAndroid()) return <JoinStep title={`Join ${name}`} line={NO_ANDROID}><CopyLink /></JoinStep>;
  if (blocked) return <JoinStep title={`Join ${name}`}><a class="ob-btn" href={`x-safari-https://${location.host}${location.pathname}`}>Open in Safari</a><CopyLink out /></JoinStep>;
  const alert = problem || (offline ? "You're offline. Try again when you're back." : "");
  if (step === "land") return <JoinStep title={`Join ${name}`} wrong={!!alert}
    line={alert || (oldPhone() ? NEEDS_IOS : <>{name} is a private network on Fatline, an app for private social networks. <HowItWorks words="Learn more" /></>)}>
    <button class="ob-btn" type="button" disabled={busy} onClick={() => { setTries(0); go("create"); }}>I’m new to Fatline</button>
    <button class="ob-btn out" type="button" disabled={busy} onClick={() => void signIn()}>{busy ? "Signing in…" : "I’m already on a Fatline network"}</button>
  </JoinStep>;
  const rename = step === "rename";
  const nameTaken = check.state === "problem" && check.problem === "taken";
  const field = <div class="ob-fld">
    <span class="at" aria-hidden="true">@</span>
    <input id="join-username" type="text" placeholder="username" aria-label="Username" value={typed} maxLength={40} autocomplete={rename ? "username" : "username webauthn"} autocapitalize="none" spellcheck={false} aria-describedby="join-line" onInput={event => { setTyped(event.currentTarget.value); setProblem(""); renew(); }} />
    {check.state === "free" && <span class="ok" role="img" aria-label="Free"><Icon name="check" size={20} /></span>}
  </div>;
  return <JoinStep title="Pick a username" about="Usernames are unique to each network. The Fatline app can see your username and networks you join, but not your posts." line={alert || nameLine(check) || (rename ? taken : tries ? "One passkey, for every network." : "")} wrong={!!alert || check.state === "problem"}
    field={field} height={height} onBack={() => { if (!busy) go("land"); }} onSubmit={event => void join(event)}>
    <button class="ob-btn" type="submit" disabled={busy || check.state === "empty" || check.state === "problem"}>{busy ? "Joining…" : rename ? `Join ${name}` : "Create passkey"}</button>
    {!rename && !older && (tries > 0 || nameTaken) && <button class="join-text" type="button" disabled={busy} onClick={() => void signIn()}>I already have one</button>}
    {older}
  </JoinStep>;
}

function CopyLink({ out }: { out?: boolean }) {
  const [copied, setCopied] = useState(false);
  return <button class={`ob-btn${out ? " out" : ""}`} type="button" onClick={() => void copyText(location.origin + location.pathname).then(setCopied)}>{copied ? "Copied" : "Copy link"}</button>;
}

/** Joined with a Fatline passkey. Someone new is sent for the app first, and someone who had an account straight into it. */
function FatlineDone() {
  const { done } = useApp();
  if (!done) return null;
  const phone = onApplePhone() || inApp();
  const open = inApp() ? `fatline://joined?network=${encodeURIComponent(location.host)}` : openApp();
  const get = (first: boolean) => iphoneApp && <a class={`ob-btn${first ? "" : " out"}`} href={iphoneApp} onClick={() => copyText(location.origin)}>Get Fatline</a>;
  const into = (first: boolean) => <a class={`ob-btn${first ? "" : " out"}`} href={open}>Open Fatline</a>;
  return <JoinStep title="You’re in" line={oldPhone() ? NEEDS_IOS : !phone && iphoneApp && <Code url={location.origin + "/"} caption="On your iPhone" />}>
    {!phone ? <button class="ob-btn" type="button" onClick={() => void enterApp()}>Open {done.name}</button>
      : inApp() ? into(true)
      : done.fatline === "new" ? <>{get(true)}{into(false)}</> : <>{into(true)}{get(false)}</>}
  </JoinStep>;
}

export function DonePage() {
  const { done, fid } = useApp();
  if (!done) return null;
  if (done.fatline) return <FatlineDone />;
  return <div class="ob"><Help retention={done.retention} /><main class="ob-col">
    <Avatar fid={fid} username={done.username} size={96} />
    <h1 class="ob-disp">You’re in</h1>
    {iphoneApp && oldPhone() && <p class="ob-det">{NEEDS_IOS}</p>}
    {inApp() || (iphoneApp && onApplePhone()) ? <PhoneActions joined /> : <>
      <div class="ob-step"><button class="ob-btn" onClick={() => void enterApp()}>Open {done.name}</button></div>
      {iphoneApp && <Code url={location.origin + "/"} caption="On your iPhone" />}
    </>}
  </main></div>;
}

/**
 * Lost passkey, opened from the admin's welcome-back link. Browser is signed in; tap Save a Passkey to create a
 * new passkey and move to the done page.
 */
export function WelcomeBackPasskey() {
  const { welcomeBackUser, fid, network } = useApp();
  const [busy, setBusy] = useState(false);
  const [problem, setProblem] = useState("");
  const username = welcomeBackUser?.username ?? "";
  const name = welcomeBackUser?.name ?? location.host;
  const save = async () => {
    setBusy(true);
    setProblem("");
    const trouble = await saveWelcomeBackPasskey();
    setBusy(false);
    if (trouble) setProblem(trouble);
  };
  // Which passkey to save is the network's to say. This browser is signed in already.
  if (!network) return <div class="ob"><main class="ob-col">
    <Avatar fid={fid} username={username} size={96} />
    <h1 class="ob-disp">{username ? `Welcome back, @${username}` : "Welcome back"}</h1>
    <p class="ob-det">The network didn’t answer. Try again to finish signing in.</p>
    <div class="ob-step"><button class="ob-btn" type="button" disabled={busy} onClick={() => { setBusy(true); void retryWelcomeBack().finally(() => setBusy(false)); }}>{busy ? "Trying…" : "Try Again"}</button></div>
  </main></div>;
  if (network.fatlineAccount) return <WelcomeBackFatline username={username} name={name} />;
  return (
    <div class="ob">
      <Help retention={network.retention} />
      <main class="ob-col">
        <Avatar fid={fid} username={username} size={96} />
        <h1 class="ob-disp">{username ? `Welcome back, @${username}` : "Welcome back"}</h1>
        <p class="ob-det">Save a new passkey to get back in to {name}.</p>
        <div class="ob-step">
          <button class="ob-btn" type="button" disabled={busy} onClick={() => void save()}>
            <Icon name="face" size={20} />
            {busy ? "Saving…" : "Save a Passkey"}
          </button>
          {problem ? <p class="ob-fn ob-err" role="alert">{problem}</p> : null}
        </div>
      </main>
    </div>
  );
}

/**
 * The same, on a network that takes the Fatline passkey: one passkey for every network, so someone who has one
 * already is offered that beside making one, as on an invite's page.
 */
function WelcomeBackFatline({ username, name }: { username: string; name: string }) {
  const { network, offline } = useApp();
  const [busy, setBusy] = useState<"make" | "use" | null>(null);
  const [problem, setProblem] = useState("");
  const go = async (how: "make" | "use") => {
    setBusy(how);
    setProblem("");
    const trouble = await linkWelcomeBack(how === "make");
    setBusy(null);
    if (trouble) setProblem(trouble);
  };
  const alert = problem || (offline ? "You're offline. Try again when you're back." : "");
  return <div class="ob join"><main class="join-page">
    <div class="join-top done">
      <Mark name={name} icon={network?.icon} iconDark={network?.iconDark} />
      <h1 class="ob-disp">{username ? `Welcome back, @${username}` : "Welcome back"}</h1>
      <p class="ob-det">Create your Fatline passkey to sign in to {name} next time. If you already have one, use that.</p>
    </div>
    <div class="join-foot">
      <button class="ob-btn" type="button" disabled={!!busy} onClick={() => void go("make")}><Icon name="face" size={20} />{busy === "make" ? "Saving…" : "Create passkey"}</button>
      <button class="ob-btn out" type="button" disabled={!!busy} onClick={() => void go("use")}>{busy === "use" ? "Checking…" : "Use my Fatline passkey"}</button>
      <div class="join-line">{alert ? <p class="ob-err" role="alert">{alert}</p> : <HowItWorks />}</div>
    </div>
  </main></div>;
}

/**
 * Set Up, on a network that requires the Fatline passkey, for a member signed in here without one. No way past
 * it but a try that failed, or two closed, so a passkey that can't be made locks nobody out.
 */
export function SetUpRequired() {
  const { network, offline } = useApp();
  const [busy, setBusy] = useState<"make" | "use" | null>(null);
  const [problem, setProblem] = useState("");
  const [tries, setTries] = useState(0);
  const go = async (how: "make" | "use") => {
    setBusy(how);
    setProblem("");
    const trouble = await setUpFatline(how === "make");
    setBusy(null);
    if (!trouble) return;
    setProblem(trouble.words);
    // A browser that can't make one may only ever say it was closed, so a second try counts whatever it says.
    setTries(now => now + (trouble.cancelled ? 1 : 2));
  };
  const name = network?.name ?? location.host;
  const alert = problem || (offline ? "You're offline. Try again when you're back." : "");
  return <div class="ob join"><main class="join-page">
    <div class="join-top done">
      <Mark name={name} icon={network?.icon} iconDark={network?.iconDark} />
      <h1 class="ob-disp">Set up your Fatline passkey</h1>
      <p class="ob-det">{name} needs it from now on. Your account and posts stay just as they are.</p>
    </div>
    <div class="join-foot">
      <button class="ob-btn" type="button" disabled={!!busy} onClick={() => void go("make")}><Icon name="face" size={20} />{busy === "make" ? "Saving…" : "Create passkey"}</button>
      <button class="ob-btn out" type="button" disabled={!!busy} onClick={() => void go("use")}>{busy === "use" ? "Checking…" : "Use my Fatline passkey"}</button>
      {tries > 1 && <button class="ob-btn out" type="button" disabled={!!busy} onClick={() => void skipSetUp()}>Continue for now</button>}
      <div class="join-line">{alert ? <p class="ob-err" role="alert">{alert}</p> : <HowItWorks />}</div>
    </div>
  </main></div>;
}

/**
 * Used, expired, revoked, or invalid invite link. No QR code.
 */
export function DeadInvite() {
  const { inviteDead } = useApp();
  const code = inviteDead?.code ?? "";
  const heading = code === "invite-used" ? "Invite was used" : code === "invite-expired" ? "Invite expired" : code === "invite-full" ? "Invite full" : "Invite turned off";
  return <div class="ob"><main class="ob-col">
    <div class="ob-mark"><FatlineMark /></div>
    <h1 class="ob-disp">{heading}</h1>
    {iphoneApp || inApp() ? <a class="ob-quiet" href={openApp()}>Open Fatline</a> : !onPhone() && <a class="ob-quiet" href="/">Sign in</a>}
  </main></div>;
}

/**
 * `/app-signin`: App-initiated passkey sign-in for self-hosted networks (ASWebAuthenticationSession).
 * Safari wants a tap before WebAuthn; runs `navigator.credentials.get`, then hands the answer to the app
 * at `fatline://signedin`. The app signs in with it; this page never does.
 */
export function AppSignIn() {
  const { appSignIn } = useApp();
  const [busy, setBusy] = useState(false);
  const [problem, setProblem] = useState("");
  const go = async () => {
    setBusy(true);
    setProblem("");
    const trouble = await runAppSignIn();
    setBusy(false);
    if (trouble) setProblem(trouble);
  };
  return (
    <div class="ob">
      <main class="ob-col">
        <div class="ob-mark"><Mark name="Fatline" /></div>
        <h1 class="ob-disp">Sign in</h1>
        <p class="ob-det">{appSignIn ? location.host : "This sign-in link isn’t complete. Go back to Fatline and try again."}</p>
        {appSignIn ? (
          <div class="ob-step">
            <button class="ob-btn" type="button" disabled={busy} onClick={() => void go()}>
              <Icon name="face" size={20} />
              {busy ? "Signing in…" : "Sign In with Passkey"}
            </button>
            {problem ? <p class="ob-fn ob-err" role="alert">{problem}</p> : null}
          </div>
        ) : null}
      </main>
    </div>
  );
}

/** An invite link while its answer comes, or why it couldn't be read, with Try Again. */
export function InviteWait() {
  const { inviteState, path } = useApp();
  const code = route(path).invite ?? "";
  if (inviteState === "loading") {
    return (
      <div class="ob">
        <main class="ob-col">
          <div class="ob-mark"><Mark name="Fatline" /></div>
          <h1 class="ob-disp">Opening your invite</h1>
          <p class="ob-det">One moment.</p>
        </main>
      </div>
    );
  }
  const line = inviteState === "offline"
    ? "You're offline. Try again when you're back."
    : inviteState === "busy"
      ? "Lots of sign-ins from this address. Try again in a minute."
      : "The network didn't answer. Try again.";
  return (
    <div class="ob">
      <main class="ob-col">
        <div class="ob-mark"><Mark name="Fatline" /></div>
        <h1 class="ob-disp">Couldn’t open the invite</h1>
        <p class="ob-det">{line}</p>
        <div class="ob-step">
          <button class="ob-btn" type="button" onClick={() => void previewInvite(code)}>Try Again</button>
        </div>
      </main>
    </div>
  );
}

function Notice(props: { title: string; line: string; note?: string; button: string; onClick: () => void; primary?: boolean }) {
  return (
    <div class="center">
      <main class="signin">
        <div class="group">
          <Mark name="Fatline" />
          <div class="head2"><h1 class="title">{props.title}</h1><p class="secondary">{props.line}</p></div>
        </div>
        <div class="group">
          <button class={`btn${props.primary ? "" : " out"}`} onClick={props.onClick}>{props.button}</button>
          {props.note ? <p class="meta">{props.note}</p> : null}
        </div>
      </main>
    </div>
  );
}

export function Waiting() {
  const { offline } = useApp();
  return <Notice title="Waiting for an admin" line="The network has your request. You're let in as soon as it's approved." note={offline ? "You're offline." : "The admin will see your username and picture."} button="Check Again" onClick={() => void checkAgain()} />;
}

export function NotApproved() {
  return <Notice title="Not approved" line="The network's admin didn't approve your request. Ask whoever invited you for a new link." button="Start Over" onClick={startOver} />;
}

export function Left() {
  const { left } = useApp();
  return <Notice title={left ? `You left ${left}` : "You left"} line="Your posts, replies, and likes there are deleted." note="To come back, open an invite link." button="Done" onClick={startOver} />;
}

export function SignedOut() {
  return <Notice title="You're signed out" line="This browser was signed out from another device." note="The posts kept on this computer were removed with it." button="Sign In" onClick={startOver} primary />;
}
