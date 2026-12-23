# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright", "httpx", "pyotp"]
# ///
"""The agent's browser in the UI: sign-in card, screenshot, Vault page.

    scripts/test.sh ui-browser

Plays an agent signing in on the test site step by step: the sign-in card,
a passkey page it steps past, its own question about how to verify (with
options read from the page), and the code card. Checks the cards carry no
explanation, only the site and a short reassurance, that the screenshot
shows in the chat and that the Vault page lists the sign-in without exposing
browser state. Reset browser data separately. Screenshots at desktop and phone width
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
import pyotp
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
    # Flutter Web can merge field help and errors into the editable node's
    # accessible name. Read labels, never the input value.
    return await page.evaluate(
        "[...document.querySelectorAll('flt-semantics, flt-semantics-label, flt-semantics-host input[aria-label]')].flatMap(e => "
        "[e.getAttribute('aria-label'), e.innerText, e.textContent].filter(Boolean))"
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
        "email":"admin@localhost.invalid", "setup_code": "DEV-SETUP", "password": "00000000", "device_name": "browser-ui",
        "use_server_key": True, "provider": {"name":"Server", "preset":"bifrost", "base_url": st["llm_defaults"]["base_url"], "model": st["llm_defaults"]["model"]},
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

        await sem(page).get_by_role("textbox", name="Message Unum").click()
        await page.wait_for_timeout(200)
        open_ = json.dumps({"url": f"{SITE}/choose"})
        ask = json.dumps({"question": "How do you want to verify?", "options": ["Acme Guard app", "Approve on your Watch"]})
        await page.keyboard.type(
            f"Sign in @call browser_open {open_} "
            '@call browser_fill_secret {"field":"username","ref":1} @call browser_click {"ref":2} '
            '@call browser_fill_secret {"field":"password","ref":3} @call browser_click {"ref":4} '
            '@call browser_click {"ref":5} @call ask_user ' + ask + ' @call browser_click {"ref":6} '
            '@call browser_enter_code {"refs":[8]} @call browser_click {"ref":9} '
            '@call browser_screenshot {} @say {{out:9}}')
        await page.keyboard.press("Enter")
        check(await wait(page, r"Sign in to ", 180), "sign-in card shown")
        check(await wait(page, r"Stored safely in Vault", 2), "sign-in card has a short vault line")
        check(not await wait(page, r"can.t see your password|you.ll enter it next", 1), "sign-in card has no explanation")
        await sem(page).get_by_role('textbox').first.click(timeout=3000)
        await page.wait_for_function("document.activeElement?.matches('input, textarea')", timeout=3000)
        # Flutter attaches its editing connection after the DOM input gains focus.
        await page.wait_for_timeout(200)
        await page.keyboard.type("ada")
        await page.wait_for_function("document.activeElement?.value === 'ada'", timeout=3000)
        await shots(page, "01-signin-card")
        boxes = sem(page).get_by_role("textbox")
        await boxes.nth(1).click()
        await page.wait_for_function("document.activeElement?.matches('input[type=password]')", timeout=3000)
        await page.wait_for_timeout(200)
        await page.keyboard.type("s3cret-Pa55")
        check(await boxes.count() in (2,3) and not await wait(page, r"TOTP", 1), "no seed field before verification")
        await sem(page).get_by_role("button", name=re.compile("^Save")).first.click()
        # The script itself contains the question, so wait for the card's option.
        watch = sem(page).get_by_role("radio", name="Approve on your Watch", exact=True)
        for _ in range(30):
            if await watch.count():
                break
            await page.wait_for_timeout(500)
        check(await watch.count() == 1, "the options are the ones the agent read from the page")
        await shots(page, "01a-method")
        await sem(page).get_by_role("radio", name="Acme Guard app", exact=True).click()
        assert await wait(page, r"Verification code", 10), "code card missing"
        check(await wait(page, r"Used once, never saved", 2), "code card has a short reassurance")

        async def focus_code():
            # The card can still be scrolling into view when its label appears.
            for _ in range(6):
                await page.wait_for_timeout(200)
                if await page.evaluate("document.activeElement?.matches('input, textarea')"):
                    return
                await sem(page).get_by_role('textbox').first.click(timeout=3000)
            raise AssertionError('verification field not focused')

        await focus_code()
        await page.keyboard.type("bad")
        await shots(page, "01b-verification")
        await sem(page).get_by_role("button", name="Verify", exact=True).click()
        check(await wait(page, r"Enter 4–12 letters or digits", 5), "a malformed code is refused in the card")
        code = pyotp.TOTP("GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ").now()
        await focus_code()
        await page.keyboard.press("Control+A")
        await page.keyboard.type(code)
        check(code not in await sem(page).inner_text(), "code is masked")
        await sem(page).get_by_role("button", name="Verify", exact=True).click()
        check(await wait(page, r"Browser screenshot", 15), "the screenshot shows in the chat")
        check(await wait(page, r"Signed in as ••••", 5), "sign-in confirmed without username")
        await page.wait_for_timeout(1500)
        await shots(page, "02-after-signin")
        html = await page.content()
        check("s3cret-Pa55" not in html and code not in html, "no secret on the page")

        await sem(page).get_by_role("button", name="Browser screenshot").first.click()
        await page.wait_for_timeout(800)
        for scheme in ("dark", "light"):
            await page.emulate_media(color_scheme=scheme)
            await page.wait_for_timeout(350)
            await page.screenshot(path=OUT / f"03-screenshot-desktop-{scheme}.png")
        # Close the split pane before reopening the same file as a compact route.
        close = sem(page).get_by_role("button", name="Close", exact=True).first
        await close.click(timeout=4000)
        await close.wait_for(state="hidden", timeout=4000)
        await page.set_viewport_size({"width": 390, "height": 844})
        await page.wait_for_timeout(500)
        await sem(page).get_by_role("button", name="Browser screenshot").first.click(timeout=4000)
        try:
            await close.wait_for(timeout=4000)
        except Exception:
            await page.screenshot(path=OUT / "screenshot-open-failed.png")
            raise
        for scheme in ("dark", "light"):
            await page.emulate_media(color_scheme=scheme)
            await page.wait_for_timeout(350)
            await page.screenshot(path=OUT / f"03-screenshot-mobile-{scheme}.png")
        await page.go_back()
        await close.wait_for(state="hidden", timeout=4000)
        await page.set_viewport_size({"width": 1280, "height": 900})
        await page.emulate_media(color_scheme="dark")
        await page.wait_for_timeout(500)

        await sem(page).get_by_role("textbox", name="Message Unum").click()
        open_help = json.dumps({"url": f"{SITE}/help"})
        # As for sign-in, let Flutter attach its editing element before typing.
        await page.wait_for_timeout(200)
        await page.keyboard.type(f"Help @call browser_open {open_help} @call browser_request_help {{}} "
                                 "@say {{out:1}}")
        await page.keyboard.press("Enter")
        assert await wait(page, r"Open browser", 8), (await labels(page))[-12:]
        check(await wait(page, r"Only you can see this tab", 2), "help card says the tab is private, briefly")
        await shots(page, "05-help")
        await sem(page).get_by_role("button", name="Open browser", exact=True).click()
        if not await wait(page, r"Live browser page", 8):
            await page.screenshot(path=OUT / "viewer-failed.png")
            raise AssertionError((await labels(page))[-15:])
        await shots(page, "06-viewer")
        # The remote field is centered, with no autofocus. Use a physical
        # pointer on the image, not the viewer's local text box.
        live = sem(page).get_by_label("Live browser page", exact=True)
        await live.click(timeout=3000)
        await page.wait_for_function("document.activeElement?.matches('textarea, input')", timeout=3000)
        await page.keyboard.insert_text("hand-off-test")
        await sem(page).get_by_role("button", name="Insert", exact=True).click()
        # Confirm is off-center, 70% down the remote viewport.
        bounds = await live.bounding_box()
        assert bounds
        await page.mouse.click(bounds['x'] + bounds['width'] * .5, bounds['y'] + bounds['height'] * .7)
        await sem(page).get_by_role("button", name="Return control", exact=True).click()
        check(await wait(page, r"Step completed", 8), "user submits in the protected viewer then agent checks the page")
        check('hand-off-test' not in await page.content(), 'private input not in transcript')

        await page.goto(BASE + "/settings/vault")
        await page.wait_for_timeout(2500)
        await page.evaluate("document.querySelector('flt-semantics-placeholder')?.click()")
        await page.wait_for_timeout(800)
        check(await wait(page, r"host\.docker\.internal", 8), "Vault lists the login")
        check('Saved browser sign-in' not in await sem(page).aria_snapshot(), 'no browser state in Vault')
        await shots(page, "04-vault")
        await page.goto(BASE + "/settings/browser")
        await page.wait_for_function("document.querySelector('flt-semantics-placeholder,flt-semantics-host') != null")
        await page.evaluate("document.querySelector('flt-semantics-placeholder')?.click()")
        assert await wait(page, r"Reset browser data", 8), (await labels(page))[-12:]
        action = sem(page).get_by_role('button', name='Reset browser data', exact=True)
        await action.first.click()
        check(await wait(page, r"Credentials in Vault are kept", 5), 'reset explains scope before deletion')
        async with page.expect_response(lambda r: r.url.endswith('/api/browser/reset') and r.request.method == 'POST') as response:
            await action.last.click()
        check((await response.value).status == 204, 'confirmed reset reaches the server')
        check(not errors, f"no page errors {errors[:3]}")
        await b.close()
    print(f"{len(fails)} failure(s)")
    sys.exit(1 if fails else 0)


asyncio.run(main())
