# /// script
# requires-python = ">=3.11"
# dependencies = ["httpx", "playwright", "pillow", "websockets"]
# ///
"""Check new turns and exact reading position across navigation."""
import asyncio
import json
import re
import websockets
from io import BytesIO
from pathlib import Path
import sys

import httpx
from PIL import Image
from playwright.async_api import async_playwright

from mock_fixture import require_mock_url

BASE, CODE, DEST = sys.argv[1:4]
OUT = Path(DEST)


async def page_turns(browser, token, device, width, height):
    page = await browser.new_page(viewport={'width': width, 'height': height}, color_scheme='light')
    page.set_default_timeout(12000)
    await page.add_init_script(f"localStorage.setItem('flutter.core.url', JSON.stringify('{BASE}'));"
                               f"localStorage.setItem('flutter.core.token', JSON.stringify('{token}'));")
    host = page.locator('flt-semantics-host')
    clip = dict(x=300 if width > 600 else 12, y=80, width=width-(330 if width > 600 else 24), height=350)

    async def capture(label):
        await page.mouse.move(5, 5)
        await page.wait_for_timeout(700)
        await page.screenshot(path=OUT / f'{device}-turn-{label}.png')
        return await page.screenshot(clip=clip)

    def prompt_top(frame):
        # Flutter semantics can report offscreen coordinates. Use the first
        # painted row of dark text on the right, below the floating header.
        image = Image.open(BytesIO(frame)).convert('L')
        area = image.crop((image.width // 2, 0, image.width - 10, image.height))
        bounds = area.point(lambda x: 255 if x < 180 else 0).getbbox()
        assert bounds and bounds[1] < 70, (device, 'prompt not at top', bounds)
        return bounds[1]

    async def send(label):
        await host.get_by_role('textbox', name='Message Unum').click()
        await page.wait_for_timeout(200)
        # Avoid intermediate @ suggestions stealing the submit action.
        await page.keyboard.insert_text(f'{label} @say Reply-{label}')
        await host.get_by_role('button', name='Send', exact=True).click()
        await host.get_by_text('Reply-' + label, exact=True).or_(host.get_by_label('Reply-' + label, exact=True)).first.wait_for()

    try:
        await page.goto(BASE)
        await page.locator('flt-semantics-placeholder').evaluate('el => el.click()')
        await send('First')
        top = prompt_top(await capture('first'))
        await send('Second')
        latest = await capture('second')
        assert abs(prompt_top(latest) - top) <= 1
        cid = page.url
        assert '/c/' in cid
        for state in ['latest', 'reading']:
            if state == 'reading':
                await page.mouse.move(width * .6, 330)
                await page.mouse.wheel(0, -170)
                await host.get_by_role('button', name='Scroll to latest').wait_for()
                reading = await capture('reading')
                assert reading != latest
            if device == 'mobile':
                await host.get_by_role('button', name='Open navigation').click()
            await host.get_by_role('button', name='New chat', exact=True).click()
            await page.wait_for_url(BASE + '/')
            await page.go_back()
            await page.wait_for_url(cid)
            await host.get_by_role('button', name='Regenerate answer').last.wait_for()
            restored = await capture('returned-' + state)
            assert restored == (latest if state == 'latest' else reading), (device, state, 'page moved')
            print('ok:', device, state, 'page turn restored', flush=True)
        await send('Third')
        assert abs(prompt_top(await capture('third')) - top) <= 1
        print('ok:', device, 'three prompts aligned at', top + clip['y'], flush=True)
        assert not await host.get_by_role('button', name='Scroll to latest').count()
    except Exception:
        print((await host.aria_snapshot())[-1000:], flush=True)
        raise
    finally:
        await page.close()


async def complex_sessions(browser, token, device, width, height):
    async def write(cid, prompts):
        async with websockets.connect(BASE.replace('http', 'ws', 1) + '/ws?token=' + token, max_size=None) as ws:
            await ws.send(json.dumps({'type': 'open', 'id': cid}))
            assert json.loads(await ws.recv())['type'] == 'opened'
            for prompt in prompts:
                await ws.send(json.dumps({'type': 'user_message', 'text': prompt}))
                while True:
                    event = json.loads(await asyncio.wait_for(ws.recv(), 10))
                    assert event['type'] != 'error', event
                    if event['type'] == 'created':
                        cid = event['conversation']['id']
                    if event['type'] == 'turn_done':
                        break
        return cid

    async def seed(tag, n):
        title = f'{device} {tag} @say Start'
        prompts = [title] + [f'{tag} note {i} @say Details {i}' for i in range(26)]
        prompts.append(f'{tag} report @call time_now {{}} @document {n}')
        return await write(None, prompts), title

    a, b = await asyncio.gather(seed('Alpha', 7), seed('Beta', 5))
    page = await browser.new_page(viewport={'width': width, 'height': height}, color_scheme='dark')
    page.set_default_timeout(14000)
    await page.add_init_script(f"localStorage.setItem('flutter.core.url', JSON.stringify('{BASE}'));"
                               f"localStorage.setItem('flutter.core.token', JSON.stringify('{token}'));")
    host = page.locator('flt-semantics-host')
    clip = dict(x=300 if width > 600 else 12, y=100, width=width-(380 if width > 600 else 84), height=320)

    async def switch(chat):
        if device == 'mobile':
            await host.get_by_role('button', name='Open navigation').click()
        await host.get_by_role('button', name=re.compile('^' + re.escape(chat[1]))).click()
        await page.wait_for_url(BASE + '/c/' + chat[0])
        await page.wait_for_timeout(650)

    async def capture(name, dy=0):
        if dy:
            await page.mouse.move(width * .55, 330)
            await page.mouse.wheel(0, dy)
            await host.get_by_role('button', name='Scroll to latest').wait_for()
        await page.mouse.move(5, 5)
        await page.wait_for_timeout(600)
        await page.screenshot(path=OUT / f'{device}-complex-{name}.png')
        return await page.screenshot(clip=clip)

    try:
        await page.goto(BASE + '/c/' + a[0])
        await page.locator('flt-semantics-placeholder').evaluate('el => el.click()')
        await host.get_by_text('END-DOCUMENT', exact=False).or_(host.get_by_label('END-DOCUMENT', exact=False)).first.wait_for()
        await page.wait_for_timeout(600)
        first = await capture('alpha', -1150)
        await switch(b)
        second = await capture('beta', -640)
        assert first != second
        for i in range(2):
            await switch(a)
            assert await capture('alpha-return') == first, (device, 'Alpha moved', i)
            await switch(b)
            assert await capture('beta-return') == second, (device, 'Beta moved', i)
        print('ok:', device, 'two complex round trips', flush=True)
        await write(a[0], ['Background @say Update complete'])
        await switch(a)
        assert await capture('updated') == first, (device, 'background update moved reading position')
        print('ok:', device, 'background update preserved paragraph', flush=True)
        # Push the report completely out of the 50-row socket window.
        await switch(b)
        await write(a[0], [f'Update {i} @say Status {i}' for i in range(26)])
        await switch(a)
        assert await capture('displaced') == first, (device, 'report fell out of the window')
        await switch(b)
        await switch(a)
        assert await capture('repaged') == first, (device, 'previously paged report moved')
        print('ok:', device, 'restored outside the latest page twice', flush=True)
        await host.get_by_role('textbox', name='Message Unum').click()
        await page.wait_for_timeout(200)
        await page.keyboard.insert_text('Continue @say Back-at-top')
        await host.get_by_role('button', name='Send', exact=True).click()
        await host.get_by_text('Back-at-top', exact=True).or_(host.get_by_label('Back-at-top', exact=True)).first.wait_for()
        sent = await capture('sent')
        await switch(b)
        await switch(a)
        assert await capture('sent-return') == sent, (device, 'latest moved')
        print('ok:', device, 'new turn after complex reentry', flush=True)
    except Exception:
        print((await host.aria_snapshot())[:550], flush=True)
        raise
    finally:
        await page.close()


async def main():
    url = httpx.get(BASE + '/api/status').json()['llm_defaults']['base_url']
    require_mock_url(url)
    token = httpx.post(BASE + '/api/setup', json={'email': 'admin@localhost.invalid', 'setup_code': CODE, 'password': '00000000',
        'device_name': 'history-test', 'use_server_key': True, 'provider': {'name': 'Server',
        'preset': 'bifrost', 'base_url': url, 'model': 'mock-model'}}).raise_for_status().json()['token']
    async with async_playwright() as p:
        browser = await p.chromium.launch()
        try:
            await asyncio.gather(page_turns(browser, token, 'desktop', 1280, 800),
                                 page_turns(browser, token, 'mobile', 390, 844))
            await asyncio.gather(complex_sessions(browser, token, 'desktop', 1280, 800),
                                 complex_sessions(browser, token, 'mobile', 390, 844))
        finally:
            await browser.close()


asyncio.run(main())
