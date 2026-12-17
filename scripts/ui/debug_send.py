# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright"]
# ///
"""Debug: set up a fresh server, type a message, press Enter, dump state.

    uv run scripts/ui/debug_send.py http://127.0.0.1:7002 <setup-code>
"""

import asyncio
import sys

from playwright.async_api import async_playwright

BASE, CODE = sys.argv[1], sys.argv[2]


async def main():
    async with async_playwright() as p:
        browser = await p.chromium.launch()
        page = await browser.new_page(viewport={"width": 1280, "height": 800})
        page.on("console", lambda m: print("console:", m.type, m.text[:300]))
        page.on("websocket", lambda ws: print("websocket opened:", ws.url.split("?")[0]))
        await page.goto(BASE)
        await page.wait_for_selector("flt-semantics-placeholder", state="attached")
        await page.evaluate("document.querySelector('flt-semantics-placeholder').click()")
        await page.wait_for_timeout(500)
        sem = page.locator("flt-semantics-host")
        await sem.get_by_role("textbox").first.click()
        await page.keyboard.type(CODE)
        await sem.get_by_role("button", name="Continue").click()
        await page.wait_for_timeout(1500)
        for i in range(2):
            await sem.get_by_role("textbox").nth(i).click()
            await page.keyboard.type("debug-password-1")
        for name in ("Continue", "Continue", "Finish setup"):
            await sem.get_by_role("button", name=name).click()
            await page.wait_for_timeout(1200)
        await page.wait_for_timeout(1500)
        box = sem.get_by_role("textbox").last
        await box.click()
        await page.keyboard.type(sys.argv[3] if len(sys.argv) > 3 else "hello")
        print("--- before enter")
        print(await sem.aria_snapshot())
        await page.keyboard.press("Enter")
        await page.wait_for_timeout(2000)
        print("--- after enter")
        print(await sem.aria_snapshot())
        await browser.close()


asyncio.run(main())
