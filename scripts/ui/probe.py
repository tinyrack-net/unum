# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright"]
# ///
"""Open a page of the Flutter web client and dump what Playwright sees.

    uv run scripts/ui/probe.py http://127.0.0.1:7002 out.png [dark|light] [WxH]
"""

import asyncio
import sys
import os

from playwright.async_api import async_playwright

URL, OUT = sys.argv[1], sys.argv[2]
SCHEME = sys.argv[3] if len(sys.argv) > 3 else "dark"
W, H = map(int, (sys.argv[4] if len(sys.argv) > 4 else "1280x800").split("x"))


async def main():
    async with async_playwright() as p:
        browser = await p.chromium.launch()
        page = await browser.new_page(viewport={"width": W, "height": H}, color_scheme=SCHEME,
                                      locale=os.environ.get("UI_LOCALE", "en-US"))
        page.on("console", lambda m: print("console:", m.type, m.text[:300]))
        page.on("pageerror", lambda e: print("pageerror:", e))
        await page.goto(URL)
        await page.wait_for_selector("flt-semantics-placeholder", state="attached", timeout=30000)
        await page.evaluate("document.querySelector('flt-semantics-placeholder').click()")
        await page.wait_for_timeout(1500)
        print(await page.locator("body").aria_snapshot())
        await page.screenshot(path=OUT)
        await browser.close()


asyncio.run(main())
