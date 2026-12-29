/**
 * The picture of a network that has none: its letter over a doorway and a sun, in colors its name picks.
 * The join page and the link preview draw the same one from this, in a 96 by 96 square.
 */
export const DOORWAY = { size: 96, sun: { x: 76, y: 21, r: 8 }, arch: { x: 48, y: 60, r: 38 }, letter: { size: 58, baseline: 78 }, paper: "#FDFBF7" } as const;

/** Ground, doorway, sun. */
const COLORS = [
  ["#8F3A22", "#C4603F", "#F2C078"], ["#1B3F66", "#3A72A8", "#F2C078"], ["#4E2550", "#86508A", "#F0B6A0"],
  ["#6E4310", "#B07A26", "#F6DFA4"], ["#0F4A4D", "#2F8583", "#F2C078"], ["#2F3170", "#5F63B5", "#F0B6A0"],
] as const;

export function tileColors(name: string) {
  const picked = [...name.trim().toLowerCase()].reduce((sum, each) => (sum * 31 + each.codePointAt(0)!) >>> 0, 7);
  const [ground, arch, sun] = COLORS[picked % COLORS.length]!;
  return { ground, arch, sun };
}
