# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright", "pillow"]
# ///
"""Walk through every screen of the web client and save screenshots.

    uv run scripts/ui/tour.py http://127.0.0.1:7000 DEV-SETUP <out-dir> [--chat]

The server must be fresh (not set up); scripts/dev-deploy.sh leaves localhost
in that state. The page is opened with ?setup_code=, as the live preview link
is, so the tour also checks that the code arrives pre-filled. The tour drives the UI through
Flutter's semantics tree, the same tree screen readers use, so selectors are
the visible labels. Every screen is captured at desktop and mobile sizes in
dark and light mode.

Each dark screenshot is also checked for "dark on dark" text: pixels much
darker than the background inside the content area. That is how black body
text on the dark theme shows up, and it fails the run.
"""

import asyncio
import pathlib
import re
import sys

from PIL import Image
from playwright.async_api import Page, async_playwright

BASE, CODE, OUT = sys.argv[1], sys.argv[2], pathlib.Path(sys.argv[3])
CHAT = "--chat" in sys.argv
# --part setup: setup and chat; --part settings: everything after, on a
# server set up through the API. scripts/test.sh runs both side by side.
PART = sys.argv[sys.argv.index("--part") + 1] if "--part" in sys.argv else "all"
PASSWORD = "00000000"
OUT.mkdir(parents=True, exist_ok=True)
SIZES = {"desktop": (1280, 800), "mobile": (390, 844)}
problems: list[str] = []


def sem(page: Page):
    """Flutter's semantics tree; excludes the hidden text-editing input."""
    return page.locator("flt-semantics-host")


async def enable_semantics(page: Page):
    await page.wait_for_selector("flt-semantics-placeholder", state="attached", timeout=30000)
    await page.evaluate("document.querySelector('flt-semantics-placeholder').click()")
    await page.wait_for_timeout(500)


async def type_into(page: Page, index: int, text: str):
    await sem(page).get_by_role("textbox").nth(index).click()
    # Flutter web attaches its text input a few ms after focus.
    await page.wait_for_timeout(200)
    await page.keyboard.type(text)


async def click(page: Page, name: str, role: str = "button", exact: bool = False):
    # Navigation rows with a description are named "<label> <description>".
    if exact:
        target = sem(page).get_by_role(role, name=name, exact=True).first
    else:
        target = sem(page).get_by_role(role, name=re.compile("^" + re.escape(name) + r"\b")).first
    try:
        await target.click(timeout=5000)
    except Exception:
        print(f"--- could not click {role} {name!r}; semantics tree:")
        print(await sem(page).aria_snapshot())
        raise
    await page.wait_for_timeout(700)


def check_dark_text(path: pathlib.Path):
    """Flag near-black pixels on a dark background (invisible text)."""
    img = Image.open(path).convert("RGB")
    w, h = img.size
    bg = img.getpixel((w - 2, h // 2))
    if sum(bg) / 3 > 60:
        return  # not a dark background
    px = img.load()
    dark = 0
    for y in range(0, h, 2):
        for x in range(0, w, 2):
            r, g, b = px[x, y]
            if r + g + b < 30 and sum(bg) > 30:
                dark += 1
    if dark > 40:
        problems.append(f"{path.name}: {dark} near-black pixels on dark background")


async def shot(page: Page, name: str):
    for size, (w, h) in SIZES.items():
        await page.set_viewport_size({"width": w, "height": h})
        for scheme in ("dark", "light"):
            await page.emulate_media(color_scheme=scheme)
            await page.wait_for_timeout(450)
            path = OUT / f"{name}-{size}-{scheme}.png"
            await page.screenshot(path=path)
            if scheme == "dark":
                check_dark_text(path)
    await page.set_viewport_size({"width": 1280, "height": 800})
    await page.emulate_media(color_scheme="dark")
    print("captured", name)


async def settings_part(page: Page):
    """Settings, drawer and sign-out screens."""
    await click(page, "Settings", exact=True)
    await page.wait_for_timeout(1500)
    await shot(page, "10-settings-model")
    # The model picker is the select showing the current model.
    await sem(page).get_by_role("button", name=re.compile(r"mock-model")).first.click()
    await page.wait_for_timeout(800)
    await shot(page, "10b-settings-model-picker")
    await page.keyboard.press("Escape")
    await page.wait_for_timeout(500)
    await click(page, "Environments")
    await page.wait_for_timeout(1500)
    await shot(page, "11-settings-environments")
    await click(page, "Add", exact=True)
    await shot(page, "11b-env-add")
    await page.keyboard.press("Escape")
    await page.wait_for_timeout(500)
    await click(page, "Signed-in devices")
    await page.wait_for_timeout(800)
    await click(page, "Vault")
    await page.wait_for_timeout(1200)
    await shot(page, "12d-settings-vault")
    await click(page, "Policy")
    await page.wait_for_timeout(1200)
    await shot(page, "12e-settings-policy")
    await click(page, "Signed-in devices")
    await page.wait_for_timeout(1200)
    await shot(page, "12-settings-devices")
    await click(page, "Account")
    await page.wait_for_timeout(800)
    await shot(page, "12b-settings-account")

    # Phone: settings list, then a category pushed over it.
    await page.set_viewport_size({"width": 390, "height": 844})
    await page.goto(f"{BASE}/settings")
    await enable_semantics(page)
    await page.wait_for_timeout(1200)
    for scheme in ("dark", "light"):
        await page.emulate_media(color_scheme=scheme)
        await page.wait_for_timeout(300)
        await page.screenshot(path=OUT / f"12c-settings-list-mobile-{scheme}.png")
    await page.emulate_media(color_scheme="dark")
    await page.set_viewport_size({"width": 1280, "height": 800})
    await page.goto(f"{BASE}/")
    await enable_semantics(page)
    await page.wait_for_timeout(1200)

    # Mobile navigation drawer.
    await page.set_viewport_size({"width": 390, "height": 844})
    await page.wait_for_timeout(800)
    await click(page, "Open navigation")
    await page.wait_for_timeout(800)
    for scheme in ("dark", "light"):
        await page.emulate_media(color_scheme=scheme)
        await page.wait_for_timeout(300)
        await page.screenshot(path=OUT / f"13-drawer-mobile-{scheme}.png")
    await page.emulate_media(color_scheme="dark")
    await page.keyboard.press("Escape")
    await page.wait_for_timeout(500)
    await page.set_viewport_size({"width": 1280, "height": 800})

    await page.goto(f"{BASE}/settings/account")
    await enable_semantics(page)
    await page.wait_for_timeout(1200)
    await click(page, "Sign out", exact=True)
    await page.wait_for_timeout(1500)
    await shot(page, "14-login")


async def main():
    async with async_playwright() as p:
        browser = await p.chromium.launch()
        page = await browser.new_page(viewport={"width": 1280, "height": 800}, color_scheme="dark")
        page.on("pageerror", lambda e: problems.append(f"pageerror: {e}"))
        # A 401 is expected once: the session check right after signing out.
        page.on(
            "console",
            lambda m: m.type == "error"
            and "401" not in m.text
            and problems.append(f"console: {m.text[:200]}"),
        )
        if PART == "settings":
            import json
            import urllib.request

            def post(path, body):
                req = urllib.request.Request(BASE + path, data=json.dumps(body).encode(),
                                             headers={"content-type": "application/json"})
                return json.load(urllib.request.urlopen(req))

            st = json.load(urllib.request.urlopen(BASE + "/api/status"))
            token = post("/api/setup", {"setup_code": CODE, "password": PASSWORD, "device_name": "tour",
                                        "create_sandbox": True,
                                        "llm": {"base_url": st["llm_defaults"]["base_url"],
                                                "model": st["llm_defaults"]["model"]}})["token"]
            await page.goto(BASE + "/")
            await page.evaluate(
                f"localStorage.setItem('flutter.core.url', JSON.stringify('{BASE}'));"
                f"localStorage.setItem('flutter.core.token', JSON.stringify('{token}'));")
            await page.goto(BASE + "/")
            await enable_semantics(page)
            await page.wait_for_timeout(1500)
            await settings_part(page)
            await browser.close()
            return report()

        await page.goto(f"{BASE}/?setup_code={CODE}&password={PASSWORD}")
        await enable_semantics(page)

        await shot(page, "01-setup-code")
        await click(page, "Continue")
        await page.wait_for_timeout(1500)
        await shot(page, "02-setup-password")
        await click(page, "Continue")
        await page.wait_for_timeout(800)
        await shot(page, "03-setup-llm")
        await click(page, "Continue")
        await shot(page, "04-setup-finish")
        await click(page, "Finish setup")
        await page.wait_for_timeout(2500)
        await shot(page, "05-chat-empty")

        if CHAT:
            box = sem(page).get_by_role("textbox").last
            await box.click()
            await page.wait_for_timeout(200)
            # Scripted (scripts/mock_llm.py): a tool call, then markdown
            # with a table, a code block and bold text.
            await page.keyboard.type(
                "sandbox-1에서 uname -a 결과를 표로 정리해줘 "
                '@call env_exec {"env": "sandbox-1", "cmd": "uname -a"} '
                "@say **결과**입니다.\\n\\n```bash\\nuname -a\\n```\\n\\n| 항목 | 값 |\\n|---|---|\\n"
                "| 커널 | **Linux** |\\n| 상태 | 완료 |"
            )
            await page.screenshot(path=OUT / "06-chat-typing-desktop-dark.png")
            await page.keyboard.press("Enter")
            await page.wait_for_timeout(2500)
            # Only the desktop dark frame: resizing mid-turn is covered by
            # the screens that follow.
            await page.screenshot(path=OUT / "07-chat-running-desktop-dark.png")
            for _ in range(60):
                if await sem(page).get_by_text("Thinking").count() == 0:
                    break
                await page.wait_for_timeout(1000)
            await page.wait_for_timeout(1000)
            await shot(page, "08-chat-done")
            # Expand the first tool call.
            tool = sem(page).get_by_role("button", name="Run a command").first
            if await tool.count():
                await tool.click()
                await page.wait_for_timeout(600)
                await shot(page, "09-chat-tool-open")

        if PART == "all":
            await settings_part(page)
        await browser.close()

    report()


def report():
    print("problems:" if problems else "no problems found")
    for p in problems:
        print("  -", p)
    sys.exit(1 if problems else 0)


asyncio.run(main())
