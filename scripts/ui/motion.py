# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright", "pillow", "av"]
# ///
"""Records navigation on a phone viewport and reports whether each change
animates (intermediate frames) or cuts.

    uv run scripts/ui/motion.py http://localhost:7000 <token>

Page transitions are 180 ms, faster than screenshot round trips, so the
browser records video and the frames are compared afterwards.
"""

import asyncio
import glob
import os
import re
import sys
import tempfile

import av
from PIL import ImageChops, ImageStat
from playwright.async_api import async_playwright

BASE, TOKEN = sys.argv[1].rstrip("/"), sys.argv[2]
W, H = 390, 700


def dist(a, b):
    return sum(ImageStat.Stat(ImageChops.difference(a, b)).mean)


async def main():
    out = tempfile.mkdtemp()
    marks: list[tuple[str, float]] = []
    async with async_playwright() as p:
        b = await p.chromium.launch()
        ctx = await b.new_context(viewport={"width": W, "height": H}, color_scheme="dark",
                                  record_video_dir=out, record_video_size={"width": W, "height": H})
        page = await ctx.new_page()
        start = asyncio.get_event_loop().time()
        await page.goto(BASE + "/")
        await page.evaluate(
            f"localStorage.setItem('flutter.core.url', JSON.stringify('{BASE}'));"
            f"localStorage.setItem('flutter.core.token', JSON.stringify('{TOKEN}'));"
        )
        await page.goto(BASE + "/settings")
        await page.wait_for_selector("flt-semantics-placeholder", state="attached", timeout=30000)
        await page.evaluate("document.querySelector('flt-semantics-placeholder')?.click()")
        await page.wait_for_timeout(2500)
        host = page.locator("flt-semantics-host")
        steps = [
            ("push category", lambda: host.get_by_role("button", name=re.compile(r"^Devices\b")).click()),
            ("browser back", lambda: page.go_back()),
            ("push category", lambda: host.get_by_role("button", name=re.compile(r"^Account\b")).click()),
            ("in-app back", lambda: host.get_by_role("button", name="Back to settings").click()),
        ]
        for name, action in steps:
            marks.append((name, asyncio.get_event_loop().time() - start))
            await action()
            await page.wait_for_timeout(1500)
        await ctx.close()
        await b.close()
    frames = []
    with av.open(glob.glob(f"{out}/*.webm")[0]) as c:
        for fr in c.decode(video=0):
            frames.append(fr.to_image().convert("RGB"))
    d = [dist(frames[i], frames[i + 1]) for i in range(len(frames) - 1)]
    groups: list[list[int]] = []
    for i, v in enumerate(d):
        if v <= 1.0:
            continue
        if groups and i - groups[-1][-1] <= 12:
            groups[-1].append(i)
        else:
            groups.append([i])
    # The first group is the app loading.
    changes = groups[-len(marks):] if len(groups) >= len(marks) else groups
    fails = 0
    for (name, _), g in zip(marks, changes):
        n = g[-1] + 1 - g[0]
        ok = n >= 3
        fails += not ok
        print(("ok   " if ok else "FAIL ") + f"{name}: {n} changing frames ({'animated' if ok else 'cut'})")
    for f in glob.glob(f"{out}/*"):
        os.remove(f)
    sys.exit(fails)


asyncio.run(main())
