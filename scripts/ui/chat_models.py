# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright", "pillow"]
# ///
"""Exercise the composer select with browser-only fixtures. No setup or LLM calls."""
import asyncio
from io import BytesIO
import json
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


def provider(key, name, model):
    return dict(id=key, name=name, preset='bifrost', base_url='', model=model,
                key_source='none', header_names=[])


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
                ws.send(json.dumps(dict(type='opened', id=None, running=False, items=[])))
            if request['type'] == 'user_message':
                sent.set_result(request['selection'])
        ws.on_message(receive)

    await page.route_web_socket(re.compile(r'/ws(?:\?|$)'), socket)
    responses = {
        '/api/status': dict(name='Unum', version='test', configured=True, auth=dict(mode='password'),
                            llm_defaults=dict(base_url='', model='', has_key=False, presets=[])),
        '/api/schedules/unread': 0,
        '/api/settings/providers': dict(default_id='a', presets=[], providers=[
            provider('a', 'My Gateway', CURRENT), provider('b', 'Work', 'shared/model')]),
        '/api/settings/providers/a/models': [CURRENT, 'shared/model', 'vendor/fast', 'vendor/fast'],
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
            assert not await host.get_by_text('My Gateway').count()
            diff = ImageChops.difference(rest, down).convert('L')
            assert sum(diff.histogram()[8:]) > diff.width * diff.height / 3, 'Missing model press fill'
            await cdp.send('Input.dispatchTouchEvent', dict(type='touchEnd', touchPoints=[]))
            await host.evaluate('el => el.inert = false')
        else:
            await trigger.click()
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
        await host.get_by_role('button', name=TARGET).last.wait_for()
        await page.wait_for_timeout(450)
        # Pick first, then type and press Enter, as a person would.
        await host.get_by_role('textbox', name='Message Unum').click()
        await page.wait_for_timeout(250)
        await page.keyboard.type('test')
        await page.keyboard.press('Enter')
        assert await asyncio.wait_for(sent, 3) == dict(mode='pinned', provider='b', model=TARGET)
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
