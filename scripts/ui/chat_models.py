# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright", "pillow"]
# ///
"""Exercise the header chat setup and adaptive composer with browser-only fixtures. No setup or LLM calls."""
from account_fixture import account as fixture_account
import asyncio
from io import BytesIO
import json
import math
from pathlib import Path
import re
import sys
from urllib.parse import urlparse

from PIL import Image, ImageChops
from playwright.async_api import async_playwright

BASE, OUT = sys.argv[1:3]
Path(OUT).mkdir(exist_ok=True, parents=True)
CURRENT = 'cliproxyapi/claude-opus-5-5'
TARGET = 'vendor/RAW_coder-1.0'


def provider(key, name):
    return dict(id=key, name=name, kind='local', preset='bifrost', base_url='http://mock.invalid/v1', protocol='chat',
                auth='bearer', auth_header='', header_templates={}, extra_body={}, model_overrides={},
                model_efforts={}, automatic_windows={}, key_source='none', header_names=[])


async def check_multiline(page, host, size, trigger):
    """The editor grows to eight lines, then scrolls above a fixed toolbar."""
    field = host.get_by_role('textbox').last
    header = await trigger.bounding_box()
    assert header['y'] < 100 and header['width'] == header['height'], header
    attach = host.get_by_role('button', name='Attach', exact=True).last
    plus = await attach.bounding_box()
    lines = [f'{i:02} 현재 입력 중' for i in range(1, 25)]

    async def fill(count):
        await page.keyboard.press('ControlOrMeta+a')
        await page.keyboard.insert_text('\n'.join(lines[:count]))
        await page.wait_for_timeout(250)
        assert await trigger.bounding_box() == header, 'header moved with the editor'
        return await field.bounding_box()

    one = await fill(1)
    assert one['x'] > plus['x'], (one, plus)
    await page.screenshot(path=Path(OUT) / f'{size}-short.png')
    await page.keyboard.press('ControlOrMeta+a')
    await page.keyboard.insert_text('가나다라마바' * 13)
    await page.wait_for_timeout(450)
    wrapped = await field.bounding_box()
    assert wrapped['width'] > one['width'] and wrapped['y'] < one['y'], (wrapped, one)
    await page.screenshot(path=Path(OUT) / f'{size}-wrap.png')
    # Chromium can replace the accessible textbox when its bounds change.
    await field.click()
    await page.wait_for_timeout(150)
    seven = await fill(7)
    rail = await attach.bounding_box()
    eight = await fill(8)
    assert one['height'] < seven['height'] < eight['height']
    # Compare only the line numbers, not the blinking caret or scrollbar.
    clip = dict(x=eight['x'] + 6, y=eight['y'] + 8, width=32, height=eight['height'] - 24)
    first = await page.screenshot(clip=clip)
    assert await fill(24) == eight, 'composer grew beyond eight lines'
    assert await attach.bounding_box() == rail, 'attachment moved while scrolling'
    last = await page.screenshot(clip=clip)
    assert last != first, 'editor did not follow the caret'
    await page.screenshot(path=Path(OUT) / f'{size}-multiline.png')
    x, y = eight['x'] + eight['width'] / 2, eight['y'] + eight['height'] / 2
    if size == 'mobile':
        cdp = await page.context.new_cdp_session(page)
        # Deliver the drag to Flutter, not the semantics overlay.
        await host.evaluate('el => el.inert = true')
    for direction, expected in [(-1, first), (1, last)]:
        if size == 'mobile':
            # Cover the full hidden text even with no inertial fling. Base
            # the gesture on measured line height, not the previous font.
            line_height = eight['height'] - seven['height']
            distance = eight['height'] * .75
            drags = math.ceil((len(lines) - 8) * line_height / (distance - 24)) + 1
            for _ in range(drags):
                for i in range(9):
                    point = dict(x=x, y=y + direction * (4 - i) * distance / 8)
                    await cdp.send('Input.dispatchTouchEvent', dict(
                        type='touchStart' if i == 0 else 'touchMove', touchPoints=[point]))
                    await page.wait_for_timeout(12)
                await cdp.send('Input.dispatchTouchEvent', dict(type='touchEnd', touchPoints=[]))
                await page.wait_for_timeout(250)
        else:
            await page.mouse.move(x, y)
            await page.mouse.wheel(0, direction * 1600)
        await page.wait_for_timeout(350)
        actual = await page.screenshot(clip=clip)
        # Caret reveal and manual scroll can round the final offset a pixel apart.
        reference = Image.open(BytesIO(expected)).convert('L')
        observed = Image.open(BytesIO(actual)).convert('L')
        def mismatch(dy):
            shifted = ImageChops.offset(observed, 0, dy)
            diff = ImageChops.difference(reference, shifted)
            return sum(diff.crop((0, 2, diff.width, diff.height - 2)).histogram()[80:])
        assert min(map(mismatch, [-1, 0, 1])) < 20, f'cannot scroll to the editor boundary: {direction}'
    if size == 'mobile':
        await host.evaluate('el => el.inert = false')
        await field.click()
    await page.keyboard.press('ControlOrMeta+a')
    await page.keyboard.press('Backspace')
    await page.wait_for_timeout(250)
    assert await field.bounding_box() == one, 'editor did not shrink back to one line'
    print('ok:', size, 'eight-line cap and internal scrolling', flush=True)


async def exercise(browser, size, width, height):
    page = await browser.new_page(viewport=dict(width=width, height=height), has_touch=size == 'mobile')
    page.set_default_timeout(5000)
    page.on('console', lambda msg: print(msg.text[:300]) if msg.type == 'error' else None)
    errors = []
    page.on('pageerror', lambda e: errors.append(str(e)))
    await page.add_init_script('''
        localStorage.setItem('flutter.core.url', JSON.stringify(location.origin));
        localStorage.setItem('flutter.core.token', JSON.stringify('fixture'));
    ''')
    sent = asyncio.Future()

    def socket(ws):
        def receive(message):
            request = json.loads(message)
            if request['type'] == 'open':
                ws.send(json.dumps(dict(type='opened', id=None, running=False, items=[], request_id=request['request_id'])))
            if request['type'] == 'user_message':
                sent.set_result(request['selection'])
        ws.on_message(receive)

    await page.route_web_socket(re.compile(r'/api/events'), lambda ws: None)
    await page.route_web_socket(re.compile(r'/ws(?:\?|$)'), socket)
    responses = {
        '/api/me': fixture_account(), '/api/status': dict(name='Unum', version='test', configured=True, auth=dict(mode='password'),
                            llm_defaults=dict(base_url='', model='', has_key=False, presets=[])),
        '/api/agents': dict(revision=0, default_id='unum', agents=[dict(
            id='unum', name='Unum', description='General-purpose assistant', instructions='', model=None,
            allow_subagent=True, permissions={}, agent_edit=False, enabled=True)]),
        '/api/schedules/unread': 0,
        '/api/settings/chat': dict(defaultSendMode='steer', steeringMode='all', followUpMode='one-at-a-time'),
        '/api/conversations/page': dict(items=[]), '/api/settings/features': {},
        '/api/settings/providers': dict(default_model=dict(provider='a', model=CURRENT), presets=[], providers=[
            provider('a', 'My Gateway'), provider('b', 'Work')]),
        '/api/settings/providers/a/models': [CURRENT, 'shared/model', 'vendor/fast', 'vendor/fast'],
        '/api/settings/providers/a/options': dict(efforts=[], default_effort=None),
        '/api/settings/providers/b/options': dict(efforts=['low', 'high'], default_effort=None),
        '/api/settings/providers/b/models': ['shared/model', TARGET, 'work/reasoning', 'work/small'],
    }

    async def handle(route):
        path = urlparse(route.request.url).path
        await route.fulfill(json=responses.get(path, []))

    await page.route('**/api/**', handle)
    host = page.locator('flt-semantics-host')
    try:
        await page.goto(BASE)
        await page.locator('flt-semantics-placeholder').evaluate('el => el.click()', timeout=15000)
        trigger = host.get_by_role('button', name=CURRENT).last
        if size == 'mobile':
            # A tap sends down and up together, hiding regressions where only
            # the sheet's open state paints. Hold a real touch between frames.
            await trigger.wait_for()
            cdp = await page.context.new_cdp_session(page)
            box = await trigger.bounding_box()
            point = dict(x=box['x'] + box['width'] / 2, y=box['y'] + box['height'] / 2)

            async def capture(state):
                data = await page.screenshot(clip=box, path=Path(OUT) / f'mobile-trigger-{state}.png')
                return Image.open(BytesIO(data)).convert('RGB')

            # The accessibility overlay converts touches into a semantic click
            # on release. Hit the canvas instead, keeping the tree for checks.
            await host.evaluate('el => el.inert = true')
            rest = await capture('rest')
            await cdp.send('Input.dispatchTouchEvent', dict(type='touchStart', touchPoints=[point]))
            await page.wait_for_timeout(70)  # After press motion, before the tap deadline.
            down = await capture('down')
            assert not await host.get_by_text('Agent default').count()
            diff = ImageChops.difference(rest, down).convert('L')
            assert sum(diff.histogram()[8:]) > diff.width * diff.height / 3, 'Missing model press fill'
            await cdp.send('Input.dispatchTouchEvent', dict(type='touchEnd', touchPoints=[]))
            await host.evaluate('el => el.inert = false')
        else:
            await trigger.click()
        # One row per concept. The composer keeps its own controls only.
        await host.get_by_role('button', name=re.compile('^Agent')).last.wait_for()
        assert not await host.get_by_role('button', name=re.compile('^Thinking level')).count()
        await page.wait_for_timeout(450)
        await page.screenshot(path=Path(OUT) / f'{size}-setup.png')
        await host.get_by_role('button', name=re.compile('^Model')).last.click()
        await host.get_by_text('My Gateway').first.wait_for(state='attached')
        snapshot = await host.aria_snapshot()
        assert 'Server default' not in snapshot and 'Work' in snapshot, snapshot
        for scheme in ['dark', 'light']:
            await page.emulate_media(color_scheme=scheme)
            await page.wait_for_timeout(450)
            await page.screenshot(path=Path(OUT) / f'{size}-{scheme}.png')
        search = host.get_by_role('textbox', name='Search models')
        await search.click()
        await page.wait_for_timeout(150)
        await page.keyboard.type('raw_CODER')
        await host.get_by_text('vendor/fast', exact=True).wait_for(state='detached')
        await host.get_by_text(TARGET).last.click()
        await host.get_by_role('button', name=re.compile('^Thinking level')).last.click()
        await page.wait_for_timeout(450)
        await host.get_by_text('High', exact=True).last.click()
        await host.get_by_role('button', name='Reset to agent defaults').last.wait_for()
        await page.wait_for_timeout(450)
        await page.screenshot(path=Path(OUT) / f'{size}-chosen.png')
        await page.keyboard.press('Escape')
        await page.wait_for_timeout(450)
        # Pick first, then type and press Enter, as a person would.
        await host.get_by_role('textbox', name='Message Unum').click()
        await page.wait_for_timeout(250)
        await check_multiline(page, host, size, host.get_by_role('button', name=TARGET).last)
        await page.keyboard.type('test')
        await page.keyboard.press('Enter')
        assert await asyncio.wait_for(sent, 3) == dict(mode='pinned', agent_id='unum', provider='b', model=TARGET, effort='high')
        assert not errors, errors
        print(size, 'OK')
    except Exception:
        print(size, errors, await host.aria_snapshot() if await host.count() else 'No semantics')
        raise
    finally:
        await page.close()


async def main():
    async with async_playwright() as p:
        browser = await p.chromium.launch()
        for dims in [('desktop', 1280, 800), ('mobile', 390, 844)]:
            await exercise(browser, *dims)
        await browser.close()


asyncio.run(main())
