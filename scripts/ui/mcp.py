# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright", "httpx", "websockets"]
# ///
"""Settings → MCP and the chat connect card in the browser.

    python3 scripts/mcp_test_server.py --host 0.0.0.0 --port 8800 &
    scripts/dev-deploy.sh
    uv run scripts/ui/mcp.py http://localhost:7000 <out-dir>

Lists a read-only service from an older envd, adds a token server and an
OAuth server through the add page (the sign-in opens in a popup that the test
authorization server approves at once), then lets the agent add a server and
connects it from the chat card. Editing environment services is covered by
the widget tests and the desktop integration test.
"""

import asyncio
import json
import pathlib
import re
import sys
import time

import httpx
import websockets
from playwright.async_api import Page, async_playwright, expect

BASE = sys.argv[1].rstrip("/")
OUT = pathlib.Path(sys.argv[2])
OUT.mkdir(parents=True, exist_ok=True)
import os
from setup_fixture import setup
HOST = os.environ.get("MCP_TEST_URL", "http://host.docker.internal:8800")
LOCAL = os.environ.get("MCP_TEST_LOCAL", "http://127.0.0.1:8800")
fails: list[str] = []


def check(cond, msg):
    print(("ok   " if cond else "FAIL ") + msg)
    if not cond:
        fails.append(msg)


def sem(page: Page):
    return page.locator("flt-semantics-host")


async def labels(page: Page) -> list[str]:
    # Static text may be merged into a parent or exposed as a label node.
    return await page.evaluate(
        "[...document.querySelectorAll('flt-semantics, flt-semantics-label')].flatMap(e => "
        "[e.getAttribute('aria-label'), e.innerText, e.textContent].filter(Boolean))"
    )


async def has(page: Page, pattern: str) -> bool:
    rx = re.compile(pattern)
    return any(rx.search(l) for l in await labels(page)) or bool(rx.search(await sem(page).aria_snapshot()))


async def wait(page: Page, pattern: str, timeout=60) -> bool:
    for _ in range(timeout * 2):
        if await has(page, pattern):
            return True
        await page.wait_for_timeout(500)
    return False


async def fill(page: Page, index: int, text: str):
    await sem(page).get_by_role("textbox").nth(index).click()
    await page.wait_for_timeout(200)
    await page.keyboard.type(text)


async def shot(page: Page, name: str):
    await page.screenshot(path=OUT / f"{name}-{int(time.time())}.png")


async def main():
    c = httpx.Client(timeout=60)
    token = setup(BASE, device='mcp-ui', permission_mode='smart')
    h = {"authorization": f"Bearer {token}"}

    # Only advertise public metadata. No shell or local process for this UI fixture.
    pair = c.post(f"{BASE}/api/envs", headers=h, json={"name":"ui-desktop"}).raise_for_status().json()
    async with websockets.connect(BASE.replace('http','ws',1)+'/envd/connect?name=ui-desktop',
                                  additional_headers={'Authorization':'Bearer '+pair['pairing_token']}) as ws, async_playwright() as p:
        await ws.send(json.dumps({'type':'hello','protocol_version':1,'env_name':'ui-desktop','envd_version':'test','os':'linux','hostname':'test',
                                  'mcp':[{'server':'fixture','name':'local_echo','schema':{'type':'object'}}]}))
        b = await p.chromium.launch()
        ctx = await b.new_context(viewport={"width": 1280, "height": 900}, color_scheme="dark")
        # The test authorization server lives at host.docker.internal for the
        # containers; the browser reaches it on 127.0.0.1.
        await ctx.route(HOST + "/**", lambda route: route.continue_(url=route.request.url.replace(HOST, LOCAL)))
        page = await ctx.new_page()
        errors: list[str] = []
        page.on("pageerror", lambda e: errors.append(str(e)))
        await page.goto(BASE + "/")
        await page.evaluate(
            f"localStorage.setItem('flutter.core.url', JSON.stringify('{BASE}'));"
            f"localStorage.setItem('flutter.core.token', JSON.stringify('{token}'));"
        )
        async def settings():
            # A full navigation restarts the app, and with it the semantics tree.
            await page.goto(BASE + "/settings/mcp")
            await page.wait_for_selector("flt-semantics-placeholder", state="attached", timeout=30000)
            await page.evaluate("document.querySelector('flt-semantics-placeholder')?.click()")
            await page.wait_for_timeout(2000)

        await settings()
        # An envd without the settings capability still lists its tools, read-only.
        check(await has(page, r'^fixture'), 'environment service visible without a remote MCP')
        check(not await has(page, "No servers yet"), "the list is not empty")
        for width in (1280,390):
            await page.set_viewport_size({'width':width,'height':900})
            for scheme in ('light','dark'):
                await page.emulate_media(color_scheme=scheme)
                await page.wait_for_timeout(350)
                await shot(page, f'local-mcp-{width}-{scheme}')
        await page.set_viewport_size({'width':1280,'height':900})
        await sem(page).get_by_role('button', name=re.compile(r'^fixture')).first.click()
        legacy = await wait(page, 'runs an older Unum', 5)
        tools = sem(page).get_by_role('button', name=re.compile(r'^Tools [1-9]\d* tools?$'))
        await tools.click(timeout=5000)
        check(legacy and await wait(page, r'Tools \(1\)', 5) and await has(page, 'local_echo'),
              'an older envd explains why it cannot be edited')
        await settings()

        def choice(label: str):
            return sem(page).get_by_role("button", name=re.compile("^" + re.escape(label))).last

        async def add(name: str, url: str):
            await sem(page).get_by_role("button", name="Add server", exact=True).first.click()
            await page.wait_for_timeout(800)
            await expect(choice("Runs on")).to_have_accessible_name(re.compile("Internet"))
            # Typing an address keeps "Internet" and suggests a name; a typed name wins.
            await fill(page, 0, url)
            address = sem(page).get_by_role("textbox", name=re.compile("^Command, URL or JSON"))
            await address.click()
            await expect(address).to_have_value(url)
            await expect(choice("Runs on")).to_have_accessible_name(re.compile("Internet"))
            title = sem(page).get_by_role("textbox", name=re.compile("^Name"))
            await title.click()
            await expect(title).to_have_value(re.compile(r".+"))
            await title.fill(name)
            await expect(title).to_have_value(name)

        await add("Tokens", f"{HOST}/token/mcp")
        await choice("Authentication").click()
        await choice("API key or token").click()
        token_box = sem(page).get_by_role("textbox", name=re.compile("^Token"))
        # Flutter attaches the editable input on focus; filling before then can
        # leave the controller empty even though the semantics input changed.
        await token_box.click()
        await expect(token_box).to_be_focused()
        # Focus is visible to the DOM before Flutter finishes synchronizing
        # its controller. Wait for the initial frame and its writeback first.
        await token_box.evaluate('el => new Promise(resolve => requestAnimationFrame('
                                 '() => requestAnimationFrame(() => resolve())))')
        await expect(token_box).to_be_focused()
        await page.keyboard.type("test-token-123", delay=30)
        await expect(token_box).to_have_value("test-token-123")
        await shot(page, "01-add-token")
        await sem(page).get_by_role("button", name="Add", exact=True).click()
        await tools.wait_for(timeout=5000)
        connected = await tools.is_visible()
        check(connected, "token server connected with its tools")

        # Scope to the service, not the Permissions navigation button or its helper copy.
        service = sem(page).get_by_role('group').filter(has=page.get_by_role('button', name=re.compile(r'^Tools [1-9]')))
        permissions = service.get_by_role('button', name=re.compile(r'^Permissions\b'))
        await permissions.click(timeout=8000)
        check(await wait(page, 'Includes new tools from this service', 4), 'permissions are attached to the connected service')
        await shot(page, '01b-service-permissions')

        # OAuth server (the default): sign-in opens in a popup.
        await settings()
        await add("Accounts", f"{HOST}/oauth/mcp")
        async with ctx.expect_page() as popup_info:
            await sem(page).get_by_role("button", name="Add", exact=True).click()
        popup = await popup_info.value
        await popup.wait_for_load_state()
        popup_text = "" if popup.is_closed() else await popup.content()
        check("is connected" in popup_text or popup.is_closed(), "the sign-in popup finishes")
        check(await wait(page, r"Accounts", 5) and await wait(page, r'Tools [1-9]\d* tools?', 30), "oauth server connected")
        await settings()
        await shot(page, "02-servers")
        servers = c.get(f"{BASE}/api/mcp", headers=h).json()
        check(sorted(s["status"] for s in servers) == ["connected", "connected"], f"both servers connected ({[s['status'] for s in servers]})")

        # The agent adds a server and the chat card connects it.
        c.put(f"{BASE}/api/settings/mcp", headers=h, json={"access": "manage"})
        await page.goto(BASE + "/")
        await page.wait_for_selector("flt-semantics-placeholder", state="attached", timeout=30000)
        await page.evaluate("document.querySelector('flt-semantics-placeholder')?.click()")
        await page.wait_for_timeout(1500)
        await sem(page).get_by_role("textbox", name="Message Unum").click()
        await page.wait_for_timeout(200)
        add = json.dumps({"title": "Echo", "url": f"{HOST}/token/mcp", "auth": "token"})
        await page.keyboard.type(f"Add Echo @call mcp_add {add} @say {{{{last}}}}")
        await page.keyboard.press("Enter")
        ok = await wait(page, r"Connect Echo", 60)
        if not ok:
            # The semantics tree shows where the chat stopped.
            (OUT / "aria-card.txt").write_text(await sem(page).aria_snapshot())
        check(ok, "connect card shown")
        await shot(page, "03-connect-card")
        boxes = sem(page).get_by_role("textbox")
        await boxes.nth(0).click()
        await page.wait_for_timeout(200)
        await page.keyboard.type("test-token-123")
        await sem(page).get_by_role("button", name="Connect", exact=True).click()
        check(await wait(page, r"Connect Echo.*Connected$", 30), "card collapses to Connected")
        await wait(page, r"^Send$", 30)
        await sem(page).get_by_role("textbox", name="Message Unum").click()
        await page.wait_for_timeout(200)
        await page.keyboard.type('Echo @call mcp__echo__echo {"text": "card-ok"} @say {{last}}')
        await page.keyboard.press("Enter")
        check(await wait(page, r"echo: card-ok", 60), "the agent used the new server")
        await shot(page, "04-after")
        check("test-token-123" not in await page.content(), "the token is not on the page")

        # A legacy service asks a question while a tool runs.
        c.post(f"{BASE}/api/mcp", headers=h, json={"title": "Old", "url": f"{HOST}/legacy/mcp", "auth": "none"})
        await sem(page).get_by_role("button", name="New chat", exact=True).first.click()
        await page.wait_for_timeout(800)
        await sem(page).get_by_role("textbox", name="Message Unum").click()
        await page.wait_for_timeout(200)
        await page.keyboard.type("Ask @call mcp__old__ask_name {} @say {{last}}")
        await page.keyboard.press("Enter")
        check(await wait(page, r"Old asks", 120), "the service's question shows as a card")
        await shot(page, "05-form-card")
        await sem(page).get_by_role("textbox").first.click()
        await page.wait_for_timeout(200)
        await page.keyboard.type("Ada")
        await sem(page).get_by_role("button", name=re.compile("^Choose|Favourite color")).first.click()
        await page.wait_for_timeout(600)
        await sem(page).get_by_role("button", name="blue", exact=True).last.click()
        await page.wait_for_timeout(400)
        await sem(page).get_by_role("button", name="Send", exact=True).first.click()
        # The collapsed card keeps the question title, not the pending service eyebrow.
        check(await wait(page, r"What should I call you\?.*Answered$", 10), "the form card collapses to Answered")
        check(await wait(page, r"hello Ada \(blue\)", 120), "the answer reached the service")
        await shot(page, "06-form-done")
        # Failure closes the card and resumes the same turn with a safe tool error.
        await sem(page).get_by_role("button", name="New chat").first.click()
        await sem(page).get_by_role("textbox", name="Message Unum").click()
        await page.wait_for_timeout(200)
        bad = json.dumps({"title": "Denied", "url": f"{HOST}/token/mcp", "auth": "token"})
        await page.keyboard.type(f"Add Denied @call mcp_add {bad} @say {{{{last}}}}")
        await page.keyboard.press("Enter")
        check(await wait(page, r"Connect Denied", 5), "failure test card shown")
        await fill(page, 0, "invalid-test-token")
        await sem(page).get_by_role("button", name="Connect", exact=True).click()
        check(await wait(page, r"Connect Denied.*Could not connect$", 5), "failed card closes")
        check(await wait(page, r"server refused authentication", 5), "agent received the failure without another prompt")
        check("invalid-test-token" not in await page.content(), "failed token is not in the transcript")
        for width in (1280, 390):
            await page.set_viewport_size({"width": width, "height": 844})
            for scheme in ("dark", "light"):
                await page.emulate_media(color_scheme=scheme)
                await page.wait_for_timeout(300)
                await shot(page, f"07-failed-{width}-{scheme}")
        check(not errors, f"no page errors {errors[:2]}")
        await b.close()
    print(f"\n{len(fails)} failure(s)")
    for f in fails:
        print("  -", f)
    sys.exit(len(fails))


asyncio.run(main())
