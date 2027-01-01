# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright", "pillow", "httpx"]
# ///
"""Walk through every screen of the web client and save screenshots.

    uv run scripts/ui/tour.py http://127.0.0.1:7000 DEV-SETUP <out-dir>
    scripts/test.sh ui-tour  # chat with a paired test envd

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

from mock_fixture import require_mock_url
from account_fixture import account as fixture_account
import asyncio
import env_fixture
import pathlib
import re
import sys

from PIL import Image
from playwright.async_api import Page, async_playwright

from setup_ui import finish_setup
from setup_fixture import setup

BASE, CODE, OUT = sys.argv[1], sys.argv[2], pathlib.Path(sys.argv[3])
CHAT = "--chat" in sys.argv
# --part setup: setup and chat; --part settings: everything after, on a
# server set up through the API. scripts/test.sh runs the parts side by side.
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
        if name == 'Back':
            await sem(page).get_by_role(role, name=name, exact=True).last.click(timeout=5000)
        elif name == 'Settings':
            await target.evaluate('e => e.click()', timeout=5000)
        else:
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


async def pointer_states(page: Page, group):
    """Check the actual painted row, not just Flutter's semantics flags."""
    await page.mouse.move(1, 1)
    await page.wait_for_timeout(250)  # let the viewport/theme transition finish
    original = await group.bounding_box(timeout=3000)
    if original is None:
        raise AssertionError("No visible activity summary")
    clip = {k: round(v) for k, v in original.items()}
    frames = []

    async def capture(state):
        if await group.bounding_box() != original:
            raise AssertionError(f"Activity moved during {state}")
        path = OUT / f"08-{state}.png"
        await page.screenshot(path=path, clip=clip)
        frames.append(Image.open(path).convert("RGB"))

    # Include the preceding user bubble: a transcript-wide SelectionArea
    # can select it even when the dragged header itself is not selectable.
    above = dict(clip, y=0, height=clip["y"])
    await page.mouse.move(1, 1)
    await page.wait_for_timeout(200)
    before = await page.screenshot(clip=above, path=OUT / "08-before.png")
    await capture("rest")
    await group.hover(timeout=3000)
    await page.wait_for_timeout(200)  # hover fill animation
    await capture("hover")
    await page.mouse.down()
    try:
        # Flutter web's ClickDebouncer holds pointerdown for 200 ms on
        # tappable semantics nodes. Then the 50 ms press transition starts.
        await page.wait_for_timeout(320)
        await capture("pressed")
        await page.mouse.move(1, 1)
    finally:
        await page.mouse.up()
    await page.wait_for_timeout(200)
    await capture("exit")
    if await page.screenshot(clip=above, path=OUT / "08-after.png") != before:
        problems.append("Dragging a summary changed the preceding message")
    fills = [frame.getpixel((frame.width // 2, frame.height // 2)) for frame in frames]
    if frames[0].tobytes() != frames[3].tobytes():
        problems.append("Dragging out left the summary selected or pressed")
    if len(set(fills[:3])) != 3 or fills[0] != fills[3]:
        problems.append(f"Expected distinct hover/press and restored resting surface: {fills}")


def check_group_rules(path, frame, start, end, top, minimum):
    """Find thin horizontal rules; check all pixels plus both outside neighbors."""
    center = (start + end) // 2
    rules = []
    for y in range(top, frame.height - 2):
        color = frame.getpixel((center, y))
        if any(abs(frame.getpixel((center, y + dy)) - color) < 4 for dy in (-2, 2)):
            continue
        if any(abs(frame.getpixel((center + dx, y)) - color) > 1 for dx in range(-110, 111, 4)):
            continue
        lo, hi = frame.crop((start, y, end, y + 1)).getextrema()
        if hi - lo > 1 or any(abs(frame.getpixel((x, y)) - color) <= 1 for x in (start - 1, end)):
            problems.append(f'{path.name}: expected divider [{start}, {end}) at y={y}')
        rules.append(y)
    if len(rules) < minimum:
        problems.append(f'{path.name}: expected at least {minimum} dividers, found {len(rules)}')
    return rules


def check_settings_alignment(path: pathlib.Path, size: str, scheme: str, skills: bool):
    """Check the painted toggle text and edge-to-edge rules of the seeded skill list."""
    frame = Image.open(path).convert('L')
    desktop = size == 'desktop'
    # Category pages share the centered 768px chat reading column. With a
    # 257px sidebar the painted divider has two half-pixel outer edges;
    # check every fully covered pixel and the neighboring edge pixels.
    pane = 257 if desktop else 0
    width = min(768, frame.width - pane - 2 * 16)
    left = (frame.width + pane - width + 1) // 2
    right = (frame.width + pane + width) // 2
    center = (left + right) // 2
    canvas = frame.getpixel((left - 3, 98))
    # The MCP introduction can wrap. Find the first rounded group's fill
    # just inside its leading edge, outside the text column.
    def filled(y):
        return abs(frame.getpixel((left + 6, y)) - canvas) >= 4

    top = next((y for y in range(75, 240) if all(filled(y + dy) for dy in range(32))), None)
    if top is None:
        problems.append(f'{path.name}: missing access toggle group')
        return
    bottom = next((y for y in range(top, frame.height) if not filled(y)), frame.height)
    if skills:
        # The first switch now belongs to the first skill in the same surface.
        rules = check_group_rules(path, frame, left, right, top, 2)
        if not rules:
            return
        surface_end, bottom = bottom, rules[0]
    ink = frame.point(lambda v: 255 if (v > 120 if scheme == 'dark' else v < 160) else 0)
    starts = []
    previous = -1
    for y in range(top, bottom):
        bounds = ink.crop((left, y, left + 130, y + 1)).getbbox()
        if bounds:
            if y - previous > 3:
                starts.append(bounds[0])
            else:
                starts[-1] = min(starts[-1], bounds[0])
            previous = y
    if len(starts) < (1 if skills else 2) or max(starts) - min(starts) > 1 or abs(min(starts) - 16) > 1:
        problems.append(f'{path.name}: toggle title/description starts: {starts}')
    if not skills:
        return
    # Skill names align with the permission row. Each rule spans the entire surface.
    label = left + 16
    for y, stop in zip(rules, rules[1:] + [surface_end]):
        bounds = ink.crop((label - 8, y + 1, center, stop)).getbbox()
        if not bounds or abs(bounds[0] - 8) > 1:
            problems.append(f'{path.name}: label left its text column below y={y}')


async def shot(page: Page, name: str):
    sizes = SIZES.copy()
    if name in {"03-setup-llm", "08-chat-done", "10-settings-model", "14-login"}:
        sizes["wide"] = (1920, 1080)
    for size, (w, h) in sizes.items():
        await page.set_viewport_size({"width": w, "height": h})
        for scheme in ("dark", "light"):
            await page.emulate_media(color_scheme=scheme)
            await page.wait_for_timeout(450)
            if size == "wide" and name == "10-settings-model":
                row = sem(page).get_by_role("button", name=re.compile(r"^Server\b")).first
                await row.wait_for(state="visible", timeout=5000)
            elif size == "wide":
                field = sem(page).get_by_role("textbox").first
                bounds = await field.bounding_box(timeout=3000)
                if name == '08-chat-done':
                    # TRChatTypography.columnWidth is 768, not the settings rail.
                    # Account for both dock insets and the inline action buttons.
                    expected = 768 - 2 * 32 - 116
                    assert bounds and abs(bounds['width'] - expected) <= 1, (name, bounds)
                else:
                    assert bounds and bounds['width'] >= 440, (name, bounds)
            path = OUT / f"{name}-{size}-{scheme}.png"
            await page.screenshot(path=path)
            if name in {"11c-settings-skills", "11c-settings-mcp"}:
                check_settings_alignment(path, size, scheme, name.endswith("skills"))
            if scheme == "dark":
                check_dark_text(path)
    await page.set_viewport_size({"width": 1280, "height": 800})
    await page.emulate_media(color_scheme="dark")
    print("captured", name)


async def open_lower_category(page: Page, label: str):
    # A viewport change resets the rail. Activate the semantic action rather
    # than clicking drifting screen coordinates during the scroll animation.
    await page.mouse.move(120, 640)
    await page.mouse.wheel(0, 1400)
    await sem(page).get_by_role("button", name=label, exact=True).click(trial=True, timeout=5000)
    await sem(page).get_by_role("button", name=label, exact=True).evaluate("e => e.click()", timeout=5000)
    await sem(page).get_by_role("heading", name=label).wait_for(timeout=5000)


async def settings_extra(page: Page):
    """Additional settings routes, including the gated developer page."""
    await click(page, "Settings")
    for label, slug in [("Agents & instructions", "agents"), ("Chat", "chat"), ("Skills", "skills"),
                        ("MCP services", "mcp"),
                        ("Files", "files"), ("This device", "this-device"), ("About", "about")]:
        if slug == "about":
            await open_lower_category(page, label)
        else:
            await click(page, label, exact=True)
        await shot(page, f"11c-settings-{slug}")
        if slug == "chat":
            toggle = sem(page).get_by_role("switch", name="Group tool calls", exact=True)
            await toggle.wait_for(timeout=3000)
            assert await toggle.get_attribute("aria-checked") == "true"
            await toggle.click(timeout=3000)
            await page.reload()
            await enable_semantics(page)
            await toggle.wait_for(timeout=5000)
            assert await toggle.get_attribute("aria-checked") == "false"
            await toggle.click(timeout=3000)
        if slug == "skills":
            await click(page, "New skill", exact=True)
            await shot(page, "11c-skill-editor")
            await page.mouse.move(850, 650)
            await page.mouse.wheel(0, 1600)
            await click(page, "Add reference file", exact=True)
            await page.wait_for_timeout(300)
            field = sem(page).get_by_role("textbox").first
            await field.click(timeout=3500)
            await page.keyboard.insert_text("references/examples/guide.md")
            await click(page, "Done", exact=True)
            await page.mouse.wheel(0, 1000)
            await page.wait_for_timeout(400)
            tree = await sem(page).aria_snapshot()
            assert all(part in tree for part in ("references", "examples", "guide.md")), tree
            await shot(page, "11d-skill-files")
            await click(page, "Back to skills", exact=True)
            await click(page, "Discard", exact=True)
    for _ in range(5):
        await click(page, "Unum version")
    await open_lower_category(page, "Developer options")
    await shot(page, "12g-settings-developer")


async def capsule_project(page):
    import json
    tools = {name: dict(entry='lib/math.js', export=name, description=name,
                        inputSchema={'type': 'object'}) for name in ('double', 'square')}
    files = {'capsule.json': json.dumps({'tools': tools}, indent=2),
             'lib/math.js': 'export const double = x => 2*x;\nexport const square = x => x*x;'}
    async def project(route):
        await route.fulfill(json={'name':'math', 'stored_keys':0, 'revision':3,
                                  'manifest':{'tools':tools}, 'files':files})
    async def library(route):
        await route.fulfill(json=[dict(
            id='math', title='math', revision=3, generation=0, tools=list(tools),
            has_view=False, has_browser=False, browser=False, internet=False, personal_data=False,
        )])
    await page.route('**/api/capsules/-/library*', library)
    await page.route('**/api/capsules/math', project)
    await page.goto(BASE + '/capsules/math')
    await enable_semantics(page)
    await sem(page).get_by_text('double', exact=True).or_(sem(page).get_by_label('double',exact=True)).first.wait_for(timeout=5000)
    await shot(page, '12-settings-capsule-project')
    await page.unroute('**/api/capsules/math', project)
    await page.unroute('**/api/capsules/-/library*', library)


async def settings_part(page: Page):
    """Settings, drawer and sign-out screens."""
    await click(page, "Settings")
    await click(page, "Language model", exact=True)
    await shot(page, "10-settings-model")
    await click(page, "Add provider", exact=True)
    # Opening width determines the route; resizing a live form preserves it.
    for scheme in ("dark", "light"):
        await page.emulate_media(color_scheme=scheme)
        await page.wait_for_timeout(350)
        await page.screenshot(path=OUT / f"10c-provider-add-desktop-{scheme}.png")
    await click(page, "Back", exact=True)
    await click(page, "Server")
    await click(page, "Choose a model")
    await page.wait_for_timeout(800)
    # Exercise the same provider editor from the phone settings route below.
    for scheme in ("dark", "light"):
        await page.emulate_media(color_scheme=scheme)
        await page.wait_for_timeout(300)
        await page.screenshot(path=OUT / f"10b-settings-model-picker-desktop-{scheme}.png")
    await page.emulate_media(color_scheme="dark")
    await click(page, "Back", exact=True)
    await click(page, "Environments")
    await page.wait_for_timeout(1500)
    await shot(page, "11-settings-environments")
    await click(page, "Add", exact=True)
    await shot(page, "11b-env-add")
    await page.keyboard.press("Escape")
    await page.wait_for_timeout(500)
    await click(page, "Back", exact=True)  # pairing → Environments
    await click(page, "Back", exact=True)  # Settings → main sidebar
    await click(page, "Capsules", exact=True)
    await shot(page, "12-settings-capsules")
    if PART == 'settings':
        await capsule_project(page)
    await click(page, "Settings")
    await click(page, "Notes")
    await shot(page, "12-settings-notes")
    await click(page, "Back", exact=True)
    await click(page, "Notes", exact=True)
    await click(page, "New note", exact=True)
    await type_into(page, 0, "Draft note")
    await shot(page, "12-note-editor")
    await click(page, "Scheduled tasks")
    await click(page, "Cancel", exact=True)
    assert page.url.endswith('/notes/new')
    await click(page, "Scheduled tasks")
    await click(page, "Discard", exact=True)
    await shot(page, "12-scheduled-tasks")
    await click(page, "New task", exact=True)
    await shot(page, "12-schedule-editor")
    await click(page, "Settings")
    await click(page, "Vault")
    await page.wait_for_timeout(1200)
    await shot(page, "12d-settings-vault")
    await click(page, "Permissions")
    await page.wait_for_timeout(1200)
    await shot(page, "12e-settings-policy")
    for label,group,shot_id in [('Tool permissions','Environments','12f-settings-tools'),
                               ('Skill permissions','System skills','12g-settings-skills')]:
        await click(page,label)
        # A group shows a summary only when it differs from the default. The
        # expandable role tells it apart from the settings sidebar.
        await sem(page).get_by_role('button',name=re.compile('^'+group),expanded=False).last.click(timeout=5000)
        await shot(page,shot_id)
        await sem(page).get_by_role('button', name='Back', exact=True).last.click()
        await page.wait_for_timeout(500)
    await page.set_viewport_size({"width":1280,"height":800})
    await page.emulate_media(color_scheme='dark')
    await click(page, "Account")
    await sem(page).get_by_role("button", name="Sign out", exact=True).wait_for(timeout=3500)
    assert "Signed-in devices" in await sem(page).aria_snapshot()
    await shot(page, "12b-settings-account")

    # Phone: settings list, then a category pushed over it.
    await page.set_viewport_size({"width": 390, "height": 844})
    await page.goto(f"{BASE}/settings")
    await enable_semantics(page)
    await page.wait_for_timeout(1200)
    for scheme in ("dark", "light"):
        await page.emulate_media(color_scheme=scheme)
        await page.wait_for_timeout(300)
        path = OUT / f"12c-settings-list-mobile-{scheme}.png"
        await page.screenshot(path=path)
        frame = Image.open(path).convert('L')
        # Three complete groups (4, 3, 3 rows) including Features.
        check_group_rules(path, frame, 12, frame.width - 12, 90, 7)
    await click(page, "Language model")
    await click(page, "Add provider", exact=True)
    back = sem(page).get_by_role("button", name="Back", exact=True).first
    assert await back.is_visible()
    for scheme in ("dark", "light"):
        await page.emulate_media(color_scheme=scheme)
        await page.wait_for_timeout(350)
        await page.screenshot(path=OUT / f"10c-provider-add-mobile-{scheme}.png")
    await click(page, "Back", exact=True)
    for scheme in ("light", "dark"):
        await page.emulate_media(color_scheme=scheme)
        await page.wait_for_timeout(350)
        await page.screenshot(path=OUT / f"10d-provider-phone-{scheme}.png")
    await click(page, "Server")
    await click(page, "Choose a model")
    await page.wait_for_timeout(400)
    for scheme in ("dark", "light"):
        await page.emulate_media(color_scheme=scheme)
        await page.wait_for_timeout(300)
        await page.screenshot(path=OUT / f"10b-settings-model-picker-mobile-{scheme}.png")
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

    await sem(page).get_by_role("button", name="Toggle sidebar").wait_for(timeout=5000)
    await click(page, "Settings")
    await click(page, "Account")
    await click(page, "Sign out", exact=True)
    await page.wait_for_timeout(1500)
    await shot(page, "14-login")
    await type_into(page, 0, "admin@localhost.invalid")
    await type_into(page, 1, "invalid-password")
    submit = sem(page).get_by_role("button", name="Sign in", exact=True)
    before = await submit.bounding_box()
    await submit.click()
    await sem(page).get_by_text("Incorrect email or password.", exact=True).wait_for(timeout=3500)
    assert await submit.bounding_box() == before, "login error moved the button"
    await page.screenshot(path=OUT / "14b-login-error.png")


async def main():
    async with async_playwright() as p:
        browser = await p.chromium.launch()
        page = await browser.new_page(viewport={"width": 1280, "height": 800}, color_scheme="dark")
        page.on("pageerror", lambda e: problems.append(f"pageerror: {e.stack or e}"))
        # A 401 is expected once: the session check right after signing out.
        page.on(
            "console",
            lambda m: m.type == "error"
            and "401" not in m.text
            and problems.append(f"console: {m.text[:200]}"),
        )
        if PART == 'capsules':
            from urllib.parse import urlsplit
            responses = {'/api/me': fixture_account(), '/api/status': dict(name='Unum', version='test', configured=True, auth=dict(mode='password'),
                         llm_defaults=dict(base_url='', model='', has_key=False, presets=[])),
                         '/api/settings/chat': dict(defaultSendMode='steer', steeringMode='all', followUpMode='one-at-a-time'),
                         '/api/schedules/unread': 0, '/api/settings/features': {}, '/api/capsules':['math'],
                         '/api/agents': dict(revision=0, default_id='unum', agents=[dict(
                             id='unum', name='Unum', description='General-purpose assistant', instructions='', model=None,
                             allow_subagent=True, permissions={}, agent_edit=False, enabled=True)]),
                         '/api/settings/providers': {'providers': [], 'presets': []}}
            async def fixture(route):
                path=urlsplit(route.request.url).path
                await route.fulfill(json=responses.get(path, []))
            await page.route('**/api/**', fixture)
            await page.route_web_socket(re.compile(r'.*'), lambda ws: None)
            await page.add_init_script("localStorage.setItem('flutter.core.url', JSON.stringify(location.origin));localStorage.setItem('flutter.core.token', JSON.stringify('fixture'));")
            await capsule_project(page)
            await browser.close()
            return report()
        if PART in {"settings", "settings-extra"}:
            import json
            import urllib.request

            st = json.load(urllib.request.urlopen(BASE + "/api/status"))
            require_mock_url(st["llm_defaults"]["base_url"])
            token = setup(BASE, CODE, PASSWORD, "tour")
            await page.goto(BASE + "/")
            await page.evaluate(
                f"localStorage.setItem('flutter.core.url', JSON.stringify('{BASE}'));"
                f"localStorage.setItem('flutter.core.token', JSON.stringify('{token}'));")
            await page.goto(BASE + "/")
            await enable_semantics(page)
            await page.wait_for_timeout(1500)
            if PART == "settings-extra":
                await settings_extra(page)
            else:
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
        if PART == "setup" and CHAT:
            # Only the mock stack: aim the connection at our fixture.
            status = await (await page.request.get(BASE + "/api/status")).json()
            mock = status["llm_defaults"]["base_url"]
            require_mock_url(mock)
            go = mock.removesuffix("/v1") + "/go"
            async def verify_mock(route):
                if route.request.post_data_json["connection"].get("base_url") != go:
                    await route.abort()
                    return
                await route.continue_()
            await page.route("**/api/llm/connections/check", verify_mock)
            # Keep every field in the Flutter semantics viewport.
            await page.set_viewport_size({'width': 1280, 'height': 2000})
            await page.wait_for_timeout(500)
            # The preset's session header has to survive the switch.
            await click(page, "OpenCode Go", exact=True)
            await page.wait_for_timeout(500)
            await click(page, "Switch to Custom", exact=True)
            await page.wait_for_timeout(500)
            fields = sem(page).get_by_role('textbox')
            await fields.nth(1).click()
            await page.wait_for_timeout(200)
            await page.keyboard.press("ControlOrMeta+a")
            await page.keyboard.type(go)
            await type_into(page, 2, 'mock-go-key')
            await sem(page).get_by_role("button", name=re.compile(r"^Header\b"), expanded=False).last.click(timeout=5000)
            await page.wait_for_timeout(400)
            await sem(page).get_by_role('button', name='Add header', exact=True).last.click(timeout=5000)
            await sem(page).get_by_role('button', name='Header 2', exact=True).wait_for(timeout=5000)
            await fields.nth(5).click(timeout=5000)
            await page.keyboard.type('X-Test-Client')
            await sem(page).get_by_role('button', name='Insert', exact=True).last.click(timeout=5000)
            await click(page, 'Add secret')
            await sem(page).get_by_role('textbox', name=re.compile('^Secret')).last.click(timeout=5000)
            await page.keyboard.type('mock-go-header')
            await click(page, 'Insert', exact=True)
            await shot(page, "03b-setup-provider")
            async with page.expect_response(lambda r: r.url.endswith('/api/llm/connections/check'), timeout=8000) as loading:
                await click(page, 'Connect', exact=True)
            assert (await loading.value).ok, 'Mock model discovery failed'
        else:
            await click(page, "Server defaults", exact=True)
        await page.wait_for_timeout(800)
        if PART == "setup" and CHAT:
            await sem(page).get_by_role("button", name=re.compile("Choose a model")).last.click(timeout=3000)
            await sem(page).get_by_text("mock-other").or_(sem(page).get_by_label("mock-other")).last.click(timeout=3000)
            await page.wait_for_timeout(400)
        await shot(page, "03c-setup-model")
        await finish_setup(page)
        await page.wait_for_timeout(2500)
        await shot(page, "05-chat-empty")
        for size, (w, h) in SIZES.items():
            await page.set_viewport_size({"width": w, "height": h})
            model = "mock-other" if PART == "setup" and CHAT else "mock-model"
            await click(page, f"This chat · Unum · {model}", exact=True)
            for scheme in ("dark", "light"):
                await page.emulate_media(color_scheme=scheme)
                await page.wait_for_timeout(450)
                await page.screenshot(path=OUT / f"05a-chat-model-{size}-{scheme}.png")
            await page.mouse.click(w // 2, 16)
            await page.wait_for_timeout(350)
        await page.set_viewport_size({"width": 1280, "height": 800})
        await page.emulate_media(color_scheme="dark")

        if CHAT:
            token = await page.evaluate("JSON.parse(localStorage.getItem('flutter.core.token'))")
            env_fixture.pair(BASE, token)
            box = sem(page).get_by_role("textbox").last
            await box.click()
            await page.wait_for_timeout(200)
            # Scripted (scripts/mock_llm.py): adjacent calls, then markdown
            # with a table, a code block and bold text.
            await page.keyboard.type(
                "test-linux에서 uname -a 결과를 표로 정리해줘 "
                '@progress env_list {} @call env_exec {"env": "test-linux", "cmd": "uname -a"} '
                "@say **결과**입니다.\\n\\n```bash\\nuname -a\\n```\\n\\n| 항목 | 값 |\\n|---|---|\\n"
                "| 커널 | **Linux** |\\n| 상태 | 완료 |"
            )
            await page.screenshot(path=OUT / "06-chat-typing-desktop-dark.png")
            await page.keyboard.press("Enter")
            summary = sem(page).get_by_role("button", name="Thought process").first
            await summary.wait_for(timeout=3000)
            await page.screenshot(path=OUT / "07-chat-running-desktop-dark.png")
            await sem(page).get_by_role("button", name="Regenerate answer").wait_for(timeout=5000)
            group = sem(page).get_by_role("button", name="Tool calls: 2, Done", exact=True)
            await group.click(timeout=5000)
            await sem(page).get_by_role("button", name="List environments, Done", exact=True).wait_for(timeout=3000)
            await summary.click(timeout=3000)
            await sem(page).get_by_role("button", name="Thought process", expanded=True).wait_for(timeout=3000)
            await sem(page).get_by_text("Check the workspace first.").or_(
                sem(page).get_by_label("Check the workspace first.")
            ).first.wait_for(timeout=3000)
            await page.screenshot(path=OUT / "07b-summary-open.png")
            await summary.click(timeout=3000)
            await sem(page).get_by_role("button", name="Thought process", expanded=False).wait_for(timeout=3000)
            await group.click(timeout=3000)
            # Check pointer states before resizing. Flutter web keeps a stale
            # semantics scroll offset when a list stops scrolling after a
            # resize, so hit targets drift from the painted rows.
            await summary.wait_for(state="hidden", timeout=3000)
            await sem(page).get_by_role('button', name='Branch from here').wait_for(timeout=3000)
            await sem(page).get_by_role('button', name='Regenerate answer').wait_for(timeout=3000)
            await pointer_states(page, group)
            await shot(page, "08-chat-done")
            # Grouped details must be independently accessible, even after
            # switching themes and viewport sizes.
            await group.wait_for(timeout=3000)
            await group.click(timeout=3000)
            await shot(page, "08b-chat-steps")
            tool = sem(page).get_by_role("button", name="Run command, uname -a, Done", exact=True).first
            await tool.click(timeout=3000)
            await shot(page, "09-chat-tool-open")
            await group.click(timeout=3000)
            await tool.wait_for(state="hidden", timeout=3000)
            await group.click(timeout=3000)
            await tool.wait_for(timeout=3000)
            if await tool.get_attribute("aria-expanded") != "true":
                problems.append("Reopening a group lost the expanded command")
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
