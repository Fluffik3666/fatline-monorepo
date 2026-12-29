import { STORY_SECONDS } from "../../../src/protocol/text.ts";
import { state } from "../app.ts";

export function live() {
  return (state.stories?.people ?? []).map(p => ({
    ...p, stories: p.stories.filter(s => s.time + STORY_SECONDS > Date.now() / 1000),
  })).filter(p => p.stories.length);
}
