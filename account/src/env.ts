export interface Env {
  DB: D1Database;
  /** Seals challenges. A Worker secret, at least 32 characters. */
  CHALLENGE_SECRET: string;
  /** `on`: a passkey nobody has answers `unknown`. Anything else: `refused`. */
  SIGNAL_UNKNOWN?: string;
  /** `on`: the hourly job deletes accounts made in the app and never used on a network in 30 days. Anything else keeps them. */
  CLEAR_UNUSED?: string;
  /** Per address, for requests with no live session. */
  UNSIGNED: RateLimit;
  /** Per session. */
  SESSION: RateLimit;
  /** Per address, for passes, whatever session they come with. */
  PASSES: RateLimit;
  /** Per address, for starting a new account in the app. */
  CREATES: RateLimit;
}

/** What every passkey here belongs to. */
export const RP_ID = "fatline.tech";
/** Where the app's own passkey answers come from. */
export const APP_ORIGIN = "https://fatline.tech";

/**
 * Why a request was turned down, for the network or the app to put into words:
 * `too-late` a challenge or pass that's wrong, spent or expired; `unknown` a passkey nobody has;
 * `made` a passkey that was already made, by an answer too old to sign in with: use the passkey;
 * `refused` anything that doesn't check out; `copied` a passkey whose count of uses went down;
 * `no-network` a sign-in to a network the account isn't in; `signed-out` no live session.
 */
export type Code = "too-late" | "unknown" | "made" | "refused" | "copied" | "no-network" | "signed-out";

export class Refusal extends Error {
  readonly code: Code;

  constructor(code: Code) {
    super(code);
    this.code = code;
  }
}

export const refuse = (code: Code): never => {
  throw new Refusal(code);
};
