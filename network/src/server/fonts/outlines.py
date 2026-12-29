"""Writes ../cardglyphs.ts: the shapes card.ts draws an invite's picture with, from the fonts here.
pip install fonttools brotli uharfbuzz && python3 outlines.py"""
import json, os
from fontTools.ttLib import TTFont
from fontTools.pens.svgPathPen import SVGPathPen
from fontTools.pens.transformPen import TransformPen
import uharfbuzz as hb

HERE = os.path.dirname(os.path.abspath(__file__))


def load(name):
    font = TTFont(os.path.join(HERE, f"Inter-{name}.woff2"))
    font.flavor = None
    path = f"/tmp/Inter-{name}.ttf"
    font.save(path)
    return font, hb.Font(hb.Face(open(path, "rb").read()))


def shape(shaper, text):
    buffer = hb.Buffer()
    buffer.add_str(text)
    buffer.guess_segment_properties()
    hb.shape(shaper, buffer, {"kern": True, "liga": False, "calt": False})
    return list(zip(buffer.glyph_infos, buffer.glyph_positions))


def path(font, items):
    pen, x, glyphs, order = SVGPathPen(font.getGlyphSet(), ntos=lambda v: str(round(v))), 0, font.getGlyphSet(), font.getGlyphOrder()
    for info, position in items:
        glyphs[order[info.codepoint]].draw(TransformPen(pen, (1, 0, 0, 1, x + position.x_offset, 0)))
        x += position.x_advance
    return pen.getCommands(), x


bold, bold_shaper = load("SemiBold")
regular, regular_shaper = load("Regular")
glyphs = {chr(code): list(path(bold, shape(bold_shaper, chr(code)))) for code in sorted(bold.getBestCmap()) if code != 0xA0}
kerns = {}
letters = [c for c in glyphs if c.isalnum() or c in " .,'’&-"]
for a in letters:
    for b in letters:
        by = shape(bold_shaper, a + b)[0][1].x_advance - glyphs[a][1]
        if abs(by) >= 20:  # About a pixel at the largest size.
            kerns.setdefault(a, {}).setdefault(str(by), []).append(b)
kerns = {a: {by: "".join(bs) for by, bs in found.items()} for a, found in kerns.items()}
label = path(regular, shape(regular_shaper, "You’re invited to join"))[0]
dump = lambda value: json.dumps(value, ensure_ascii=False, separators=(",", ":"))
with open(os.path.join(HERE, "../cardglyphs.ts"), "w") as file:
    file.write("// Written by fonts/outlines.py from Inter (fonts/Inter-LICENSE.txt). Don't edit.\n\n"
               f"export const UNITS = {bold['head'].unitsPerEm};\nexport const CAP = {bold['OS/2'].sCapHeight};\n"
               "/** Each character's outline, in font units with y up, and how far it moves the next one. */\n"
               f"export const GLYPHS: Record<string, [string, number]> = {dump(glyphs)};\n"
               "/** What pairs move closer or apart by: the first letter, then the amount, then the second letters. */\n"
               f"export const KERNS: Record<string, Record<string, string>> = {dump(kerns)};\n"
               "/** “You’re invited to join”, in Inter Regular. */\n"
               f"export const LABEL = {dump(label)};\n")
