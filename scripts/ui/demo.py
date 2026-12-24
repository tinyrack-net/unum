# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright"]
# ///
"""Smoke-test the in-app demo from a signed-in developer session with mocked HTTP."""
from account_fixture import account as fixture_account
import asyncio
import re
from pathlib import Path
import sys
from urllib.parse import urlsplit

from playwright.async_api import async_playwright


async def check(browser, base, out, width, height, scheme):
    page = await browser.new_page(viewport={'width': width, 'height': height}, color_scheme=scheme,
                                  locale='en-US', has_touch=width < 600)
    page.set_default_timeout(5000)
    errors = []
    page.on('pageerror', lambda e: errors.append(e.stack or str(e)))
    page.on('console', lambda m: errors.append(m.text) if m.type == 'error' else None)

    def button(name):
        return page.get_by_role('button', name=name, exact=True).first

    async def shot(name):
        await page.wait_for_timeout(300)  # route and tab animations
        await page.screenshot(path=out / f'{width}-{scheme}-{name}.png')

    try:
        await page.add_init_script("addEventListener('flutter-first-frame', () => window.flutterReady = true)")
        active = False
        responses = {
            '/api/me': fixture_account(), '/api/status': dict(name='Unum', version='test', configured=True, auth=dict(mode='password'),
                                llm_defaults=dict(base_url='', model='', has_key=False, presets=[])),
            '/api/schedules/unread': 0,
            '/api/settings/features': {},
            '/api/settings/providers': {'providers': [], 'presets': []},
            '/api/diagnostics/prompt': {'text': 'test'},
        }

        async def handle(route):
            path = urlsplit(route.request.url).path
            if active:
                errors.append(path)
            await route.fulfill(json=responses.get(path, []))

        def socket(ws):
            if active:
                errors.append('websocket')

        await page.route('**/api/**', handle)
        await page.route_web_socket(re.compile(r'.*'), socket)
        await page.add_init_script('''
            localStorage.setItem('flutter.core.url', JSON.stringify(location.origin));
            localStorage.setItem('flutter.core.token', JSON.stringify('fixture'));
            localStorage.setItem('flutter.developer.server', JSON.stringify(location.origin));
        ''')
        await page.goto(base + '/settings/developer?demo=chat.approval')
        await page.wait_for_function('window.flutterReady === true')
        await page.locator('flt-semantics-placeholder').evaluate('el => el.click()')
        start = page.get_by_role('switch', name='UI demo mode', exact=True).first
        await start.wait_for()
        await shot('entry')
        assert await start.get_attribute('aria-checked') == 'false'
        active = True
        await start.click()
        launcher = button('UI demo mode')
        await launcher.wait_for()
        await shot('launcher')
        assert not await button('Exit demo').count()
        box = await launcher.bounding_box()
        x, y = box['x'] + box['width']/2, box['y'] + box['height']/2
        await page.mouse.move(x, y)
        await page.mouse.down()
        await page.mouse.move(x - 180, y - 115, steps=14)
        await page.mouse.up()
        await shot('moved')
        moved = await launcher.bounding_box()
        assert moved['x'] < box['x'] - 120 and moved['y'] < box['y'] - 65, (box, moved)
        await launcher.click()
        await button('Exit demo').wait_for()
        await shot('picker')
        await page.get_by_text('Envs', exact=True).first.click()
        await shot('env')
        await button('Environments · Empty').click()
        await launcher.wait_for()
        assert abs((await launcher.bounding_box())['x'] - moved['x']) < 2
        await launcher.click()
        await button('Controls').click()
        await shot('controls')
        await button('Back to scenarios').click()
        await button('Saved').click()
        await shot('saved')
        active = False
        await button('Exit demo').click()
        await launcher.wait_for(state='detached')
        await button('Exit demo').wait_for(state='detached')
        assert not errors, errors
    except Exception:
        print(errors, (await page.locator('body').aria_snapshot())[:2000])
        raise
    finally:
        await page.close()


async def main():
    base, directory = sys.argv[1:]
    out = Path(directory)
    out.mkdir(parents=True, exist_ok=True)
    async with async_playwright() as pw:
        browser = await pw.chromium.launch()
        for width, height in [(390, 844), (1280, 800)]:
            for scheme in ['light', 'dark']:
                await check(browser, base, out, width, height, scheme)
                print(width, scheme, 'OK', flush=True)
        await browser.close()


if __name__ == '__main__':
    asyncio.run(main())
