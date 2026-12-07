# /// script
# requires-python = ">=3.10"
# dependencies = ["fonttools==4.60.1"]
# ///
"""Regenerate the Noctalia usage disc asset with uv run Scripts/generate-noctalia-gauge.py."""

import math
from pathlib import Path

from fontTools.fontBuilder import FontBuilder
from fontTools.pens.ttGlyphPen import TTGlyphPen


def _arc(radius: float, start: float, end: float) -> list[tuple[int, int]]:
    steps = max(1, math.ceil(abs(end - start) / (math.tau / 72)))
    angles = (start + (end - start) * i / steps for i in range(steps + 1))
    return [
        (round(750 + radius * math.sin(a)), round(750 + radius * math.cos(a)))
        for a in angles
    ]


def _contour(pen: TTGlyphPen, points: list[tuple[int, int]]) -> None:
    pen.moveTo(points[0])
    for point in points[1:]:
        pen.lineTo(point)
    pen.closePath()


def _main() -> None:
    # One hundred font units per logical pixel reproduce CapsuleView's 15px square.
    radius, half_stroke = 650, 62.5
    outer, inner = radius + half_stroke, radius - half_stroke
    glyphs = {".notdef": TTGlyphPen(None).glyph()}
    pen = TTGlyphPen(None)
    _contour(pen, _arc(outer, 0, math.tau))
    _contour(pen, _arc(inner, math.tau, 0))
    glyphs["rim"] = pen.glyph()
    pen = TTGlyphPen(None)
    dash = 150 / radius
    start = 0.0
    while start < math.tau:
        end = min(start + dash, math.tau)
        _contour(pen, _arc(outer, start, end) + _arc(inner, end, start))
        start += 2 * dash
    glyphs["dashedRim"] = pen.glyph()

    cmap = {}
    for percent in range(101):
        sector = f"sector{percent}"
        if percent:
            pen = TTGlyphPen(None)
            points = _arc(radius, 0, math.tau * percent / 100)
            _contour(pen, points if percent == 100 else [(750, 750), *points])
            glyphs[sector] = pen.glyph()
        for stale, rim in enumerate(("rim", "dashedRim")):
            pen = TTGlyphPen(glyphs)
            pen.addComponent(rim, (1, 0, 0, 1, 0, 0))
            if percent:
                pen.addComponent(sector, (1, 0, 0, 1, 0, 0))
            name = f"{rim}{percent}"
            glyphs[name] = pen.glyph()
            cmap[0xE000 + 101 * stale + percent] = name

    font = FontBuilder(1500, isTTF=True)
    font.setupGlyphOrder(list(glyphs))
    font.setupCharacterMap(cmap)
    font.setupGlyf(glyphs)
    font.setupHorizontalMetrics(
        {k: (1500, getattr(g, "xMin", 0)) for k, g in glyphs.items()}
    )
    font.setupHorizontalHeader(ascent=1500, descent=0)
    font.setupNameTable(
        {
            "familyName": "PromptFuel Usage Disc",
            "styleName": "Regular",
            "psName": "PromptFuelUsageDisc-Regular",
        }
    )
    font.setupOS2(
        sTypoAscender=1500, sTypoDescender=0, usWinAscent=1500, usWinDescent=0
    )
    font.setupPost()
    font.font["head"].created = font.font["head"].modified = 3_800_000_000
    path = (
        Path(__file__).resolve().parents[1]
        / "Plugins/Noctalia/promptfuel/marks/usage-disc.ttf"
    )
    font.save(path)


if __name__ == "__main__":
    _main()
