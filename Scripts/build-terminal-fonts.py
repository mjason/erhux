#!/usr/bin/env python3
"""Build ErhuX Terminal from the four Mono TTFs in Nerd Fonts' JetBrainsMono archive."""

import argparse
import math
from pathlib import Path

from fontTools.pens.ttGlyphPen import TTGlyphPen
from fontTools.ttLib import TTFont

FAMILY = "ErhuX Terminal"
POSTSCRIPT_FAMILY = "ErhuXTerminal"
STYLES = {"Regular": "Regular", "Bold": "Bold", "Italic": "Italic", "BoldItalic": "Bold Italic"}
# Unicode numbers the first six dots down each column, then the bottom pair.
DOTS = ((0, 0), (0, 1), (0, 2), (1, 0), (1, 1), (1, 2), (0, 3), (1, 3))
DOT_COLUMNS = (0.29, 0.71)
DOT_ROWS = (0.60, 0.365, 0.13, -0.105)


def draw_dot(pen, x, y, radius):
    # Eight quadratic segments approximate a circle in the TrueType outline.
    pen.moveTo((round(x + radius), round(y)))
    control_radius = radius / math.cos(math.pi / 8)
    for segment in range(8):
        middle = -(segment + 0.5) * math.pi / 4
        end = -(segment + 1) * math.pi / 4
        pen.qCurveTo(
            (round(x + control_radius * math.cos(middle)), round(y + control_radius * math.sin(middle))),
            (round(x + radius * math.cos(end)), round(y + radius * math.sin(end))),
        )
    pen.closePath()


def build_font(source, target, face):
    with TTFont(source, recalcTimestamp=False) as font:
        glyph_names = font.getBestCmap()
        outlines = font["glyf"]
        metrics = font["hmtx"]
        em = font["head"].unitsPerEm
        radius = em * 0.068
        for pattern in range(1, 256):
            name = glyph_names[0x2800 + pattern]
            advance, _ = metrics[name]
            pen = TTGlyphPen(None)
            for bit, (column, row) in enumerate(DOTS):
                if pattern & (1 << bit):
                    draw_dot(pen, advance * DOT_COLUMNS[column], em * DOT_ROWS[row], radius)
            outline = pen.glyph()
            outline.recalcBounds(outlines)
            outlines[name] = outline
            metrics[name] = (advance, outline.xMin)

        # Keep face selection by weight and italic traits intact while giving
        # this modified family its own names on both Apple platforms.
        style = STYLES[face]
        full_name = f"{FAMILY} {style}"
        new_names = {
            1: FAMILY, 3: f"{full_name} (Nerd Fonts 3.5.1)",
            4: full_name, 6: f"{POSTSCRIPT_FAMILY}-{face}", 16: FAMILY,
        }
        for entry in font["name"].names:
            if entry.nameID in new_names:
                entry.string = new_names[entry.nameID]
        font.save(target)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source_dir", type=Path, help="extracted JetBrainsMono Nerd Fonts v3.5.1 archive")
    parser.add_argument("output_dir", type=Path)
    args = parser.parse_args()
    sources = {face: args.source_dir / f"JetBrainsMonoNLNerdFontMono-{face}.ttf" for face in STYLES}
    for path in sources.values():
        if not path.is_file():
            parser.error(f"missing font: {path}")
    args.output_dir.mkdir(parents=True, exist_ok=True)
    for face, source in sources.items():
        build_font(source, args.output_dir / f"{POSTSCRIPT_FAMILY}-{face}.ttf", face)


if __name__ == "__main__":
    main()
