# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright", "httpx"]
# ///
"""Request cards in the browser: approval, choice and the credential form.

    scripts/test.sh ui-requests

Sets the server up through the API, then drives the chat: denies and allows
an approval, answers a choice, fills the credential form and checks the value
never shows in the page, the transcript or the vault listing. Saves
screenshots of each card at desktop and phone width, dark and light.
"""

import asyncio
import env_fixture
import json
import pathlib
import re
import sys

import httpx
from playwright.async_api import Page, async_playwright
from setup_fixture import setup

BASE = sys.argv[1].rstrip("/")
OUT = pathlib.Path(sys.argv[2])
OUT.mkdir(parents=True, exist_ok=True)
SECRET = "Pw-In-Form-Only-8842"
fails: list[str] = []


def check(cond, msg):
    print(("ok   " if cond else "FAIL ") + msg)
    if not cond:
        fails.append(msg)


def sem(page: Page):
    return page.locator("flt-semantics-host")


async def resolved(page: Page, text: str) -> bool:
    """A collapsed request card: its accessible name ends with the outcome."""
    labels = await page.evaluate(
        "[...document.querySelectorAll('flt-semantics')].map(e => e.getAttribute('aria-label') || e.innerText || '')"
    )
    return any(l.strip().endswith(text) for l in labels)


async def wait(page: Page, pred, timeout=120):
    for _ in range(timeout * 2):
        if await pred():
            return True
        await page.wait_for_timeout(500)
    return False


async def send(page: Page, text: str):
    await sem(page).get_by_role("textbox", name="Message Unum").click()
    await page.wait_for_timeout(200)
    # Insert the complete mock script as one edit; per-key typing can trigger
    # composer suggestions halfway through a fixture and consume Enter.
    await page.keyboard.insert_text(text)
    await sem(page).get_by_role("button", name="Send", exact=True).click()


async def shots(page: Page, name: str, measure=None):
    heights = {}
    for size, (w, h) in {"desktop": (1280, 800), "mobile": (390, 844)}.items():
        await page.set_viewport_size({"width": w, "height": h})
        for scheme in ("dark", "light"):
            await page.emulate_media(color_scheme=scheme)
            await page.wait_for_timeout(400)
            await page.screenshot(path=OUT / f"{name}-{size}-{scheme}.png")
            if measure is not None:
                heights[size, scheme] = (await measure.bounding_box())["height"]
    await page.set_viewport_size({"width": 1280, "height": 800})
    await page.emulate_media(color_scheme="dark")
    return heights


async def main():
    c = httpx.Client(timeout=60)
    token = setup(BASE, device='requests', permission_mode='smart')
    env_fixture.pair(BASE, token)
    h = {"authorization": f"Bearer {token}"}

    async with async_playwright() as p:
        b = await p.chromium.launch()
        page = await b.new_page(viewport={"width": 1280, "height": 800}, color_scheme="dark")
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
        await page.wait_for_timeout(1500)

        await send(page, 'Run it @call env_exec {"env": "test-linux", "cmd": "printf test > /workspace/approval"} @say {{last}}')
        allow = sem(page).get_by_role("button", name="Allow", exact=True)
        run_once = sem(page).get_by_role("button", name="Run once", exact=True)
        check(await wait(page, lambda: run_once.count()), "shell approval card shows Run once")
        approval_text = await sem(page).aria_snapshot()
        check("Run command?" in approval_text and "test-linux" in approval_text, "approval names command and environment")
        await shots(page, "01-approval")
        check(await sem(page).get_by_role("button", name="Copy", exact=True).count() > 0,
              "approval exposes its arguments and copy action")
        await page.screenshot(path=OUT / "01b-details.png")
        await sem(page).get_by_role("button", name="Deny", exact=True).click()
        check(await wait(page, lambda: resolved(page, "Denied"), 30),
              "denied card collapses to one line")
        await wait(page, lambda: sem(page).get_by_role("button", name="Send").count(), 120)

        await send(page, r'Count @call runtime_run {"calls":["env_list"],"code":"return (await tools.call(\"env_list\")).length"} @say Counted')
        check(await wait(page, lambda: allow.count(), 5), 'runtime approval appears')
        runtime = await sem(page).aria_snapshot()
        check('Tools' in runtime and 'env_list' in runtime.split('Tools', 1)[1], 'runtime approval lists declared tools')
        await shots(page, '01c-code')
        await allow.first.click()
        check(await wait(page, lambda: sem(page).get_by_text('Counted',exact=True).or_(sem(page).get_by_label('Counted',exact=True)).count(), 5), 'nested call completes in chat')

        # Choice.
        await send(page, 'Ask me @call ask_user {"questions": [{"type": "single", "question": "Tea or coffee?", "options": ["Tea", "Coffee"]}]} @say {{last}}')
        coffee = sem(page).get_by_role("radio", name=re.compile("^[Cc]offee"))
        check(await wait(page, lambda: coffee.count()), "choice card shows the options")
        short = await shots(page, "02-choice", coffee.first)
        await coffee.first.click()
        await sem(page).get_by_role("button", name="Send", exact=True).first.click(timeout=3000)
        check(await wait(page, lambda: resolved(page, "Coffee"), 30),
              "chosen card shows the answer")
        await wait(page, lambda: sem(page).get_by_role("button", name="Send").count(), 120)

        # One question with multiple choices still accepts a typed answer.
        await send(page, 'Ask again @call ask_user {"questions": [{"type": "multiple", "question": "Which drinks?", "options": ["Tea", "Coffee"]}]} @say {{last}}')
        drinks = sem(page).get_by_role("checkbox", name=re.compile("^(Tea|Coffee)"))
        check(await wait(page, lambda: drinks.count()), "one multiple question shows checkboxes")
        await sem(page).get_by_role("textbox").first.click(timeout=3000)
        await page.wait_for_timeout(200)
        await page.keyboard.insert_text("Sparkling water")
        await page.wait_for_timeout(300)
        await shots(page, "02-typed")
        await sem(page).get_by_role("button", name="Send", exact=True).first.click(timeout=3000)
        check(await wait(page, lambda: resolved(page, "Sparkling water"), 30), "typed answer resolves the card")
        await wait(page, lambda: sem(page).get_by_role("button", name="Send").count(), 120)

        # Long, otherwise identical decisions must remain distinguishable on phones.
        prefix = "Include the external cua-driver skill pack and its nine documents in the Unum library for "
        options = [prefix + "this project only", prefix + "all projects"]
        question = {"questions": [{"type": "single", "question": "Where should the external skill pack be copied?", "options": options}]}
        await send(page, f"Choose @call ask_user {json.dumps(question)} @say {{{{last}}}}")
        choice = sem(page).get_by_role("radio", name=options[1], exact=True)
        check(await wait(page, lambda: choice.count(), 5), "long choices expose their full labels")
        long = await shots(page, "02-long-choice", choice)
        for viewport, height in long.items():
            check(height > short[viewport], f"wrapped choice grows at {viewport}")
        await choice.click(timeout=3000)
        await sem(page).get_by_role("button", name="Send", exact=True).first.click(timeout=3000)
        check(await wait(page, lambda: resolved(page, options[1]), 5), "long choice resolves correctly")
        await wait(page, lambda: sem(page).get_by_role("button", name="Send").count(), 5)

        # Credential.
        await send(page, 'Sign in @call request_credential {"name": "Example", "origins": ["https://example.com"], '
                         '"kind": "login"} @say {{last}}')
        save = sem(page).get_by_role("button", name="Save to Vault")
        check(await wait(page, lambda: save.count()), "credential card shows the form")
        text = await sem(page).inner_text()
        check("Stored safely in Vault." in text and "AI can" not in text,
              "credential card has a short vault line and no explanation")
        await shots(page, "03-credential")
        boxes = sem(page).get_by_role("textbox")
        n = await boxes.count()
        # Field order: username, password, then the composer.
        await boxes.nth(0).click()
        await page.wait_for_timeout(200)
        await page.keyboard.type("me@example.com")
        await boxes.nth(1).click()
        await page.wait_for_timeout(200)
        await page.keyboard.type(SECRET)
        await page.wait_for_timeout(300)
        html = await page.content()
        check(SECRET not in await sem(page).inner_text(), "the password is not in the accessibility tree")
        await save.click()
        check(await wait(page, lambda: resolved(page, "Saved to Vault"), 30),
              "stored card collapses to 'Saved to Vault'")
        await wait(page, lambda: sem(page).get_by_role("button", name="Send").count(), 120)
        await shots(page, "04-after")
        check(SECRET not in await sem(page).inner_text(), "the password is nowhere on the page after saving")
        check(n >= 3, f"form fields found ({n})")

        # The last word fits the existing line. Finishing a reply must not
        # move the text when a bottom-following transcript swaps its footer.
        await send(page, '@slow 0.6 Steady baseline')
        def answer(text):
            return sem(page).get_by_text(text, exact=True).or_(sem(page).get_by_label(text, exact=True)).last

        # Read the temporary label and its geometry in the same frame.
        before = await page.wait_for_function("""() => {
            for (const node of document.querySelectorAll('flt-semantics')) {
                if ((node.getAttribute('aria-label') || node.innerText || '').trim() !== 'Steady') continue;
                const rect = node.getBoundingClientRect();
                if (rect.height && rect.width) return {y: rect.y};
            }
        }""", timeout=5000)
        before = await before.json_value()
        await sem(page).get_by_role('button', name='Send', exact=True).wait_for(timeout=5000)
        after = await answer('Steady baseline').bounding_box(timeout=3000)
        check(before and after and before['y'] == after['y'],
              f'reply stays in place at completion ({before} -> {after})')

        # Reload: the transcript comes back from the server without the value.
        await page.reload()
        await page.wait_for_selector("flt-semantics-placeholder", state="attached", timeout=30000)
        await page.evaluate("document.querySelector('flt-semantics-placeholder')?.click()")
        await page.wait_for_timeout(2500)
        check(await resolved(page, "Saved to Vault") > 0, "stored card survives reload")
        check(SECRET not in await page.content(), "the password is not in the reloaded page")
        vault = c.get(f"{BASE}/api/vault/secrets", headers=h)
        check(SECRET not in vault.text and any("https://example.com" in s["origins"] for s in vault.json()),
              "the vault lists the login without its value")
        check(not errors, f"no page errors {errors[:2]}")
        await b.close()
    print(f"\n{len(fails)} failure(s)")
    for f in fails:
        print("  -", f)
    sys.exit(len(fails))


asyncio.run(main())
