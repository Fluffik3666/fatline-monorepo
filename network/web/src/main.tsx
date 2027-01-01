import { lazy, Suspense } from "preact/compat";
import { render } from "preact";
import { useEffect } from "preact/hooks";
import { boot, readyToWrite, route } from "./app.ts";
import { useApp } from "./ui/bits.tsx";
import { ActivityColumn, BrowsersPane, FeedColumn, LeavePane, MembersColumn, Notice, PasskeysPane, ProfilePane, Rail, SettingsColumn, SignOutPane, ThreadPane, Viewer } from "./ui/columns.tsx";

const Entry = lazy(() => import("./ui/entry.tsx"));
const ChatsColumn = lazy(() => import("./ui/chats.tsx").then((made) => ({ default: made.ChatsColumn })));
const Library = lazy(() => import("./ui/library.tsx"));

// Asked before anything is drawn: what this computer kept is on screen by the first frame, and the
// network's answers replace it as they arrive.
void boot();
const VotersModal = lazy(() => import("./ui/voters.tsx"));
const MemberPane = lazy(() => import("./ui/member-pane.tsx"));
const StoryPane = lazy(() => import("./ui/story-pane.tsx"));

function App() {
  const { phase, path, story, voters, setUp } = useApp();
  useEffect(() => { if (phase === "in") readyToWrite(); }, [phase]);
  if (phase === "loading") return null;
  if (phase !== "in" || setUp) return <Suspense fallback={null}><Entry /></Suspense>;
  const { main, post, member, browsers, passkeys, profile, signOut, leave } = route(path);
  return (
    <div class="app">
      <Rail />
      {main === "saved" || main === "search" ? <Suspense fallback={<main class="col" />}><Library key={main} savedOnly={main === "saved"} /></Suspense> : main === "chats" ? <Suspense fallback={<main class="col" />}><ChatsColumn /></Suspense> : main === "activity" ? <ActivityColumn /> : main === "members" ? <MembersColumn /> : main === "settings" ? <SettingsColumn /> : <FeedColumn />}
      {/* With nothing open the right column stays, empty, so the tab never moves when something opens. */}
      {story ? <Suspense fallback={<div class="pane" />}><StoryPane key={story} /></Suspense> : post ? <ThreadPane /> : member ? <Suspense fallback={<div class="pane" />}><MemberPane key={member} fid={member} /></Suspense> : browsers ? <BrowsersPane /> : passkeys ? <PasskeysPane /> : profile ? <ProfilePane /> : signOut ? <SignOutPane /> : leave ? <LeavePane /> : <div class="pane" />}
      <Viewer />
      {voters && <Suspense fallback={null}><VotersModal /></Suspense>}
      <Notice />
    </div>
  );
}

render(<App />, document.getElementById("app")!);

// What shows above a phone's keyboard, as the app's height (app.css), so a chat's field sits on the keyboard. iOS
// shrinks only this, and moves the page up behind it instead, which would take the chat's top off the screen.
const view = window.visualViewport;
if (view && matchMedia("(hover: none)").matches) {
  const fit = () => {
    // Zoomed in, the height is the zoom's, not the keyboard's.
    if (view.scale > 1.01) return;
    document.documentElement.style.setProperty("--shown", `${view.height}px`);
    if (document.querySelector(".app") && scrollY > 0) scrollTo(0, 0);
  };
  view.addEventListener("resize", fit);
  view.addEventListener("scroll", fit);
  fit();
}

// The service worker keeps the web app itself (never invite pages).
if ("serviceWorker" in navigator) {
  addEventListener("load", () => void navigator.serviceWorker.register("/sw.js").catch(() => {}));
}
