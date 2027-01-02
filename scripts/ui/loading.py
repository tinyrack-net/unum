# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright", "pillow"]
# ///
"""Capture pending Flutter layouts without configuring a server or sending chat.

uv run scripts/ui/loading.py http://localhost:7000 out/loading
"""
import asyncio
import json
from pathlib import Path
import re
import sys
from urllib.parse import urlparse

from playwright.async_api import async_playwright

from account_fixture import account as fixture_account, status as fixture_status

BASE = sys.argv[1].rstrip('/')
OUT = Path(sys.argv[2])
OUT.mkdir(exist_ok=True, parents=True)
STATUS = fixture_status()
PAGES = ['boot', 'boot-settings', 'chat', 'project', 'picker', 'skills', 'files', 'mcp', 'environments', 'model', 'notes',
         'scheduled-tasks', 'policy', 'vault', 'agents', 'capsules', 'account', 'skills/example']


async def capture(browser, name, size, theme):
    page = await browser.new_page(viewport=dict(width=size[0], height=size[1]), color_scheme=theme)
    errors = []
    page.on('pageerror', lambda e: errors.append(str(e)))
    await page.add_init_script('''
        localStorage.setItem('flutter.core.url', JSON.stringify(location.origin));
        localStorage.setItem('flutter.core.token', JSON.stringify('fixture'));
    ''')
    # Keep all fixture traffic in the browser. No connection to a real model.
    def socket(ws):
        def receive(message):
            request = json.loads(message)
            if request.get('type') == 'open' and screen == 'chat':
                pending.set()
        ws.on_message(receive)

    await page.route_web_socket(re.compile(r'/ws(?:\?|$)'), socket)
    gate = asyncio.Event()
    pending = asyncio.Event()

    async def handle(route):
        path = urlparse(route.request.url).path
        if screen.startswith('boot') and path == '/api/status':
            pass
        elif path == '/api/status':
            return await route.fulfill(json=STATUS)
        elif path == '/api/me':
            return await route.fulfill(json=fixture_account())
        elif path == '/api/conversations/page' and screen == 'chat':
            return await route.fulfill(json={'items':[dict(id='example', title='Example chat', created_at=0, updated_at=0)]})
        elif path in ['/api/projects', '/api/conversations/page']:
            return await route.fulfill(json={'items':[]})
        elif path == '/api/conversations':
            return await route.fulfill(json=[])
        elif path == '/api/schedules/unread':
            return await route.fulfill(json=0)
        pending.set()
        await gate.wait()
        await route.abort()

    await page.route('**/api/**', handle)
    try:
        for screen in PAGES:
            gate, pending = asyncio.Event(), asyncio.Event()
            url = {'boot': '/', 'boot-settings': '/settings/skills', 'chat': '/c/example',
                   'project': '/', 'picker': '/', 'capsules': '/capsules'}.get(screen, '/settings/' + screen)
            await page.goto(BASE + url)
            await page.locator('flt-semantics-placeholder').evaluate('el => el.click()', timeout=10000)
            host = page.locator('flt-semantics-host')
            if screen == 'project':
                if name == 'mobile':
                    await host.get_by_role('button', name='Open navigation').click(timeout=5000)
                await host.get_by_role('button', name='Add project').click(timeout=5000)
            await asyncio.wait_for(pending.wait(), 5)
            await host.get_by_text('Loading page', exact=True).first.wait_for(state='attached', timeout=5000)
            if screen == 'chat':
                await host.get_by_role('banner', name='Example chat', exact=True).wait_for(state='attached', timeout=5000)
            await page.evaluate('document.fonts.ready')
            await page.wait_for_timeout(300)  # finish the route transition
            output = OUT / f"{screen.replace('/', '-')}-{name}-{theme}.png"
            await page.screenshot(path=output)
            print('captured', output.name, flush=True)
            gate.set()
            if errors:
                raise AssertionError(errors)
    except Exception:
        print('failed', screen, name, theme, errors, await page.locator('flt-semantics-host').aria_snapshot())
        raise
    finally:
        gate.set()
        await page.close()


async def main():
    async with async_playwright() as p:
        browser = await p.chromium.launch()
        await asyncio.gather(*(capture(browser, name, size, theme)
                               for name, size in [('desktop', (1280, 800)), ('mobile', (390, 844))]
                               for theme in ['light', 'dark']))
        await browser.close()


asyncio.run(main())
