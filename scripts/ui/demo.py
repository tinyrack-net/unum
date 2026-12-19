# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright"]
# ///
"""Smoke-test the in-app demo without a server address, developer flag or demo link."""
import asyncio
from pathlib import Path
import sys
from urllib.parse import urlsplit

from playwright.async_api import async_playwright


async def check(browser, base, out, width, height, scheme):
    page = await browser.new_page(viewport={'width': width, 'height': height}, color_scheme=scheme,
                                  locale='en-US', has_touch=width < 600)
    page.set_default_timeout(5000)
    errors = []
    page.on('pageerror', lambda e: errors.append(str(e)))
    page.on('console', lambda m: errors.append(m.text) if m.type == 'error' else None)

    def button(name):
        return page.get_by_role('button', name=name, exact=True).first

    async def shot(name):
        await page.wait_for_timeout(300)  # route and tab animations
        await page.screenshot(path=out / f'{width}-{scheme}-{name}.png')

    try:
        await page.add_init_script("addEventListener('flutter-first-frame', () => window.flutterReady = true)")
        await page.goto(base)
        await page.wait_for_function('window.flutterReady === true')
        await page.wait_for_selector('flt-semantics-placeholder', state='attached')
        await page.evaluate("document.querySelector('flt-semantics-placeholder').click()")
        start = button('Try UI demo without a server')
        await start.wait_for()
        await shot('entry')
        page.on('websocket', lambda ws: errors.append(urlsplit(ws.url).path))
        page.on('request', lambda r: errors.append(urlsplit(r.url).path)
                if urlsplit(r.url).path.startswith('/api/') else None)
        await start.click()
        await button('Exit demo').wait_for()
        await shot('picker')
        await page.get_by_text('Envs', exact=True).first.click()
        await shot('env')
        await button('Environments · Empty').click()
        await button('UI demo mode').click()
        await button('Controls').click()
        await shot('controls')
        await button('Back to scenarios').click()
        await button('Saved').click()
        await shot('saved')
        await button('Exit demo').click()
        await start.wait_for()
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
