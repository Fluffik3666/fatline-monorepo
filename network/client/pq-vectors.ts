import { accountText, networkKeyText, sessionText } from "../src/protocol/approvals.ts";
import { toHex } from "../src/protocol/protobuf.ts";
import { Ed25519Key, PQKey } from "./keys.ts";

const host = "friends.example.com";
const issued = 1762876800;

function makeCase(pq: PQKey, text: string) {
  return {
    seed: toHex(pq.seed),
    publicKey: toHex(pq.publicKey),
    hash: toHex(pq.hash),
    text,
    signature: pq.signText(text),
  };
}

const deviceKey = new Ed25519Key(new Uint8Array(32).fill(0x11));
const pq1 = new PQKey(new Uint8Array(32).fill(0x01));

const networkKey = new Ed25519Key(new Uint8Array(32).fill(0x22));
const pq2 = new PQKey(new Uint8Array(32).fill(0x02));

const nonce = toHex(new Uint8Array(16).fill(0xab));

const cases = [
  makeCase(pq1, accountText(host, "alice", deviceKey.publicKey, issued, pq1.hash)),
  makeCase(pq2, networkKeyText(host, 3, networkKey.publicKey, issued, pq2.hash)),
  makeCase(pq2, sessionText(host, 3, issued, nonce)),
];

console.log(JSON.stringify({ cases }, null, 2));
