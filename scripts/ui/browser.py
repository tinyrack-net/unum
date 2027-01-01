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
browser state. Manage data and login connections by profile. Screenshots at desktop and phone width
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
from setup_fixture import setup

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
        "[...document.querySelectorAll('flt-semantics, flt-semantics-label, flt-semantics-host input[aria-label], flt-semantics-host textarea[aria-label]')].flatMap(e => "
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


async def open_observer(page: Page, tag: str):
    pill = sem(page).get_by_role('button', name=re.compile(r'^Browser · [1-9]\d*$'))
    expand = sem(page).get_by_role('button', name='Open browser', exact=True)
    # A resized desktop popover isn't the drawer a phone user opens.
    for w, h, device in ((390, 844, 'mobile'), (1280, 900, 'desktop')):
        await page.set_viewport_size({'width': w, 'height': h})
        await page.wait_for_timeout(400)
        await pill.last.click(timeout=10000)
        await expand.wait_for(timeout=6000)
        for theme in ('light', 'dark'):
            await page.emulate_media(color_scheme=theme)
            await page.wait_for_timeout(500)
            await page.screenshot(path=OUT / f'{tag}-sheet-{device}-{theme}.png')
        if device == 'mobile':
            await page.keyboard.press('Escape')
            await expand.wait_for(state='hidden', timeout=6000)
    await expand.click(timeout=6000)
    await sem(page).get_by_role('button', name='Minimize', exact=True).last.wait_for(timeout=6000)


async def main():
    c = httpx.Client(timeout=60)
    token = setup(BASE, device='browser-ui')
    # Fresh accounts allow actions automatically; exercise the approval cards in Smart mode.
    headers = {'Authorization': f'Bearer {token}'}
    policy_url = f'{BASE}/api/settings/policy'
    policy = c.get(policy_url, headers=headers).raise_for_status().json()
    c.put(policy_url, headers=headers, json={**policy, 'mode': 'smart'}).raise_for_status()
    [first] = c.get(f'{BASE}/api/browser/profiles', headers=headers).raise_for_status().json()
    profile = first['id']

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
        open_ = json.dumps({"profile": profile, "url": f"{SITE}/choose"})
        ask = json.dumps({"questions": [{"type": "single", "question": "How do you want to verify?", "options": ["Acme Guard app", "Approve on your Watch"]}]})
        await page.keyboard.type(
            f"Sign in @call browser_open {open_} "
            '@call browser_fill_secret {"profile":"' + profile + '","field":"username","ref":1} @call browser_click {"profile":"' + profile + '","ref":2} '
            '@call browser_fill_secret {"profile":"' + profile + '","field":"password","ref":3} @call browser_click {"profile":"' + profile + '","ref":4} '
            '@call browser_click {"profile":"' + profile + '","ref":5} @call ask_user ' + ask + ' @call browser_click {"profile":"' + profile + '","ref":6} '
            '@call browser_enter_code {"profile":"' + profile + '","refs":[8]} @call browser_click {"profile":"' + profile + '","ref":9} '
            '@call browser_screenshot {"profile":"' + profile + '"} @say {{out:9}}')
        await page.keyboard.press("Enter")
        async def allow(count):
            for _ in range(count):
                await sem(page).get_by_role('button', name='Allow once', exact=True).last.click(timeout=15000)
        assert await wait(page, 'Allow access to this site for this task and open this address once', 15)
        await allow(1)
        # The host is now the eyebrow, not a suffix on the sign-in title.
        await sem(page).get_by_role('button', name='Save & fill', exact=True).first.wait_for(timeout=30000)
        check(await wait(page, r'(?m)^Sign in$', 4) and await wait(page, re.escape(SITE), 4),
              'sign-in card shown with destination')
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
        assert await wait(page, 'Connect this Vault login', 10)
        await shots(page, '01-link')
        await allow(1)
        assert await wait(page, 'Allow this action', 10)
        await shots(page, '01-action')
        await allow(3)
        # The script itself contains the question, so wait for the card's option.
        watch = sem(page).get_by_role("radio", name="Approve on your Watch", exact=True)
        for _ in range(30):
            if await watch.count():
                break
            await page.wait_for_timeout(500)
        check(await watch.count() == 1, "the options are the ones the agent read from the page")
        await shots(page, "01a-method")
        await sem(page).get_by_role("radio", name="Acme Guard app", exact=True).click()
        await sem(page).get_by_role("button", name="Send", exact=True).first.click(timeout=6000)
        await allow(1)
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
        await page.keyboard.press("ControlOrMeta+a")
        await page.keyboard.type(code)
        check(code not in await sem(page).inner_text(), "code is masked")
        await sem(page).get_by_role("button", name="Verify", exact=True).click()
        await allow(1)
        check(await wait(page, r"Browser screenshot", 15), "the screenshot shows in the chat")
        check(await wait(page, r"Signed in as ••••", 5), "sign-in confirmed without username")
        await page.wait_for_timeout(1500)
        await shots(page, "02-after-signin")
        await open_observer(page, '02')
        await sem(page).get_by_role('button',name='Take control',exact=True).last.wait_for(timeout=6000)
        await shots(page,"02-watch")
        await sem(page).get_by_role('button', name='Activity', exact=True).last.click(timeout=6000)
        close_history = sem(page).get_by_role('button', name='Close', exact=True).last
        await close_history.wait_for(timeout=6000)
        await shots(page, '02-watch-history')
        await close_history.click(timeout=6000)
        await sem(page).get_by_role('button',name='Minimize',exact=True).last.click()
        await page.wait_for_timeout(500)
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
        open_help = json.dumps({"profile": profile, "url": f"{SITE}/help"})
        # As for sign-in, let Flutter attach its editing element before typing.
        await page.wait_for_timeout(200)
        await page.keyboard.insert_text(f"Help @call browser_open {open_help} @call browser_request_help {{\"profile\":\"{profile}\"}} "
                                 "@say {{out:1}}")
        await page.keyboard.press("Enter")
        if not await wait(page, 'Allow access to this site', 10):
            print((await sem(page).aria_snapshot())[-1600:], flush=True)
            raise AssertionError('missing help site approval')
        await allow(1)
        assert await wait(page, r"Only you can see this tab", 10), (await labels(page))[-12:]
        check(await wait(page, r"Only you can see this tab", 2), "help card says the tab is private, briefly")
        await shots(page, "05-help")
        await sem(page).get_by_role("button", name="Open browser", exact=True).click()
        if not await wait(page, r"Live browser page", 8):
            await page.screenshot(path=OUT / "viewer-failed.png")
            raise AssertionError((await labels(page))[-15:])
        for _ in range(40):
            if not any("Connecting to the browser" in l for l in await labels(page)):
                break
            await page.wait_for_timeout(250)
        await page.wait_for_timeout(700)
        await shots(page, "06-viewer")
        await page.wait_for_timeout(800)

        async def at(p, x, y):
            box = await sem(p).get_by_label("Live browser page", exact=True).first.bounding_box()
            assert box
            return box["x"] + box["width"] * x, box["y"] + box["height"] * y

        # Click the page's own field and type. No separate box, no Insert.
        await page.mouse.click(*await at(page, .5, .5))
        await page.wait_for_timeout(500)
        await page.keyboard.type("hand-off-tesx")
        await page.keyboard.press("Backspace")
        await page.keyboard.type("t")
        await page.wait_for_timeout(500)
        await page.screenshot(path=OUT / "07-typed-desktop.png")
        await sem(page).get_by_role("button", name="Hand back", exact=True).click()
        check(await wait(page, r"clear all passwords and text you entered", 5), "a filled password explains why control stays")
        await page.screenshot(path=OUT / "07-refused-desktop.png")
        await page.mouse.click(*await at(page, .5, .7))
        await page.wait_for_timeout(500)
        await sem(page).get_by_role("button", name="Hand back", exact=True).click()
        check(await wait(page, r"Step completed", 8), "user submits in the protected viewer then agent checks the page")
        check('hand-off-test' not in await page.content(), 'private input not in transcript')

        # A real touch device: Android layout, finger scrolling and an IME.
        phone = await b.new_context(viewport={"width": 390, "height": 844}, device_scale_factor=2, has_touch=True,
                                    is_mobile=True, color_scheme="light", user_agent="Mozilla/5.0 (Linux; Android 15; "
                                    "Pixel 9) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Mobile Safari/537.36")
        m = await phone.new_page()
        m.on("pageerror", lambda e: errors.append(str(e)))
        await m.goto(BASE + "/")
        await m.evaluate(
            f"localStorage.setItem('flutter.core.url', JSON.stringify('{BASE}'));"
            f"localStorage.setItem('flutter.core.token', JSON.stringify('{token}'));"
        )
        await m.goto(BASE + "/")
        await m.wait_for_selector("flt-semantics-placeholder", state="attached", timeout=30000)
        # On phones Flutter only accepts a click at the exact center of the placeholder.
        await m.evaluate("""() => { const e = document.querySelector('flt-semantics-placeholder');
            const r = e.getBoundingClientRect();
            e.dispatchEvent(new MouseEvent('click', {bubbles: true, clientX: r.left + r.width / 2, clientY: r.top + r.height / 2})); }""")
        await sem(m).get_by_role("textbox", name="Message Unum").wait_for(timeout=8000)
        await sem(m).get_by_role("textbox", name="Message Unum").click()
        await m.wait_for_timeout(300)
        async def phone_help(path):
            target = json.dumps({"profile": profile, "url": f"{SITE}/{path}"})
            help_args = json.dumps({"profile": profile})
            await m.keyboard.type(f"Phone @call browser_open {target} @call browser_request_help {help_args} "
                                  "@say {{out:1}}")
            await sem(m).get_by_role("button", name=re.compile("^Send")).first.click()
            await sem(m).get_by_role('button', name='Allow once', exact=True).last.click(timeout=15000)
            await sem(m).get_by_role("button", name="Open browser", exact=True).last.click(timeout=10000)
            assert await wait(m, r"Live browser page", 8), (await labels(m))[-12:]
            await m.wait_for_timeout(1800)

        await phone_help('direct')
        await m.screenshot(path=OUT / "08-phone.png")
        cdp = await phone.new_cdp_session(m)
        await m.touchscreen.tap(*await at(m, .5, .14))
        check(await wait(m, r"Hide keyboard", 5), "tapping a page field opens the keyboard")
        async def type_hangul():
            for parts in (("ㅎ", "하", "한"), ("ㄱ", "그", "글")):
                for part in parts:
                    await cdp.send("Input.imeSetComposition", {"text": part, "selectionStart": 1, "selectionEnd": 1})
                    await m.wait_for_timeout(60)
                await cdp.send("Input.insertText", {"text": parts[-1]})

        await type_hangul()
        await m.wait_for_timeout(900)
        await m.screenshot(path=OUT / "08-phone-hangul.png")
        # Even an ordinary search field is protected after private typing.
        hand_back = sem(m).get_by_role("button", name="Hand back", exact=True)
        await hand_back.click()
        assert await wait(m, r"clear all passwords and text you entered", 5), "edited search must block handback"
        await m.screenshot(path=OUT / "08-refused-phone.png")
        await sem(m).get_by_label("Live browser page", exact=True).first.wait_for()
        await m.touchscreen.tap(*await at(m, .5, .14))
        await sem(m).get_by_role("button", name="Hide keyboard", exact=True).wait_for()
        await m.keyboard.press("Control+a")
        await m.keyboard.press("Backspace")
        await sem(m).get_by_role("button", name="Hide keyboard", exact=True).click()
        await m.wait_for_timeout(400)
        x, y = await at(m, .5, .7)
        await cdp.send("Input.dispatchTouchEvent", {"type": "touchStart", "touchPoints": [{"x": x, "y": y}]})
        for step in range(1, 16):
            await cdp.send("Input.dispatchTouchEvent", {"type": "touchMove", "touchPoints": [{"x": x, "y": y - 22 * step}]})
            await m.wait_for_timeout(16)
        await cdp.send("Input.dispatchTouchEvent", {"type": "touchEnd", "touchPoints": []})
        await m.wait_for_timeout(1200)
        await m.screenshot(path=OUT / "08-phone-scrolled.png")
        await sem(m).get_by_role("button", name="Hand back", exact=True).click()
        check(await wait(m, r"outer", 8), "a finger scrolls the remote page")
        # /direct no longer contains input after clearing. Submit a fresh value
        # on /echo so the agent must mask it in the returned document.
        assert await wait(m, r"q= t=", 3), "search cleared before returning control"
        await sem(m).get_by_role("textbox", name="Message Unum").click()
        await m.wait_for_timeout(300)
        await phone_help('echo')
        # The fixture has no viewport meta tag; Chromium fits its 980px layout.
        box = await sem(m).get_by_label("Live browser page", exact=True).first.bounding_box()
        await m.touchscreen.tap(box['x'] + box['width'] * .1, box['y'] + box['width'] * 90 / 980)
        await sem(m).get_by_role('button', name='Hide keyboard', exact=True).wait_for(timeout=4000)
        await type_hangul()
        await m.wait_for_timeout(400)
        await m.keyboard.press("Enter")
        await m.wait_for_timeout(700)
        await hand_back.click()
        check(await wait(m, r"note: ••••", 8), "Hangul typed on the phone reaches the field and stays masked")
        check("한글" not in await m.content(), "Hangul input not in transcript")
        await phone.close()

        async def submit(text):
            await sem(page).get_by_role('textbox', name='Message Unum').click(timeout=5000)
            await page.wait_for_timeout(250)
            await page.keyboard.insert_text(text)
            await page.keyboard.press('Enter')

        async def consent(question, tag):
            assert await wait(page, question, 15), tag
            await shots(page, tag)
            await allow(1)

        workspace = json.dumps({'profile': profile, 'url': f'{SITE}/workspace', 'tab': 'reports'})
        await submit(f'Report @call browser_open {workspace} '
                     '@call browser_download {"profile":"' + profile + '","tab":"reports","ref":1} '
                     '@call browser_screenshot {"profile":"' + profile + '","tab":"reports","model":true} '
                     '@call browser_click {"profile":"' + profile + '","tab":"reports","ref":2} '
                     '@call browser_popup {"profile":"' + profile + '","tab":"reports","destination":"docs"} @say Reports ready')
        await consent('Allow access to this site', '09-site')
        await consent('Save this link', '09-download')
        await consent('share with the model', '09-model')
        await allow(1)
        await consent('Open the popup', '09-popup')
        history = c.get(f'{BASE}/api/files', headers=headers).raise_for_status().json()['transfers']
        file_id = next(t['file']['id'] for t in history if t['file']['name'] == 'download.bin')
        await page.wait_for_timeout(1200)
        await shots(page, '09-tabs')
        await open_observer(page, '09')
        for tab in ('reports', 'docs'):
            await sem(page).get_by_role('button', name=f'Browser · {tab}', exact=True).click(timeout=6000)
            await sem(page).get_by_label('Live browser page', exact=True).first.wait_for(timeout=10000)
            await shots(page, f'09-watch-{tab}')
        await sem(page).get_by_role('button', name='Minimize', exact=True).last.click()
        await page.wait_for_timeout(500)
        upload = json.dumps({'profile': profile, 'tab': 'upload', 'url': f'{SITE}/upload'})
        attach = json.dumps({'profile': profile, 'tab': 'upload', 'ref': 1, 'id': file_id})
        checkout = json.dumps({'profile': profile, 'url': f'{SITE}/checkout'})
        await submit(f'Attach @call browser_open {upload} @call browser_upload {attach} '
                     f'@call browser_open {checkout} @say Finished')
        await allow(1)
        await consent('Upload this file', '09-upload')
        await consent('open this web address once', '09-navigation')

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
        def button(label):
            return sem(page).get_by_role('button', name=label, exact=True)

        await button('New profile').wait_for(timeout=8000)
        await shots(page, '10-profiles')
        await button('New profile').click()
        await sem(page).get_by_role('textbox', name=re.compile('^Name')).first.fill('Studio')
        await sem(page).get_by_role('textbox', name=re.compile('^When to use it')).first.fill('Studio account sites')
        await shots(page, '10-create')
        await button('Create profile').click()
        await button('Save').wait_for(timeout=6000)
        await shots(page, '10-studio')
        name = sem(page).get_by_role('textbox', name=re.compile('^Name')).first

        async def rename(previous, value):
            # The viewport changes in shots() can detach Flutter's editing element.
            await name.click()
            await page.wait_for_function('v => document.activeElement?.value === v', arg=previous, timeout=3000)
            await page.wait_for_timeout(250)  # Flutter attaches the active editor after focus.
            await page.locator('input:focus, textarea:focus').fill(value)
            await page.wait_for_function('v => document.activeElement?.value === v', arg=value, timeout=3000)

        await rename('Studio', 'Browser')
        assert await wait(page, 'already exists', 4)
        await page.keyboard.press('Tab')
        await shots(page, '10-duplicate')
        await rename('Browser', 'Research')
        async with page.expect_response(lambda r: r.request.method == 'PUT' and '/api/browser/profiles/' in r.url, timeout=6000) as response:
            await button('Save').click(timeout=5000)
        result = await response.value
        assert result.request.post_data_json['name'] == 'Research', result.request.post_data_json['name']
        assert result.ok, result.status
        saved = c.get(f'{BASE}/api/browser/profiles', headers=headers).raise_for_status().json()
        assert any(row['id'] == result.url.rsplit('/', 1)[1] and row['name'] == 'Research' for row in saved)
        await sem(page).get_by_role('banner', name='Research', exact=True).wait_for(timeout=5000)
        await shots(page, '10-renamed')
        await sem(page).get_by_role('button', name=re.compile('^Delete profile')).first.click()
        assert await wait(page, 'This closes all tabs in this profile', 5)
        await shots(page, '10-delete')
        await button('Delete').last.click()
        await button('New profile').wait_for(timeout=6000)
        await shots(page, '10-deleted')
        await sem(page).get_by_role('button', name=re.compile(r'^Browser\b.*linked login', re.S)).first.click()
        await button('Disconnect').first.wait_for(timeout=6000)
        await shots(page, '10-first')

        async def reset_profile(action, unlink, warning, shot):
            await sem(page).get_by_role('button', name=re.compile('^' + re.escape(action))).first.click()
            assert await wait(page, warning, 5), (await labels(page))[-12:]
            await shots(page, shot)
            async with page.expect_response(lambda r: r.url.endswith(f'/api/browser/profiles/{profile}/reset')
                                             and r.request.method == 'POST') as response:
                await button(action).last.click()
            result = await response.value
            check(result.status == 204 and result.request.post_data_json == {'unlink': unlink},
                  f'{action} applies to one profile only')

        await reset_profile('Clear site data', False, 'Vault logins stay linked', '10-clear')
        await button('Disconnect').first.click()
        assert await wait(page, 'login stays in Vault', 5)
        await shots(page, '10-disconnect')
        await button('Disconnect').last.click()
        assert await wait(page, 'No Vault logins linked', 5)
        await shots(page, '10-disconnected')
        await reset_profile('Reset profile', True, 'disconnects all linked logins', '10-reset')
        check(not errors, f"no page errors {errors[:3]}")
        await b.close()
    print(f"{len(fails)} failure(s)")
    sys.exit(1 if fails else 0)


asyncio.run(main())
