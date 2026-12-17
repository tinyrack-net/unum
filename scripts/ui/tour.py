# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright", "pillow"]
# ///
"""Walk through every screen of the web client and save screenshots.

    uv run scripts/ui/tour.py http://127.0.0.1:7002 <setup-code> <out-dir> [--chat]

The server must be fresh (not set up). The tour drives the UI through
Flutter's semantics tree, the same tree screen readers use, so selectors are
the visible labels. Every screen is captured at desktop and mobile sizes in
dark and light mode.

Each dark screenshot is also checked for "dark on dark" text: pixels much
darker than the background inside the content area. That is how black body
text on the dark theme shows up, and it fails the run.
"""

import asyncio
import pathlib
import sys

from PIL import Image
from playwright.async_api import Page, async_playwright

BASE, CODE, OUT = sys.argv[1], sys.argv[2], pathlib.Path(sys.argv[3])
CHAT = "--chat" in sys.argv
PASSWORD = "tour-password-1"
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
    await page.keyboard.type(text)


async def click(page: Page, name: str, role: str = "button", exact: bool = False):
    target = sem(page).get_by_role(role, name=name, exact=exact).first
    try:
        await target.click(timeout=5000)
    except Exception:
        print(f"--- could not click {role} {name!r}; semantics tree:")
        print(await sem(page).aria_snapshot())
        raise
    await page.wait_for_timeout(700)


async def click_icon(page: Page, label: str):
    """TRIconButton 0.74 puts its label on a group around an unnamed button."""
    target = sem(page).get_by_role("group", name=label, exact=True).get_by_role("button").first
    try:
        await target.click(timeout=5000)
    except Exception:
        print(f"--- could not click icon {label!r}; semantics tree:")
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
        await page.goto(BASE)
        await enable_semantics(page)

        await shot(page, "01-setup-code")
        await type_into(page, 0, CODE)
        await click(page, "Continue")
        await page.wait_for_timeout(1500)
        await shot(page, "02-setup-password")
        await type_into(page, 0, PASSWORD)
        await type_into(page, 1, PASSWORD)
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
            await page.keyboard.type(
                "sandbox-1에서 uname -a 를 실행하고 결과를 표로 정리해줘. "
                "실행한 명령은 bash 코드 블록으로 보여주고, 중요한 부분은 **굵게** 표시해줘."
            )
            await page.screenshot(path=OUT / "06-chat-typing-desktop-dark.png")
            await page.keyboard.press("Enter")
            await page.wait_for_timeout(2500)
            # Only the desktop dark frame: resizing mid-turn is covered by
            # the screens that follow.
            await page.screenshot(path=OUT / "07-chat-running-desktop-dark.png")
            for _ in range(150):
                if await sem(page).get_by_text("Thinking").count() == 0:
                    break
                await page.wait_for_timeout(1000)
            await page.wait_for_timeout(1000)
            await shot(page, "08-chat-done")
            # Expand the first tool call.
            tool = sem(page).get_by_role("button", name="Ran a command").first
            if await tool.count():
                await tool.click()
                await page.wait_for_timeout(600)
                await shot(page, "09-chat-tool-open")

        await click(page, "Environments")
        await page.wait_for_timeout(1500)
        await shot(page, "10-environments")
        await click(page, "Add", exact=True)
        await shot(page, "11-env-add")
        await page.keyboard.press("Escape")
        await page.wait_for_timeout(500)
        await click(page, "Settings")
        await page.wait_for_timeout(1500)
        await shot(page, "12-settings")

        # Mobile navigation drawer.
        await page.set_viewport_size({"width": 390, "height": 844})
        await page.wait_for_timeout(800)
        # tinyrack_ui 0.74: an icon button inside TRPaneHeader merges its
        # label into the header (banner "Open navigation Settings") and the
        # button itself is unnamed. Not yet reported upstream (tinyrack-net/
        # design); select by position until it is fixed there.
        await sem(page).get_by_role("banner").get_by_role("button").first.click()
        await page.wait_for_timeout(800)
        for scheme in ("dark", "light"):
            await page.emulate_media(color_scheme=scheme)
            await page.wait_for_timeout(300)
            await page.screenshot(path=OUT / f"13-drawer-mobile-{scheme}.png")
        await page.emulate_media(color_scheme="dark")
        await page.keyboard.press("Escape")
        await page.wait_for_timeout(500)
        await page.set_viewport_size({"width": 1280, "height": 800})

        await click(page, "Sign out")
        await page.wait_for_timeout(1500)
        await shot(page, "14-login")
        await browser.close()

    print("problems:" if problems else "no problems found")
    for p in problems:
        print("  -", p)
    sys.exit(1 if problems else 0)


asyncio.run(main())
