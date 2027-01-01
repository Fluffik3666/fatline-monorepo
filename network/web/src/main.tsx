import { lazy, Suspense } from "preact/compat";
import { render } from "preact";
import { useEffect } from "preact/hooks";
import { boot, readyToWrite, route } from "./app.ts";
import { useApp } from "./ui/bits.tsx";
import { ActivityColumn, BrowsersPane, FeedColumn, LeavePane, MembersColumn, Notice, PasskeysPane, ProfilePane, Rail, SettingsColumn, SignOutPane, ThreadPane, Viewer } from "./ui/columns.tsx";

const phoneHome = location.pathname === "/" && /Mobi|iPhone|iPad|iPod|Android/i.test(navigator.userAgent);
const Entry = lazy(() => import("./ui/entry.tsx"));
const ChatsColumn = lazy(() => import("./ui/chats.tsx").then((made) => ({ default: made.ChatsColumn })));
const Library = lazy(() => import("./ui/library.tsx"));

// Asked before anything is drawn: what this computer kept is on screen by the first frame, and the
// network's answers replace it as they arrive.
if (!phoneHome) void boot();
const VotersModal = lazy(() => import("./ui/voters.tsx"));
const MemberPane = lazy(() => import("./ui/member-pane.tsx"));
const StoryPane = lazy(() => import("./ui/story-pane.tsx"));

function App() {
  const { phase, path, story, voters, setUp } = useApp();
  useEffect(() => { if (phase === "in") readyToWrite(); }, [phase]);
  if (!phoneHome && phase === "loading") return null;
  if (phoneHome || phase !== "in" || setUp) return <Suspense fallback={null}><Entry phoneHome={phoneHome} /></Suspense>;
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

// The service worker keeps the desktop web app itself (never phonePage or invite pages).
if ("serviceWorker" in navigator && !/Mobi|iPhone|iPad|iPod|Android/i.test(navigator.userAgent)) {
  addEventListener("load", () => void navigator.serviceWorker.register("/sw.js").catch(() => {}));
}
