import { route } from "../app.ts";
import { useApp } from "./bits.tsx";
import { AppSignIn, PhonePage, DeadInvite, DonePage, FatlineJoin, InviteWait, JoinAccount, Left, NotApproved, SignedOut, SetUpRequired, SignIn, Waiting, WelcomeBackPasskey } from "./steps.tsx";

export default function Entry({ phoneHome }: { phoneHome: boolean }) {
  const { phase, path, inviteState, invite, setUp } = useApp();
  if (phoneHome) return <PhonePage />;
  if (phase === "done") return <DonePage />;
  if (phase === "welcomeback") return <WelcomeBackPasskey />;
  if (phase === "appsignin") return <AppSignIn />;
  if (phase === "out") {
    if (!route(path).invite) return <SignIn />;
    if (inviteState === "dead") return <DeadInvite />;
    if (inviteState !== "ready") return <InviteWait />;
    return invite?.fatline ? <FatlineJoin /> : <JoinAccount />;
  }
  if (phase === "pending") return <Waiting />;
  if (phase === "refused") return <NotApproved />;
  if (phase === "ended") return <SignedOut />;
  if (phase === "left") return <Left />;
  if (phase === "in" && setUp) return <SetUpRequired />;
  return null;
}
