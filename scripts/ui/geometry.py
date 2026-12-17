# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright", "pillow"]
# ///
"""Screenshots at 2x and measured geometry of headers and sidebar rows.

    uv run scripts/ui/geometry.py http://localhost:7000 <token> <out-dir>

For every captured route and viewport it prints, per header, the header box,
the title's ink (glyph pixels) and its offset from the header's centre line,
and per button the box. Ink is measured from pixels, not layout boxes, so it
is what a person sees.
"""

import asyncio
import pathlib
import sys

from PIL import Image
from playwright.async_api import async_playwright

BASE, TOKEN, OUT = sys.argv[1].rstrip("/"), sys.argv[2], pathlib.Path(sys.argv[3])
OUT.mkdir(parents=True, exist_ok=True)
S = 2


def ink_rows(im: Image.Image, box, bg, threshold=90):
    x0, y0, x1, y1 = (int(v * S) for v in box)
    rows = [y for y in range(y0, y1) if any(sum(abs(a - b) for a, b in zip(im.getpixel((x, y)), bg)) > threshold for x in range(x0, x1))]
    return (rows[0] / S, (rows[-1] + 1) / S) if rows else None


async def capture(p, name, path, w, h, scheme="dark"):
    page = await p.new_page(viewport={"width": w, "height": h}, device_scale_factor=S, color_scheme=scheme)
    await page.goto(BASE + "/")
    await page.evaluate(
        f"localStorage.setItem('flutter.core.url', JSON.stringify('{BASE}'));"
        f"localStorage.setItem('flutter.core.token', JSON.stringify('{TOKEN}'));"
    )
    await page.goto(BASE + path)
    await page.wait_for_selector("flt-semantics-placeholder", state="attached", timeout=30000)
    await page.evaluate("document.querySelector('flt-semantics-placeholder')?.click()")
    await page.wait_for_timeout(1800)
    return page


async def report(page, file):
    await page.screenshot(path=file)
    im = Image.open(file).convert("RGB")
    host = page.locator("flt-semantics-host")
    for h in await host.get_by_role("heading").all():
        b = await h.bounding_box()
        name = (await h.inner_text()).strip()
        bg = im.getpixel((int((b["x"] + b["width"] - 2) * S), int((b["y"] + b["height"] / 2) * S)))
        ink = ink_rows(im, (b["x"], b["y"] - 12, b["x"] + min(b["width"], 120), b["y"] + b["height"] + 12), bg)
        print(f"  heading {name!r:24} box y={b['y']:.1f} h={b['height']:.1f} ink={ink}")
    for btn in (await host.get_by_role("button").all())[:30]:
        b = await btn.bounding_box()
        if not b:
            continue
        name = (await btn.get_attribute("aria-label")) or (await btn.inner_text()).strip()
        print(f"  button {name[:40]!r:44} x={b['x']:.0f} y={b['y']:.0f} w={b['width']:.0f} h={b['height']:.0f}")


async def main():
    async with async_playwright() as p:
        b = await p.chromium.launch()
        for name, path, w, h in [
            ("chat-mobile", "/", 390, 844),
            ("settings-mobile", "/settings", 390, 844),
            ("devices-mobile", "/settings/devices", 390, 844),
            ("chat-desktop", "/", 1280, 800),
            ("settings-desktop", "/settings/model", 1280, 800),
        ]:
            print(name)
            page = await capture(b, name, path, w, h)
            await report(page, OUT / f"{name}.png")
            if name == "chat-mobile":
                await page.locator("flt-semantics-host").get_by_role("button", name="Open navigation").click()
                await page.wait_for_timeout(900)
                print("drawer")
                await report(page, OUT / "drawer-mobile.png")
            await page.close()
        await b.close()


asyncio.run(main())
