# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright"]
# ///
"""Capture real Flutter screens with demo data. See scripts/ui/README.md."""
import argparse
import asyncio
from html import escape
import json
import os
from pathlib import Path
import subprocess
import tempfile
from urllib.parse import urlsplit, parse_qs

from playwright.async_api import async_playwright


MATRIX = [(w, h, scheme) for w, h in [(1280, 800), (390, 844)] for scheme in ['light', 'dark']]


def manifest():
    # Use the actual registry, including categories generated from the router.
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / 'ids.json'
        subprocess.run(['flutter', 'test', '--no-pub', '--reporter', 'expanded',
                        'test/demo_test.dart', '--plain-name', 'demo scenario manifest'],
                       check=True, env={**os.environ, 'UNUM_DEMO_MANIFEST': str(path)},
                       cwd=Path(__file__).resolve().parents[2] / 'app')
        return json.loads(path.read_text())


def gallery(out, base, ids, matrix):
    html = ['''<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width">
<title>Unum · UI demo</title><style>
:root{color-scheme:light dark;font:15px system-ui}body{max-width:1600px;margin:auto;padding:1rem}
header{position:sticky;top:0;background:Canvas;padding:1rem 0}input{padding:.5rem;margin-left:1rem}
section{border-top:1px solid #8886;padding:1rem 0}main{display:grid;gap:12px;grid-template-columns:repeat(auto-fit,minmax(250px,1fr))}
a{color:inherit}img{display:block;width:100%;height:360px;object-fit:contain;object-position:top;background:#8881;margin-top:8px}
</style><header><strong>Unum · UI demo</strong><input type=search placeholder="Filter scenarios" aria-label="Filter scenarios"></header>''']
    for scenario in ids:
        label = escape(scenario)
        html.append(f'<section><h3><a href="{escape(base)}/?demo={label}">{label}</a></h3><main>')
        for w, h, scheme in matrix:
            src = f'{label}/{w}-{scheme}.png'
            html.append(f'<a href="{src}">{w} × {h} · {scheme}<img loading="lazy" src="{src}" alt="{label}"></a>')
        html.append('</main></section>')
    html.append('''<script>document.querySelector('input').oninput=e=>document.querySelectorAll('section').forEach(s=>s.hidden=!s.querySelector('h3').textContent.includes(e.target.value.toLowerCase()))</script>''')
    (out / 'index.html').write_text('\n'.join(html), encoding='utf-8')


async def capture(browser, base, out, scenario, size, panels):
    width, height, scheme = size
    page = await browser.new_page(viewport={'width': width, 'height': height}, color_scheme=scheme, locale='en-US')
    page.set_default_timeout(5000)
    errors = []
    page.on('pageerror', lambda e: errors.append(str(e)))
    page.on('console', lambda m: errors.append(m.text) if m.type == 'error' else None)
    page.on('websocket', lambda ws: errors.append(urlsplit(ws.url).path))
    page.on('request', lambda r: errors.append(urlsplit(r.url).path) if urlsplit(r.url).path.startswith('/api/') else None)
    await page.add_init_script("localStorage.setItem('flutter.developer.server', JSON.stringify(location.origin))")
    await page.add_init_script("addEventListener('flutter-first-frame', () => window.flutterReady = true)")
    try:
        await page.goto(f'{base}/?demo={scenario}&capture=1')
        await page.wait_for_function('window.flutterReady === true')
        await page.wait_for_selector('flt-semantics-placeholder', state='attached')
        await page.evaluate("document.querySelector('flt-semantics-placeholder').click()")
        def button(name):
            return page.get_by_role('button', name=name, exact=True).first
        dest = out / scenario
        dest.mkdir(parents=True, exist_ok=True)
        prefix = dest / f'{width}-{scheme}'
        await page.wait_for_timeout(550)  # let route and modal transitions finish
        assert parse_qs(urlsplit(page.url).query).get('demo') == [scenario], page.url
        await page.screenshot(path=f'{prefix}.png')
        # Long press the hidden controller's right-edge hit area after capturing.
        await page.mouse.move(width - 10, height / 2)
        await page.mouse.down()
        await page.wait_for_timeout(600)
        await page.mouse.up()
        await button('Exit demo').wait_for()
        if panels:
            await page.screenshot(path=f'{prefix}-panel.png')
            await button('Controls').click()
            await button('Hide controls for capture').wait_for()
            await page.screenshot(path=f'{prefix}-controls.png')
        assert not errors, errors
    except Exception:
        print(scenario, errors, (await page.locator('body').aria_snapshot())[:1600])
        raise
    finally:
        await page.close()


async def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('base')
    parser.add_argument('out', type=Path)
    parser.add_argument('ids', nargs='*')
    parser.add_argument('--all', action='store_true')
    parser.add_argument('--panels', action='store_true')
    parser.add_argument('--quick', action='store_true', help='desktop light only')
    args = parser.parse_args()
    base = args.base.rstrip('/')
    parsed = urlsplit(base)
    if parsed.scheme not in ('http', 'https') or parsed.username or parsed.password or parsed.path or parsed.query or parsed.fragment:
        parser.error('Provide a bare preview origin, without credentials or query parameters')
    available = manifest()
    ids = available if args.all else args.ids or ['chat.approval', 'env.empty', 'auth.login']
    if set(ids) - set(available):
        parser.error(f'Unknown scenario: {set(ids) - set(available)}')
    matrix = MATRIX[:1] if args.quick else MATRIX
    async with async_playwright() as pw:
        browser = await pw.chromium.launch()
        for i, scenario in enumerate(ids):
            print(f'{i+1}/{len(ids)} {scenario}', flush=True)
            for size in matrix:
                await capture(browser, base, args.out, scenario, size, args.panels)
            gallery(args.out, base, ids[:i+1], matrix)
        await browser.close()


if __name__ == '__main__':
    asyncio.run(main())
