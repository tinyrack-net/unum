# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright", "pillow"]
# ///
"""Capture several frames of one region to check that an animation moves.

    uv run scripts/ui/frames.py <url> <out-prefix> x y w h [frames] [interval_ms] [--setup CODE] [--send TEXT]

With --setup, finishes first-run setup first; with --send, sends a chat
message and captures while the reply is running. Prints how many pixels
changed between consecutive frames.
"""

import asyncio
import sys

from PIL import Image, ImageChops
from playwright.async_api import async_playwright


def opt(name):
    return sys.argv[sys.argv.index(name) + 1] if name in sys.argv else None


async def main():
    url, prefix = sys.argv[1], sys.argv[2]
    x, y, w, h = map(int, sys.argv[3:7])
    frames = int(sys.argv[7]) if len(sys.argv) > 7 and not sys.argv[7].startswith("--") else 6
    interval = int(sys.argv[8]) if len(sys.argv) > 8 and not sys.argv[8].startswith("--") else 120
    async with async_playwright() as p:
        b = await p.chromium.launch()
        page = await b.new_page(viewport={"width": 1280, "height": 800}, color_scheme="dark")
        await page.goto(url)
        await page.wait_for_selector("flt-semantics-placeholder", state="attached")
        await page.evaluate("document.querySelector('flt-semantics-placeholder').click()")
        await page.wait_for_timeout(800)
        sem = page.locator("flt-semantics-host")
        if code := opt("--setup"):
            await sem.get_by_role("textbox").first.click()
            await page.keyboard.press("Control+A")
            await page.keyboard.type(code)
            await sem.get_by_role("button", name="Continue").click()
            await page.wait_for_timeout(1500)
            for i in range(2):
                await sem.get_by_role("textbox").nth(i).click()
                await page.keyboard.type("frames-password-1")
            for name in ("Continue", "Continue", "Finish setup"):
                await sem.get_by_role("button", name=name).click()
                await page.wait_for_timeout(1200)
            await page.wait_for_timeout(1500)
        if text := opt("--send"):
            await sem.get_by_role("textbox").last.click()
            await page.keyboard.type(text)
            await page.keyboard.press("Enter")
            await page.wait_for_timeout(600)
        imgs = []
        for i in range(frames):
            path = f"{prefix}-{i}.png"
            await page.screenshot(path=path, clip={"x": x, "y": y, "width": w, "height": h})
            imgs.append(Image.open(path).convert("RGB"))
            await page.wait_for_timeout(interval)
        await page.screenshot(path=f"{prefix}-full.png")
        for i in range(1, len(imgs)):
            diff = ImageChops.difference(imgs[i - 1], imgs[i]).getbbox()
            changed = sum(1 for px in ImageChops.difference(imgs[i - 1], imgs[i]).getdata() if sum(px) > 30)
            print(f"frame {i - 1}->{i}: changed pixels={changed} bbox={diff}")
        await b.close()


asyncio.run(main())
