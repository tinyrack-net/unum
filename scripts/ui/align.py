# /// script
# requires-python = ">=3.11"
# dependencies = ["pillow"]
# ///
"""Measure vertical centering of text inside a box in a screenshot.

    uv run scripts/ui/align.py <png> <box x y w h> <glyph x0 x1>

The box is the control's border box. The glyph columns should cover one
capital letter (e.g. the "M" of a placeholder). Prints the box's inner
center, the cap-height center and the offset (negative = text sits high).
Also prints the inner gap above and below any solid block in the box
(e.g. a button), to check equal insets.
"""

import sys

from PIL import Image

png = sys.argv[1]
x, y, w, h = map(int, sys.argv[2:6])
gx0, gx1 = map(int, sys.argv[6:8])
im = Image.open(png).convert("RGB")
bg = im.getpixel((x + 3, y + h // 2))


def ink(px):
    return sum(abs(a - b) for a, b in zip(px, bg)) > 90


rows = [r for r in range(y, y + h) if any(ink(im.getpixel((c, r))) for c in range(gx0, gx1))]
if not rows:
    sys.exit("no ink in glyph columns")
cap_top, base = rows[0], rows[-1]
center = y + (h - 1) / 2
cap_center = (cap_top + base) / 2
print(f"box y={y}..{y + h - 1} center={center:.1f}")
print(f"cap rows {cap_top}..{base} (height {base - cap_top + 1}) center={cap_center:.1f}")
print(f"offset {cap_center - center:+.1f}px  (above={cap_top - y}  below={y + h - 1 - base})")
