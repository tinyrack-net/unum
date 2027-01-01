# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright", "httpx", "websockets", "pillow"]
# ///
"""Projects in the browser: create one through the dialog (browsing folders
of the paired environment), chat in it, and see the project and global chats apart.

    scripts/test.sh ui-projects

Screenshots of the sidebar, the dialog and a project chat at desktop and
phone width, dark and light.
"""

import asyncio
import env_fixture
import json
import os
import pathlib
import re
import sys

import httpx
from PIL import Image
from playwright.async_api import Page, async_playwright, expect
from setup_fixture import setup

BASE = sys.argv[1].rstrip("/")
OUT = pathlib.Path(sys.argv[2])
OUT.mkdir(parents=True, exist_ok=True)
fails: list[str] = []


def check(cond, msg):
    print(("ok   " if cond else "FAIL ") + msg, flush=True)
    if not cond:
        fails.append(msg)


def check_field_rails(scheme: str):
    """Measure actual glyph ink, not just Flutter's equally sized icon boxes."""
    with Image.open(OUT / f"02-search-mobile-{scheme}.png") as source:
        im = source.convert("RGB")
    # The mobile capture is 390 logical pixels wide at deviceScaleFactor 1.
    # Ignore rounded corners, border and antialiasing around faint strokes.
    background = im.getpixel((0, 0))[1]

    def ink(x, y):
        return abs(im.getpixel((x, y))[1] - background) > 65

    def bounds(left, right, y):
        # Restrict sampling to the central 24px content band of a 40px
        # control. The contrasting curved input border enters the old 38px
        # band (at x=20 and x=369), well outside the 20px glyph box.
        xs = [x for x in range(left, right) if any(ink(x, j) for j in range(y - 12, y + 12))]
        assert xs, f"missing {scheme} ink at {left}:{right}, y={y}"
        return xs[0], xs[-1]

    def center(pair):
        return (pair[0] + pair[1] + 1) / 2

    def width(pair):
        return pair[1] - pair[0] + 1

    select, search = [(bounds(20, 50, y), bounds(50, 175, y), bounds(330, 370, y))
                      for y in (88, 136)]
    for side in (0, 2):
        check(abs(center(select[side]) - center(search[side])) <= 1,
              f"{scheme} field icon rail {side}: {select[side]}, {search[side]}")
    check(abs(select[1][0] - search[1][0]) <= 2, f"{scheme} text starts align")
    check(abs(width(select[2]) - width(search[2])) <= 1,
          f"{scheme} disclosure and clear have comparable visible widths")


def sem(page: Page):
    return page.locator("flt-semantics-host")


async def labels(page: Page) -> list[str]:
    return await page.evaluate(
        "[...document.querySelectorAll('flt-semantics')].map(e => e.getAttribute('aria-label') || e.innerText || '')"
    )


async def wait(page: Page, pattern: str, timeout=30) -> bool:
    rx = re.compile(pattern, re.S)
    for _ in range(timeout * 4):
        if any(rx.search(l) for l in await labels(page)):
            return True
        await page.wait_for_timeout(250)
    return False


async def shots(page: Page, name: str, sizes=("desktop", "mobile")):
    dims = {"desktop": (1280, 860), "mobile": (390, 844), "tablet": (768, 1024), "small": (360, 640)}
    for tag in sizes:
        w, h = dims[tag]
        await page.set_viewport_size({"width": w, "height": h})
        for scheme in ("dark", "light"):
            await page.emulate_media(color_scheme=scheme)
            await page.wait_for_timeout(350)
            await page.screenshot(path=OUT / f"{name}-{tag}-{scheme}.png")
    if sizes != ("mobile",):
        await page.set_viewport_size({"width": 1280, "height": 860})
    await page.emulate_media(color_scheme="dark")
    await page.wait_for_timeout(300)


async def send(page: Page, text: str):
    await sem(page).get_by_role("textbox", name="Message Unum").click()
    await page.wait_for_timeout(150)
    await page.keyboard.type(text)
    await page.keyboard.press("Enter")


async def main():
    c = httpx.Client(timeout=60)
    token = setup(BASE, device='projects-ui')
    h = {"authorization": f"Bearer {token}"}
    env = env_fixture.pair(BASE, token)
    c.put(f"{BASE}/api/envs/{env}", headers=h, json={"display_name": "Dev box", "description": "Builds"}).raise_for_status()
    # A folder with instructions, made through the agent (mock LLM script).
    import websockets
    async with websockets.connect(BASE.replace("http", "ws", 1) + f"/ws?token={token}") as ws:
        await ws.send(json.dumps({"type": "open", "id": None}))
        await ws.recv()
        cmd = "mkdir -p /workspace/site/src /workspace/Workspaces/tinyrack/design /workspace/Workspaces/personal/design-system /workspace/.cache/design-hidden /workspace/Documents /workspace/Downloads /workspace/Projects /workspace/backups /workspace/bin && printf 'Use British spelling.\\n' > /workspace/site/AGENTS.md"
        await ws.send(json.dumps({"type": "user_message",
                                  "text": f"@call env_exec {json.dumps({'env': env, 'cmd': cmd})} @say done"}))
        while (event := json.loads(await ws.recv()))["type"] != "turn_done":
            if event["type"] == "request":
                assert event["request"]["tool"] == "env_exec" and event["request"]["arguments"]["cmd"] == cmd
                await ws.send(json.dumps({"type": "respond", "request": event["id"], "response": {"type": "approve"}}))

    async with async_playwright() as p:
        b = await p.chromium.launch()
        page = await b.new_page(viewport={"width": 1280, "height": 860}, color_scheme="dark")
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
        await page.wait_for_timeout(1200)
        check(await wait(page, r"Add project", 3) and await wait(page, r"General chats", 3), "empty projects have a distinct action above general chats")
        await shots(page, "01-empty")
        # Another client writes while this tab stays on the same route.
        remote = c.post(f"{BASE}/api/projects", headers=h, json={
            "name": "Remote project", "env": env, "path": "/workspace/Documents",
        }).raise_for_status().json()
        url = f"{BASE}/api/projects/{remote['id']}"
        check(await wait(page, "Remote project", 5), "idle sidebar receives remote project")
        await page.screenshot(path=OUT / "01-remote-desktop-dark.png")
        await page.context.set_offline(True)
        c.put(url, headers=h, json={"name": "Recovered project"}).raise_for_status()
        await page.context.set_offline(False)
        check(await wait(page, "Recovered project", 8), "reconnect catches rename without a chat ID change")
        await page.screenshot(path=OUT / "01-recovered-desktop-dark.png")
        c.delete(url, headers=h).raise_for_status()
        await sem(page).get_by_role("button", name="Options for project Recovered project").wait_for(
            state="hidden", timeout=5000)
        check(not any("Recovered project" in label for label in await labels(page)), "remote delete reflected")
        toggle = sem(page).get_by_role("button", name="Toggle sidebar")
        # Flutter drops the placeholder from semantics once the field has text.
        field = sem(page).get_by_role("textbox").last
        await field.click()
        await page.keyboard.insert_text("Draft before toggling the sidebar")
        await toggle.click()
        await sem(page).get_by_role("button", name="Add project").wait_for(state="hidden", timeout=3000)
        await toggle.click()
        await sem(page).get_by_role("button", name="Add project").wait_for(timeout=3000)
        send_button = sem(page).get_by_role("button", name="Send", exact=True)
        check(await send_button.is_enabled(), "sidebar toggle preserves the typed draft")
        await field.click()
        await page.keyboard.press("ControlOrMeta+a")
        await page.keyboard.press("Backspace")

        await sem(page).get_by_role("button", name="Add project").click()
        check(await wait(page, r"Open this folder", 3), "the new project dialog opens")
        check(await wait(page, r"^site$"), "the dialog lists folders of the paired environment")
        await shots(page, "02-dialog", sizes=("desktop", "tablet", "mobile", "small"))
        await sem(page).get_by_role("button", name="New folder", exact=True).first.click(timeout=3000)
        check(await wait(page, r"Create and open", 3), "switches to new folder")
        await shots(page, "02-new")
        await sem(page).get_by_role("button", name="Cancel new folder", exact=True).click(timeout=3000)
        search = sem(page).get_by_role("textbox").last
        await search.click()
        await page.wait_for_timeout(150)
        await page.keyboard.insert_text("design")
        check(await wait(page, r"/workspace/Workspaces/tinyrack/design", 4), "recursive result contains the full path")
        check(not any("design-hidden" in v for v in await labels(page)), "prunes hidden subtrees")
        await shots(page, "02-search")
        for scheme in ("light", "dark"):
            check_field_rails(scheme)
        await sem(page).get_by_role("button", name="Show hidden folders").click(timeout=3000)
        check(await wait(page, r"design-hidden", 3), "hidden toggle restarts the search")
        await sem(page).get_by_role("button", name="Hide hidden folders").click(timeout=3000)
        await search.click()
        await page.keyboard.press("ControlOrMeta+a")
        await page.keyboard.press("Backspace")
        await sem(page).get_by_role("button", name="Workspaces", exact=True).click(timeout=3000)
        await sem(page).get_by_role("button", name="tinyrack", exact=True).click(timeout=3000)
        check(await wait(page, r"/workspace/Workspaces/tinyrack", 3), "nested path is visible")
        trail = sem(page).get_by_text(re.compile(r"Breadcrumb.*Workspaces", re.S)).last
        bounds = await trail.bounding_box(timeout=3000)
        await page.mouse.move(bounds["x"] + bounds["width"] / 4, bounds["y"] + bounds["height"] / 2)
        await shots(page, "02-path")
        await sem(page).get_by_role("button", name="Home", exact=True).click(timeout=3000)
        await sem(page).get_by_role("button", name="site", exact=True).click()
        check(await wait(page, r"^src$"), "opening a folder lists its sub-folders")
        await sem(page).get_by_role("button", name="Open this folder").click()
        check(await wait(page, r"This chat uses the site folder"), "creating opens a new chat in the project")
        check("/p/" in page.url, f"the project chat has an address ({page.url})")
        await shots(page, "03-project-new-chat")
        await sem(page).get_by_role("button", name="Options for project site").click(timeout=3000)
        check(await wait(page, r"Delete project", 3), "compact project trigger opens a full-size menu")
        await shots(page, "03b-project-menu", sizes=("desktop",))
        await page.keyboard.press("Escape")

        await send(page, "Read the rules @say {{project}}")
        check(await wait(page, r"British spelling", 20), "the project's AGENTS.md reaches the assistant")
        await shots(page, "04-project-chat")

        new_chat = sem(page).get_by_role("button", name="New chat", exact=True)
        await new_chat.first.wait_for(timeout=5000)  # Sidebar remounts after the mobile capture.
        check(await new_chat.count() == 1, 'one new chat action even with an expanded project')
        await new_chat.click()
        await page.wait_for_url(BASE + '/new', timeout=3000)
        await sem(page).get_by_role('button', name='General chat', exact=True).last.click(timeout=3000)
        # The folder is shown in the new-chat picker, not in a saved chat.
        await sem(page).get_by_role('button', name='site Dev box · /workspace/site', exact=True).click(timeout=3000)
        check(await wait(page, r'This chat uses the site folder', 3), 'desktop picker switches from general to the project')
        await sem(page).get_by_role('textbox').last.click()
        await page.wait_for_timeout(150)
        await page.keyboard.type('Global chat @say hello from global')
        await sem(page).get_by_role('button', name='site', exact=True).last.click(timeout=3000)
        await sem(page).get_by_role('button', name='General chat', exact=True).last.click(timeout=3000)
        await page.wait_for_url(BASE + '/new', timeout=3000)
        await sem(page).get_by_role('button', name='Send', exact=True).click(timeout=3000)
        check(await wait(page, r"hello from global", 20), "switching to general preserves and sends the draft")
        await page.wait_for_timeout(500)
        projects = c.get(f"{BASE}/api/projects", headers=h).json()
        convs = c.get(f"{BASE}/api/conversations", headers=h).json()
        check(sum(1 for x in convs if x.get("project") == projects[0]["id"]) == 1
              and sum(1 for x in convs if x.get("is_main") and not x.get("project")) == 1
              and sum(1 for x in convs if not x.get("project") and not x.get("is_main")) == 2,
              "one project chat and the global chats are kept apart")
        await shots(page, "05-sidebar-both")
        await sem(page).get_by_role('button', name='site Dev box', exact=True).first.hover()
        await sem(page).get_by_role('button', name='New chat in site', exact=True).click(timeout=3000)
        check(await wait(page, r'This chat uses the site folder', 3), 'desktop plus preselects the project from a global chat')
        await sem(page).get_by_role('button', name='site', exact=True).last.click(timeout=3000)
        await sem(page).get_by_role('button', name='General chat', exact=True).last.click(timeout=3000)
        await page.wait_for_url(BASE + '/new', timeout=3000)

        # Phone: the drawer shows projects and chats.
        await page.set_viewport_size({"width": 390, "height": 844})
        await page.wait_for_timeout(500)
        await sem(page).get_by_role('button', name='General chat', exact=True).last.click(timeout=3000)
        await sem(page).get_by_role('button', name='site Dev box · /workspace/site', exact=True).click(timeout=3000)
        check(await wait(page, r'This chat uses the site folder', 3), 'mobile sheet selects a project')
        await sem(page).get_by_role("button", name="Open navigation").click()
        check(await wait(page, r"site", 3) and await wait(page, r"Dev box", 3), "the drawer shows the project and environment")
        # No drawer reopen, navigation or reload after the other client writes.
        async with websockets.connect(BASE.replace("http", "ws", 1) + f"/ws?token={token}") as ws:
            await ws.send(json.dumps({"type": "open", "id": None}))
            await ws.recv()
            await ws.send(json.dumps({"type": "user_message", "text": "Mobile sync @say hello"}))
            async with asyncio.timeout(15):
                while json.loads(await ws.recv())["type"] != "turn_done":
                    pass
        check(await wait(page, "Mobile sync", 5), "open phone drawer receives new remote chat")
        await shots(page, "06-drawer", sizes=("mobile",))
        project_chat = next(x for x in convs if x.get('project'))
        global_chat = next(x for x in convs if x['title'].startswith('Global chat'))
        for chat in [project_chat, global_chat]:
            await sem(page).get_by_role('button', name=chat['title'], exact=True).click(timeout=3000)
            await page.wait_for_url(f"**/c/{chat['id']}", timeout=3000)
            await sem(page).get_by_role('button', name='Open navigation').wait_for(timeout=3000)
            await page.wait_for_timeout(350)  # Include drawer dismissal and popstate.
            check(page.url.endswith('/c/' + chat['id']), 'closing navigation keeps the selected chat URL')
            check(not await page.evaluate("['INPUT','TEXTAREA'].includes(document.activeElement.tagName)"),
                  'opening a saved chat leaves the keyboard closed')
            if chat == project_chat:
                await sem(page).get_by_role('textbox').last.click()
                await page.wait_for_function("['INPUT','TEXTAREA'].includes(document.activeElement.tagName)", timeout=3000)
                await sem(page).get_by_role('button', name='Open navigation').click()
        await page.set_viewport_size({"width": 1280, "height": 860})

        await page.goto(BASE + "/settings/environments")
        await page.wait_for_selector("flt-semantics-placeholder", state="attached", timeout=10000)
        await page.evaluate("document.querySelector('flt-semantics-placeholder')?.click()")
        await sem(page).get_by_role("button", name=re.compile(r"\bDev box\b")).click(timeout=5000)
        await page.wait_for_url(BASE + "/settings/environments/env-" + env, timeout=3000)
        fields = sem(page).get_by_role("textbox")
        await fields.nth(1).wait_for(timeout=5000)
        check(await fields.count() == 2 and await fields.first.is_editable() and await fields.last.is_editable(),
              "environment editor opens with editable name and description")
        await shots(page, "07-edit-environment")
        for i, value in enumerate(["Build server", "Use for CI runs"]):
            await sem(page).get_by_role("textbox").nth(i).click(timeout=3000)
            await page.wait_for_timeout(200)
            await page.keyboard.press("ControlOrMeta+a")
            await page.keyboard.type(value)
        await sem(page).get_by_role("button", name="Save", exact=True).click(timeout=3000)
        await page.wait_for_url(BASE + "/settings/environments", timeout=5000)
        await sem(page).get_by_role("button", name=re.compile(r"\bBuild server\b")).click(timeout=5000)
        await page.wait_for_url(BASE + "/settings/environments/env-" + env, timeout=3000)
        # Flutter populates native input values when a field gains focus.
        for label, value in [("Display name", "Build server"), ("Description", "Use for CI runs")]:
            field = sem(page).get_by_role("textbox", name=re.compile(r"^" + label + r"\b"))
            await field.click(timeout=3000)
            await expect(field).to_have_value(value)
        saved = c.get(f"{BASE}/api/envs", headers=h).json()[0]
        check(saved["display_name"] == "Build server" and saved["description"] == "Use for CI runs"
              and saved["name"] == env, "editing preserves the environment ID")
        # Creation must be exclusive: never adopt an existing folder by accident.
        payload = {"name": "new-site", "env": env, "path": "/workspace", "create_folder": True}
        created = c.post(f"{BASE}/api/projects", headers=h, json=payload)
        check(created.status_code == 200 and created.json()["path"] == "/workspace/new-site",
              "creates a child directory and registers it")
        check(c.post(f"{BASE}/api/projects", headers=h, json={**payload, "name": "site"}).status_code == 400,
              "new folder never reuses an existing directory")
        check(c.post(f"{BASE}/api/projects", headers=h, json={**payload, "name": "../other"}).status_code == 400,
              "new folder accepts one name only")
        # No environment: the project action should lead to pairing, not a folder picker.
        await page.route("**/api/envs", lambda route: route.fulfill(json=[]))
        await page.goto(BASE + "/")
        await page.wait_for_selector("flt-semantics-placeholder", state="attached", timeout=10000)
        await page.evaluate("document.querySelector('flt-semantics-placeholder')?.click()")
        await sem(page).get_by_role("button", name="Add project").click(timeout=10000)
        check(await wait(page, "A project needs a folder", 4), "projects explain the connection requirement")
        await shots(page, "08-no-environments")
        await sem(page).get_by_role("button", name="Environments", exact=True).click(timeout=4000)
        check(await wait(page, "Pair standalone envd", 4), "project action opens environment settings")
        await page.unroute("**/api/envs")
        # A connected Windows relay advertises Linux without probing the guest.
        # Simulate the first folder operation without requiring WSL in browser CI.
        guest = {"name": "pc-wsl-ubuntu", "os": "linux", "state": "connected",
                 "display_name": "Office PC · WSL: Ubuntu", "create_dir": True,
                 "wsl": {"parent_env": "pc", "distribution": "Ubuntu", "version": 2}}
        await page.route("**/api/envs", lambda route: route.fulfill(json=[guest]))
        await page.route("**/api/envs/pc-wsl-ubuntu/home", lambda route: route.fulfill(json="/home/dev"))
        await page.route("**/api/envs/pc-wsl-ubuntu/dir?*", lambda route: route.fulfill(
            json=[{"name": "Linux Projects", "is_dir": True, "size": 0}]
            if "path=%2Fhome%2Fdev" in route.request.url else []))
        await page.goto(BASE + "/")
        await page.wait_for_selector("flt-semantics-placeholder", state="attached", timeout=10000)
        await page.evaluate("document.querySelector('flt-semantics-placeholder')?.click()")
        await sem(page).get_by_role("button", name="Add project").click(timeout=10000)
        check(await wait(page, "Office PC · WSL: Ubuntu", 3) and await wait(page, "Linux Projects", 3),
              "WSL project picker resolves the guest home on demand and shows the parent PC")
        await shots(page, "08-wsl")
        # Exercise real keyset queries with a one-row global window instead of
        # generating 51 model turns. Project pages keep their normal size.
        from urllib.parse import parse_qs, urlsplit, urlencode
        async def small_page(route):
            url = urlsplit(route.request.url)
            query = parse_qs(url.query)
            if 'project' not in query:
                query['limit'] = ['1']
            await route.continue_(url=url._replace(query=urlencode(query, doseq=True)).geturl())

        convs = c.get(f'{BASE}/api/conversations', headers=h).raise_for_status().json()
        assert sum(bool(x.get('is_main')) for x in convs) == 1
        global_rows = [x for x in convs if not x.get('project') and not x.get('is_main')]
        assert len(global_rows) == 3
        await page.route('**/api/conversations/page?*', small_page)
        for width, height, theme in [(1280, 860, 'light'), (390, 844, 'dark')]:
            await page.set_viewport_size({'width': width, 'height': height})
            await page.emulate_media(color_scheme=theme)
            await page.goto(BASE + '/')
            await page.wait_for_selector('flt-semantics-placeholder', state='attached', timeout=10000)
            await page.evaluate("document.querySelector('flt-semantics-placeholder')?.click()")
            if width == 390:
                await sem(page).get_by_role('button', name='Open navigation').click(timeout=5000)
            more = sem(page).get_by_role('button', name='Load more', exact=True)
            await more.wait_for(timeout=5000)
            await page.wait_for_timeout(450)
            await page.screenshot(path=OUT / f'paging-{width}-{theme}-before.png')
            for _ in global_rows[1:]:
                async with page.expect_response(lambda response: '/api/conversations/page?' in response.url and 'cursor=' in response.url) as more_response:
                    await more.click(timeout=5000)
                assert (await more_response.value).status == 200
            await more.wait_for(state='hidden', timeout=5000)
            for chat in global_rows:
                check(await wait(page, re.escape(chat['title'][:18]), 3), 'loaded global row visible')
            await page.screenshot(path=OUT / f'paging-{width}-{theme}-after.png')
            check(True, f'{width}: global paging appends all remaining conversations')
        check(not errors, f"no page errors {errors[:3]}")
        await b.close()
    print(f"{len(fails)} failure(s)")
    sys.exit(1 if fails else 0)


asyncio.run(main())
