# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright", "httpx"]
# ///
"""The agent's browser in the UI: sign-in card, screenshot, Vault page.

    scripts/test.sh ui-browser

Asks the agent to sign in on the test site, enters the sign-in in the card,
and checks the screenshot shows in the chat and the Vault page lists the
sign-in and the saved browser state. Screenshots at desktop and phone width
in dark and light.
"""

import asyncio
import json
import os
import pathlib
import re
import sys
import time

import httpx
from playwright.async_api import Page, async_playwright

BASE = sys.argv[1].rstrip("/")
SITE = os.environ.get("TEST_SITE_URL", "http://host.docker.internal:8810")
OUT = pathlib.Path(sys.argv[2])
OUT.mkdir(parents=True, exist_ok=True)
fails: list[str] = []


def check(cond, msg):
    print(("ok   " if cond else "FAIL ") + msg, flush=True)
    if not cond:
        fails.append(msg)


def sem(page: Page):
    return page.locator("flt-semantics-host")


async def labels(page: Page) -> list[str]:
    return await page.evaluate(
        "[...document.querySelectorAll('flt-semantics')].map(e => e.getAttribute('aria-label') || e.innerText || '')"
    )


async def wait(page: Page, pattern: str, timeout=60) -> bool:
    rx = re.compile(pattern, re.S)
    for _ in range(timeout * 2):
        if any(rx.search(l) for l in await labels(page)):
            return True
        await page.wait_for_timeout(500)
    return False


async def shots(page: Page, name: str):
    for w, h, tag in ((1280, 900, "desktop"), (390, 844, "mobile")):
        await page.set_viewport_size({"width": w, "height": h})
        for scheme in ("dark", "light"):
            await page.emulate_media(color_scheme=scheme)
            await page.wait_for_timeout(500)
            await page.screenshot(path=OUT / f"{name}-{tag}-{scheme}-{int(time.time())}.png")
    await page.set_viewport_size({"width": 1280, "height": 900})
    await page.emulate_media(color_scheme="dark")
    await page.wait_for_timeout(400)


async def main():
    c = httpx.Client(timeout=60)
    st = c.get(f"{BASE}/api/status").json()
    token = c.post(f"{BASE}/api/setup", json={
        "setup_code": "DEV-SETUP", "password": "00000000", "device_name": "browser-ui",
        "llm": {"base_url": st["llm_defaults"]["base_url"], "model": st["llm_defaults"]["model"]},
    }).json()["token"]

    async with async_playwright() as p:
        b = await p.chromium.launch()
        page = await b.new_page(viewport={"width": 1280, "height": 900}, color_scheme="dark")
        errors: list[str] = []
        page.on("pageerror", lambda e: errors.append(str(e)))
        await page.goto(BASE + "/")
        await page.evaluate(
            f"localStorage.setItem('flutter.core.url', JSON.stringify('{BASE}'));"
            f"localStorage.setItem('flutter.core.token', JSON.stringify('{token}'));"
        )
        await page.goto(BASE + "/")
        await page.wait_for_selector("flt-semantics-placeholder", state="attached", timeout=30000)
        await page.evaluate("document.querySelector('flt-semantics-placeholder')?.click()")
        await page.wait_for_timeout(2000)

        await sem(page).get_by_role("textbox", name="Message AGENT").click()
        await page.wait_for_timeout(200)
        open_ = json.dumps({"url": f"{SITE}/account"})
        await page.keyboard.type(f"Sign in @call browser_open {open_} @call browser_login {{}} "
                                 "@call browser_screenshot {} @say {{out:1}}")
        await page.keyboard.press("Enter")
        check(await wait(page, r"^Sign in to ", 180), "sign-in card shown")
        await page.wait_for_timeout(800)
        await shots(page, "01-signin-card")
        boxes = sem(page).get_by_role("textbox")
        await boxes.nth(0).click()
        await page.keyboard.type("ada")
        await boxes.nth(1).click()
        await page.keyboard.type("s3cret-Pa55")
        await boxes.nth(2).click()
        await page.keyboard.type("JBSWY3DPEHPK3PXP")
        await sem(page).get_by_role("button", name=re.compile("^Save")).first.click()
        check(await wait(page, r"Browser screenshot", 300), "the screenshot shows in the chat")
        check(await wait(page, r"Signed in as ada", 60), "the agent reports who is signed in")
        await page.wait_for_timeout(1500)
        await shots(page, "02-after-signin")
        html = await page.content()
        check("s3cret-Pa55" not in html and "JBSWY3DPEHPK3PXP" not in html, "no secret on the page")

        await sem(page).get_by_role("button", name="Browser screenshot").first.click()
        await page.wait_for_timeout(800)
        await shots(page, "03-screenshot-dialog")
        await page.keyboard.press("Escape")
        await page.wait_for_timeout(500)

        await page.goto(BASE + "/settings/vault")
        await page.wait_for_timeout(2500)
        await page.evaluate("document.querySelector('flt-semantics-placeholder')?.click()")
        await page.wait_for_timeout(800)
        check(await wait(page, r"Saved browser sign-in", 20), "the Vault lists the saved browser sign-in")
        await shots(page, "04-vault")
        check(not errors, f"no page errors {errors[:3]}")
        await b.close()
    print(f"{len(fails)} failure(s)")
    sys.exit(1 if fails else 0)


asyncio.run(main())
