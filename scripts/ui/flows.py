# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright"]
# ///
"""Navigation, history and chat flows against a fresh live preview.

    scripts/dev-deploy.sh
    uv run scripts/ui/flows.py http://localhost:7000 [DEV-SETUP] [00000000]

Checks, on desktop (1280x800) and phone (390x844):
* setup -> chat, deep links and reload keep the address
* browser back/forward and the in-app Back button move through settings
* phone: settings list -> category push, Back returns to the list
* chat: streamed reply, stop, conversation in the sidebar with its own URL,
  reload restores it, delete removes it
Every failure is listed at the end; the exit code is the number of failures.
"""

import asyncio
import re
import sys

from playwright.async_api import Page, async_playwright

from setup_ui import finish_setup

BASE = sys.argv[1].rstrip("/")
# Scripted for scripts/mock_llm.py: a slow reply that runs until stopped.
ESSAY = "Write a long essay about the history of computing @slow 0.05 computing*600"
CODE = sys.argv[2] if len(sys.argv) > 2 else "DEV-SETUP"
PASSWORD = sys.argv[3] if len(sys.argv) > 3 else "00000000"
# Parts run on separate stacks in parallel (scripts/test.sh): desktop, phone.
PART = sys.argv[4] if len(sys.argv) > 4 else "all"
fails: list[str] = []


T0 = __import__("time").monotonic()


def check(cond, msg):
    print(("ok   " if cond else "FAIL ") + msg + f"  [{__import__('time').monotonic() - T0:.0f}s]", flush=True)
    if not cond:
        fails.append(msg)


def sem(page: Page):
    return page.locator("flt-semantics-host")


async def ready(page: Page):
    await page.wait_for_selector("flt-semantics-placeholder", state="attached", timeout=30000)
    await page.evaluate("document.querySelector('flt-semantics-placeholder')?.click()")
    await page.wait_for_timeout(1500)


async def has(page: Page, text: str, exact=True) -> bool:
    """Visible text or an accessible name. Flutter merges small widgets into
    one labelled node, so plain text matching misses text inside groups."""
    if await sem(page).get_by_text(text, exact=exact).count() > 0:
        return True
    return await sem(page).get_by_label(text, exact=exact).count() > 0


async def button(page: Page, name: str, exact=True):
    """Clicks a button by its accessible name. A navigation row with a
    description is named "<label> <description>", so a label also matches
    the start of a name."""
    loc = sem(page).get_by_role("button", name=name, exact=exact)
    if exact and await loc.count() == 0:
        loc = sem(page).get_by_role("button", name=re.compile("^" + re.escape(name) + r"\b"))
    await loc.first.click()
    await page.wait_for_timeout(900)


async def type_into(page: Page, text: str):
    """Focus the composer and type. Flutter web attaches its text input a few
    milliseconds after focus; keys sent before that are overwritten, which a
    person cannot hit but Playwright can. Wait like a person would."""
    await sem(page).get_by_role("textbox").last.click()
    await page.wait_for_timeout(200)
    await page.keyboard.type(text)


async def phone_list(page: Page) -> bool:
    """Only the phone index exposes the category buttons on a compact screen."""
    return await sem(page).get_by_role("button", name="Environments", exact=True).count() == 1


async def wait_text(page: Page, text: str, timeout=60, exact=False) -> bool:
    for _ in range(timeout * 2):
        if await has(page, text, exact=exact):
            return True
        await page.wait_for_timeout(500)
    return False


def path(page: Page) -> str:
    return page.url.removeprefix(BASE).split("?")[0]


async def setup(page: Page):
    await page.goto(f"{BASE}/?setup_code={CODE}&password={PASSWORD}")
    await ready(page)
    discovery = []
    page.on("request", lambda req: discovery.append(req.url) if "/api/llm/connections" in req.url else None)
    await button(page, "Continue")
    await button(page, "Continue")
    check(not discovery, "setup code verification does not query a model provider")
    if PART != "phone":
        await button(page, "Server defaults")
        check(await wait_text(page, "Connected to Server defaults.", 10), "the server connection lists its models")
    await finish_setup(page, skip_model=PART == "phone")
    await page.wait_for_timeout(2000)
    check(re.fullmatch(r"/c/[0-9a-f-]{36}", path(page)) and await has(page, "Unum"), f"setup lands on the main chat ({path(page)})")
    if PART == "phone":
        await button(page, "Connect an AI model")
        check(await has(page, "Add provider"), "skipping offers a direct route to the first provider")


async def desktop(page: Page):
    # Capsules live in the main library, not the settings rail.
    capsules = sem(page).get_by_role("button", name="Capsules", exact=True)
    check(await capsules.count() == 1, "main navigation exposes Capsules once")
    # Settings: two-level navigation, history and deep links.
    await button(page, "New chat")
    check(path(page) == "/new", "explicit new chat leaves the main chat")
    # Activate the semantics action; Flutter's virtual row can overlap other hit targets.
    await sem(page).get_by_role("button", name=re.compile(r"^Settings(?:\s|$)")).evaluate("el => el.click()")
    await page.wait_for_url(BASE + "/settings", timeout=5000)
    await page.wait_for_timeout(900)
    check(path(page) == "/settings", f"settings opens /settings ({path(page)})")
    check(await has(page, "Language model") and await has(page, "Account"), "settings shows its category list")
    categories = await sem(page).aria_snapshot()
    check(await sem(page).get_by_role("button", name="New chat", exact=True).count() == 0,
          "settings replaces the main navigation")
    labels = ("Preferences", "Agents", "Scheduled tasks", "Notes", "Vault", "Tools & connections",
              "Account & security", "Permissions", "MCP services", "Data & automation")
    missing = [label for label in labels if label not in categories]
    check(not missing, f"settings groups are visible (missing: {missing})")
    check(await capsules.count() == 0, "settings does not duplicate the Capsules library")
    await button(page, "Account")
    check(path(page) == "/settings/account", f"category has its own address ({path(page)})")
    check(await wait_text(page, "Signed-in devices", 10, exact=False), "devices page content")
    await button(page, "Environments")
    check(path(page) == "/settings/environments", f"switch category ({path(page)})")
    await page.go_back()
    await page.wait_for_timeout(1200)
    check(path(page) == "/settings/account" and await wait_text(page, "Signed-in devices", 10, exact=False), f"browser back returns to the previous category ({path(page)})")
    await page.go_forward()
    await page.wait_for_timeout(1200)
    check(path(page) == "/settings/environments", f"browser forward ({path(page)})")
    await page.reload()
    await ready(page)
    check(path(page) == "/settings/environments" and await has(page, "Environments"), f"reload keeps the page ({path(page)})")
    await page.goto(f"{BASE}/settings/features")
    await ready(page)
    check(path(page) == "/settings/notes" and await has(page, "Access to all notes", exact=False), f"old Features link opens Notes ({path(page)})")
    await page.goto(f"{BASE}/settings/nope")
    await ready(page)
    check(path(page) == "/settings", f"unknown category falls back to /settings ({path(page)})")

    # Skills: list -> editor -> back, with addresses.
    await button(page, "Skills")
    check(path(page) == "/settings/skills", f"skills page ({path(page)})")
    await button(page, "New skill")
    check(path(page) == "/settings/skills/new" and await has(page, "New skill"), f"new skill editor ({path(page)})")
    await button(page, "Back to skills")
    check(path(page) == "/settings/skills", f"editor Back returns to the list ({path(page)})")

    # Chat: stream, stop, sidebar entry, reload, delete.
    await button(page, "Back")
    check(path(page) == "/new", f"new chat is /new ({path(page)})")
    check(not await has(page, "All environments"), "global composer omits environment label")
    await button(page, "This chat · Unum · mock-model")
    await sem(page).get_by_role("button", name=re.compile("^Model")).last.click()
    await sem(page).get_by_text("mock-other").or_(sem(page).get_by_label("mock-other")).last.click(timeout=3000)
    await page.keyboard.press("Escape")
    check(await wait_text(page, "This chat · Unum · mock-other", 5, exact=False), "chat picker shows the selected model")
    await type_into(page, ESSAY)
    await page.keyboard.press("Enter")
    check(await wait_text(page, "Stop", 30), "send turns the button into Stop")
    for _ in range(60):
        if "/c/" in path(page):
            break
        await page.wait_for_timeout(500)
    conv = path(page)
    check(conv.startswith("/c/"), f"the new conversation gets an address ({conv})")
    await page.wait_for_timeout(4000)
    await button(page, "Stop")
    check(await wait_text(page, "Stopped", 30, exact=True), "stop ends the reply")
    title = ESSAY[:60].rstrip() + "…"
    check(await sem(page).get_by_role("button", name=f"Options for {title}", exact=True).count() == 1, "conversation listed in the sidebar")

    await page.reload()
    await ready(page)
    check(path(page) == conv, f"reload keeps the conversation address ({path(page)})")
    check(await wait_text(page, "This chat · Unum · mock-other", 5, exact=False), "reload restores the pinned model")
    check(await wait_text(page, "Stopped", 15, exact=True) or await wait_text(page, "computing", 5), "reload restores the transcript")

    # Make the last reply taller than the viewport. Its copy action sits
    # below the text, so finding the reply alone wouldn't verify the offset.
    await type_into(page, "@slow 0 history*800 PONG")
    await page.keyboard.press("Enter")
    copy = sem(page).get_by_role("button", name="Copy message").last
    await copy.wait_for(timeout=5000)
    check(await wait_text(page, "PONG", 5), "the restored conversation continues")
    await page.reload()
    await ready(page)
    await copy.wait_for(timeout=3000)
    # Flutter's semantics overlay reports coordinates in the full document.
    # Check the painted transcript instead: scrolling down must be a no-op.
    await page.mouse.move(800, 400)
    clip = {"x": 290, "y": 80, "width": 920, "height": 550}
    before = await page.screenshot(clip=clip)
    await page.mouse.wheel(0, 2000)
    await page.wait_for_timeout(300)
    check(before == await page.screenshot(clip=clip), "reload already shows the end of a long reply")

    await button(page, "New chat")
    check(path(page) == "/new" and await has(page, "How can I help?"), "new chat starts empty")
    await page.go_back()
    await page.wait_for_timeout(1500)
    check(path(page) == conv and await wait_text(page, "PONG", 10), f"back returns to the conversation ({path(page)})")

    await sem(page).get_by_role("button", name=f"Options for {title}", exact=True).click()
    await page.wait_for_timeout(500)
    await sem(page).get_by_role("button", name="Delete", exact=True).last.click()
    await page.wait_for_timeout(600)
    check(await has(page, "Delete this conversation?"), "delete asks for confirmation")
    await sem(page).get_by_role("button", name="Delete", exact=True).last.click()
    await page.wait_for_timeout(1000)
    check(path(page) == "/new", f"deleting the open conversation goes to a new chat ({path(page)})")
    check(await sem(page).get_by_role("button", name=f"Options for {title}", exact=True).count() == 0, "deleted conversation leaves the sidebar")


async def phone(page: Page):
    await page.goto(f"{BASE}/settings")
    await ready(page)
    check(await phone_list(page), "phone /settings is the category list")
    # Root editor routes consume browser Back before the nested settings shell.
    await button(page, "Language model")
    await button(page, "Add provider")
    await button(page, "Custom")
    await sem(page).get_by_role("textbox").first.click(timeout=3000)
    await page.wait_for_timeout(200)
    await page.keyboard.type("Draft")
    await page.go_back()
    await button(page, "Cancel")
    check(path(page) == "/settings/model" and await has(page, "API base URL", exact=False),
          "cancelling Back keeps the provider editor over its category")
    await page.go_back()
    await button(page, "Discard")
    check(await has(page, "Sign in with an account"), "discard returns to the provider picker")
    await page.go_back()
    await page.wait_for_timeout(600)
    check(path(page) == "/settings/model" and await has(page, "Back to settings"),
          "discard returns to the category, not the settings index")
    await button(page, "Add provider")
    await page.go_back()
    check(await wait_text(page, "Back to settings", 3) and path(page) == "/settings/model",
          "clean editor closes without prompting")
    await page.go_back()
    await page.wait_for_timeout(600)
    check(path(page) == "/settings" and await phone_list(page), "no stale editor history entry")
    # Scroll the security section into Flutter's semantics tree before selecting it.
    await page.mouse.move(195, 650)
    await page.mouse.wheel(0, 600)
    await button(page, "Account")
    check(path(page) == "/settings/account" and await wait_text(page, "Signed-in devices", 10, exact=False), f"phone pushes the category ({path(page)})")
    check(not await phone_list(page), "phone category hides the list")
    await page.go_back()
    await page.wait_for_timeout(1200)
    check(path(page) == "/settings" and await phone_list(page), f"phone browser back shows the list ({path(page)})")
    # The last category can be outside Flutter's semantics cache on a phone.
    await page.mouse.move(195, 650)
    await page.mouse.wheel(0, 600)
    await button(page, "Account")
    await button(page, "Back to settings")
    check(path(page) == "/settings" and await phone_list(page), f"phone in-app Back shows the list ({path(page)})")
    # Deep link, then Back with no history inside the app.
    await page.goto(f"{BASE}/settings/devices")
    await ready(page)
    check(path(page) == "/settings/account", "old devices link opens account")
    check(await has(page, "Change password"), "phone deep link opens the category")
    await button(page, "Back to settings")
    check(path(page) == "/settings", f"phone Back from a deep link reaches the list ({path(page)})")
    # Drawer navigation.
    await button(page, "Back")
    await button(page, "Open navigation")
    check(await has(page, "New chat"), "phone drawer opens")
    await button(page, "New chat")
    check(path(page) == "/new", f"drawer navigates ({path(page)})")


async def main():
    async with async_playwright() as p:
        b = await p.chromium.launch()
        ctx = await b.new_context(viewport={"width": 1280, "height": 800})
        page = await ctx.new_page()
        errors: list[str] = []
        page.on("pageerror", lambda e: errors.append(str(e)))
        if PART == "phone":
            await page.set_viewport_size({"width": 390, "height": 844})
        await setup(page)
        if PART in ("all", "desktop"):
            await desktop(page)
        if PART in ("all", "phone"):
            await page.set_viewport_size({"width": 390, "height": 844})
            await phone(page)
        check(not errors, f"no page errors {errors[:3]}")
        await b.close()
    print(f"\n{len(fails)} failure(s)")
    for f in fails:
        print("  -", f)
    sys.exit(len(fails))


asyncio.run(main())
