// One local network for trying the web app in a browser. `npm run demo:web` builds the app, starts
// Pine Street at http://localhost:8800 (PORT changes it), fills it with posts, replies,
// likes, pictures, and activity for june, among it helen's reply to june's @feedback, and keeps
// running until Ctrl-C. Every account is one the network keeps, opened with an invite. Nothing leaves this
// computer. Its own port, so it runs beside `npm run demo:phone`.
//
// A browser signs in with a passkey, or by an iPhone scanning its code, so this stands in for the
// iPhone: the sign-in page's code holds a link, `http://localhost:8800/w/0x…`, also on the code as its
// `data-link`. Then
//   curl "http://127.0.0.1:8801/approve?key=0x…"            june's device approves that browser's key
//   curl "http://127.0.0.1:8801/approve?key=0x…&as=helen"   helen's does, the admin
//
// The invite's link joins with a username and a passkey, and the sign-in screen offers Use Your Passkey. Then
//   curl "http://127.0.0.1:8801/welcome-back"                helen's welcome-back link for nell, one of the network's own accounts
//   curl "http://127.0.0.1:8801/welcome-back?signOut=1"      the same, signing nell's devices out first
import { createServer } from "node:http";
import { fromHex } from "../src/protocol/protobuf.ts";
import { NetworkClient } from "./client.ts";
import { newPerson, plainPNG, startNetwork, TEST_PNG } from "./local.ts";
import type { Person } from "./local.ts";

const [helen, ava, jules, june, sam, sana, theo] = ["helen", "ava", "jules", "june", "sam", "sana", "theo"].map((name) => newPerson(name)) as [Person, Person, Person, Person, Person, Person, Person];
const network = await startNetwork({ port: Number(process.env.PORT) || 8800, pq: true, vars: { IPHONE_DOWNLOAD_URL: "https://testflight.apple.com/join/example" } });

/** Opens `person`'s account with `invite`, or the admin code, which makes helen the admin, and signs in. */
const member = async (person: Person, invite?: string) => {
  const client = await network.open(person, invite);
  await client.signIn();
  return client;
};

const h = await member(helen);
await h.updateSettings({ name: "Pine Street" });
const code = (await h.createInvite({ uses: null })).code;
const [a, j, ju, sn, t] = [await member(ava, code), await member(jules, code), await member(june, code), await member(sana, code), await member(theo, code)];
await h.updateProfile({ displayName: "Helen Okafor", bio: "Number 3. I run this, and the Saturday market." });
await t.updateProfile({ displayName: "Theo Marsh", bio: "Number 14, the blue door. Bikes, bread, and the tool library in the garage." });
await ju.updateProfile({ displayName: "June Park" });

await t.story({ text: "Anyone up for a ride before the market?" });
await h.story({ text: "Tables are up!", image: (await h.uploadImage(TEST_PNG, "image/png")).url });
const glove = await ju.post({ text: "Lost: one orange glove near the mailboxes. Left hand." });
for (const liker of [a, sn, t, h, j]) await liker.like({ fid: june.fid, hash: glove });
await h.reply({ fid: june.fid, hash: glove }, { text: "Found it on the fence by number 9. It's on your porch now." });
// Only pictures: a post of june's that's liked, and a reply to her. Activity shows the one at the row's end and the other in full.
const porch = await ju.post({ text: "", embeds: [{ url: (await ju.uploadImage(TEST_PNG, "image/png")).url }] });
for (const liker of [t, a]) await liker.like({ fid: june.fid, hash: porch });
await t.reply({ fid: june.fid, hash: glove }, { text: "", embeds: [{ url: (await t.uploadImage(TEST_PNG, "image/png")).url }] });
// A link with the card ava's iPhone would send for it, so the web leaves the link out of the text. Its
// picture is wide, so it goes across the top of the card.
const closures = "https://example.org/closures";
const closed = await a.post({ text: `Road closures for Sunday's 10K are posted. Alder and Third shut from 7 to 11, so move your car tonight. ${closures}`, embeds: [{ url: closures }] });
await a.sendPreviews(closed, [{ url: closures, title: "Sunday 10K: road closures", description: "Alder and Third are closed from 7 to 11 am. Cars left on the route are towed to the school lot.", image: (await a.uploadImage(plainPNG(1200, 630, [31, 122, 77]), "image/png")).id }]);
// A post on X, which shows as a quote does: its author's picture, name and handle, and its text's lines.
const onX = "https://x.com/ada/status/1";
const shared = await j.post({ text: `Worth a read. ${onX}`, embeds: [{ url: onX }] });
await j.sendPreviews(shared, [{ url: onX, title: "Ada Lovelace (@ada) on X", description: "Found a great bakery today.\n\nBread, rolls, pies, tarts, cakes\n\nOpen early on weekends.", image: (await j.uploadImage(plainPNG(400, 400, [84, 99, 90]), "image/png")).id }]);
// And a card with no picture, whose words fill it.
const market10k = "https://example.org/10k";
const signup = await t.post({ text: `Still room in the 10K if anyone wants to run it with me. ${market10k}`, embeds: [{ url: market10k }] });
await t.sendPreviews(signup, [{ url: market10k, title: "Pine Street 10K: sign up", description: "Sunday at 8. Entries close Friday at noon." }]);
await member(sam, code);
const cat = await sn.post({ text: "Grey cat with a red collar on Alder. She's on my porch with water. Anyone missing her?", embeds: [{ url: (await sn.uploadImage(TEST_PNG, "image/png")).url }] });
await a.reply({ fid: sana.fid, hash: cat }, { text: "That's Miso, from number 20. I'll text them." });
const market = await h.post({ text: "Farmers market moves to the school lot this Saturday. Same hours, 8 to 1." });
const bread = await sn.reply({ fid: helen.fid, hash: market }, { text: "Is the bread stall coming back? I've missed that sourdough all month." });
await j.reply({ fid: helen.fid, hash: market }, { text: "The school lot has far better parking. Good call." });
const tables = await ju.reply({ fid: helen.fid, hash: market }, { text: "Tables are covered. I have six in the garage." });
await sn.reply({ fid: june.fid, hash: tables }, { text: "Perfect, thank you. Can you drop them at the lot by 7:30?" });
await j.post({ text: "@june could we borrow your ladder on Sunday? Gutters again.", handles: new Map([["june", june.fid]]) });
for (const liker of [t, h]) await liker.like({ fid: june.fid, hash: tables });
await t.reply({ fid: sana.fid, hash: bread }, { text: "The bread stall is back too. He told me himself." });
await ju.like({ fid: theo.fid, hash: (await t.feed()).posts[0]!.hash }).catch(() => {});
// A post that ends with a link to a post here: the web app shows the quote's card and leaves the link out.
const gloveLink = `https://${network.host}/p/${glove}`;
await t.post({ text: `The glove made it home.\n\n${gloveLink}`, embeds: [{ url: gloveLink }] });
// june's feedback, which helen, the admin, answers with an ordinary reply: in june's
// Activity and under her post, and only june and helen see it in feeds (docs/NETWORK.md, Feedback).
await h.updateSettings({ feedback: true });
const asked = await ju.post({ text: "@feedback Clicking Home while I'm on it should go back to the top." });
await h.reply({ fid: june.fid, hash: asked }, { text: "Live now: click Home again to go to the top. Thanks, june!" });

// Conversations in the feed (docs/NETWORK.md): a plumber question whose older, longer reply is cut short;
// a block party with more than two replies, so faces and a count, the newest bringing its parent;
// sana's two-post run with a short and a long reply, both shown in full, and theo's long run
// with a short reply under it. Under recycling, a reply with three replies of its own:
// its pane shows the newest and faces for the rest. Posts are timed to the second, so where the newest
// matters, the next waits for the clock's next second.
const nextSecond = () => new Promise((done) => setTimeout(done, 1010 - (Date.now() % 1000)));
const recycling = await j.post({ text: "Recycling moves to Tuesdays from next week." });
const heads = await h.reply({ fid: jules.fid, hash: recycling }, { text: "Thanks for the heads up." });
for (const [client, text] of [[t, "Every Tuesday, or every other?"], [sn, "Every Tuesday, the council's letter says."], [a, "Good. The bins were overflowing."]] as const) {
  await nextSecond();
  await client.reply({ fid: helen.fid, hash: heads }, { text });
}
const plumber = await a.post({ text: "Anyone know a plumber who comes out on weekends? The kitchen tap has been dripping since Thursday." });
await t.reply({ fid: ava.fid, hash: plumber }, { text: "Marco, from number 31's cousin. He came on a Sunday last spring, fixed it in twenty minutes, and only charged for the part. I'll text you his number." });
await nextSecond();
await h.reply({ fid: ava.fid, hash: plumber }, { text: "Seconding Marco." });
const party = await h.post({ text: "Block party on the 14th? I'll ask the council to close Alder from noon to dusk." });
await a.reply({ fid: helen.fid, hash: party }, { text: "Count me in." });
await nextSecond();
const grill = await j.reply({ fid: helen.fid, hash: party }, { text: "I'll bring the grill." });
await nextSecond();
await t.reply({ fid: helen.fid, hash: party }, { text: "Yes, and the tool library can lend tables and the big extension cord." });
await nextSecond();
await sn.reply({ fid: helen.fid, hash: party }, { text: "Love this. I can run a table for the kids: chalk, bubbles, and the face paint left over from the school fair." });
await nextSecond();
await a.reply({ fid: jules.fid, hash: grill }, { text: "I'll bring charcoal, then." });
const ladder = await sn.post({ text: "Who has a ladder tall enough for a second-floor gutter?" });
const ladderRun = await sn.reply({ fid: sana.fid, hash: ladder }, { text: "Mine stops a foot short, and I'd rather not stand on the top rung." });
await nextSecond();
const sevens = await j.reply({ fid: sana.fid, hash: ladder }, { text: "Mine reaches. Number 7, the garage is open." });
await ju.like({ fid: jules.fid, hash: sevens });
await nextSecond();
await h.reply({ fid: sana.fid, hash: ladderRun }, { text: "Please don't. The tool library has a three-section extension ladder now, and theo will help you foot it if you ask him on Saturday morning." });
const tools = await t.post({ text: "Spent the weekend sorting the tool library in my garage. A few things I learned, for anyone who borrows from it, or wants to start one on their own street." });
let tip = tools;
for (const text of [
  "Label every shelf. People put things back where they found them only when they can see where that was, and a strip of tape with a word on it is enough.",
  "Keep a notebook by the door. Nobody used the sign-out sheet on the clipboard, but everyone writes in a notebook, and they write more than they need to.",
  "The drill everyone asks for is the one with the dead battery. Buy a second battery before you buy a second drill.",
  "Next weekend: a bench for sharpening, a shelf just for ladders, and a box for things people return broken, no questions asked.",
]) tip = await t.reply({ fid: theo.fid, hash: tip }, { text });
await nextSecond();
await a.reply({ fid: theo.fid, hash: tools }, { text: "Labels are the whole trick." });

// Polls: a four-option poll with votes (june hasn't voted yet), a two-option poll with
// 40-character options, and a poll with no votes yet.
const dinner = await h.poll({ text: "Friday dinner on the block?", options: ["Tartine Manufactory", "Zuni Café", "Nopa", "Foreign Cinema"] });
await h.vote({ fid: helen.fid, hash: dinner }, 0);
await a.vote({ fid: helen.fid, hash: dinner }, 0);
await j.vote({ fid: helen.fid, hash: dinner }, 1);
await sn.vote({ fid: helen.fid, hash: dinner }, 2);
const longPoll = await t.poll({
  text: "Where should the tool library's extra bench go?",
  options: ["Along the back wall beside the big lathe", "Under the window near the garden shelves"],
});
await t.vote({ fid: theo.fid, hash: longPoll }, 0);
await a.poll({ text: "Coffee cart at the Saturday market?", options: ["Yes, every week", "Once a month"] });

// A stand-in for the iPhone that scans the sign-in code: june's device, or helen's, approves a browser's key.
let nell: NetworkClient | undefined;
const control = createServer(async (request, response) => {
  const url = new URL(request.url ?? "/", "http://control");
  try {
    if (url.pathname === "/approve") {
      const key = fromHex(url.searchParams.get("key") ?? "");
      if (key?.length !== 32) throw new Error("key should be the 0x… in the sign-in link");
      const who = url.searchParams.get("as");
      const device = who === "helen" ? h : ju;
      const pqParam = url.searchParams.get("pq") ?? "";
      const pq = /^0x[0-9a-fA-F]{64}$/.test(pqParam) ? fromHex(pqParam)! : undefined;
      response.end(`${await device.approveBrowser(key, url.searchParams.get("name") ?? "Chrome on Mac", { pq })}\n`);
    } else if (url.pathname === "/invite") {
      const uses = url.searchParams.has("uses") ? Number(url.searchParams.get("uses")) : 1;
      response.end(`${(await h.createInvite({ uses: Number.isFinite(uses) ? uses : 1 })).code}\n`);
    } else if (url.pathname === "/welcome-back") {
      // nell, one of the network's own accounts, opened the first time and signed in on a phone she then loses.
      nell ??= await NetworkClient.openAccount(network.host, { invite: code, username: "nell", pq: true });
      response.end(`${(await h.welcomeBack(nell.fid, { signOut: url.searchParams.has("signOut") })).link}\n`);
    } else {
      response.statusCode = 404;
      response.end("approve?key=0x…, invite or welcome-back\n");
    }
  } catch (error) {
    response.statusCode = 500;
    response.end(`${error}\n`);
  }
}).listen((Number(process.env.PORT) || 8800) + 1, "127.0.0.1");

const standIn = `http://127.0.0.1:${(Number(process.env.PORT) || 8800) + 1}`;
console.log(`Pine Street is running with the web app: http://${network.host}

A browser signs in with a passkey, or when an iPhone scans its code. To stand in for the iPhone, copy
the 0x… key from the sign-in page's link (the code's data-link), then:
  curl "${standIn}/approve?key=0x…"            june, a member, approves this browser
  curl "${standIn}/approve?key=0x…&as=helen"   helen does, the admin
  curl "${standIn}/update"                      fatline.tech posts an update (three, then ?headline=…&where=web)

An invite's link, for the "Join Pine Street" screen, which joins with a username and a passkey:
http://${network.host}/i/${code}
  curl "${standIn}/welcome-back"                a welcome-back link for nell, good once (?signOut=1 signs her devices out first)

Ctrl-C stops it.`);

process.once("SIGINT", async () => {
  control.close();
  await network.stop();
  process.exit(0);
});
