# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright"]
# ///
"""Capture demo fixtures without signing in. uv run scripts/ui/demo.py URL out/ [scenario ...]"""
import asyncio
from pathlib import Path
import sys
from urllib.parse import urlsplit

from playwright.async_api import async_playwright


async def capture(browser, base, out, scenario, size, scheme):
    width, height = size
    page = await browser.new_page(viewport={'width': width, 'height': height}, color_scheme=scheme, locale='en-US')
    errors = []
    page.on('pageerror', lambda e: errors.append(str(e)))
    page.on('console', lambda m: errors.append(m.text) if m.type == 'error' else None)
    page.on('websocket', lambda ws: errors.append(urlsplit(ws.url).path))
    page.on('request', lambda r: errors.append(urlsplit(r.url).path) if urlsplit(r.url).path.startswith('/api/') else None)
    await page.add_init_script("localStorage.setItem('flutter.developer.server', JSON.stringify(location.origin))")
    await page.add_init_script("addEventListener('flutter-first-frame', () => window.flutterReady = true)")
    await page.goto(f'{base}/?demo={scenario}')
    await page.wait_for_function('window.flutterReady === true', timeout=6000)
    assert not errors, ('before semantics', errors)
    await page.wait_for_selector('flt-semantics-placeholder', state='attached')
    await page.evaluate("document.querySelector('flt-semantics-placeholder').click()")
    button = page.get_by_role('button', name='UI demo mode')
    try:
        await button.wait_for(timeout=5000)
        await page.wait_for_timeout(400)
        dest = out / scenario
        dest.mkdir(parents=True, exist_ok=True)
        prefix = dest / f'{width}-{scheme}'
        await page.screenshot(path=f'{prefix}.png')
        assert not errors, ('on load', errors)
        await button.click(timeout=2500)
        await page.get_by_text('Exit demo', exact=True).first.wait_for(timeout=2500)
        await page.screenshot(path=f'{prefix}-panel.png')
        assert not errors, errors
    except Exception:
        print(scenario, errors, (await page.locator('body').aria_snapshot())[:1600])
        raise
    finally:
        await page.close()


async def main():
    base, out, *ids = sys.argv[1:]
    async with async_playwright() as pw:
        browser = await pw.chromium.launch()
        for scenario in ids or ['chat.approval', 'env.empty', 'auth.login']:
            # One foreground page at a time: Flutter traverses focus on tab changes.
            for size in [(1280, 800), (390, 844)]:
                for scheme in ['light', 'dark']:
                    await capture(browser, base.rstrip('/'), Path(out), scenario, size, scheme)
        await browser.close()


if __name__ == '__main__':
    asyncio.run(main())
