# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright==1.66.1", "pillow==12.2.0"]
# ///
"""Verify semantic targets AND painted edges in a real, offline Flutter build."""

import re
import sys
import threading
from concurrent.futures import ThreadPoolExecutor
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from io import BytesIO
from pathlib import Path

from PIL import Image
from playwright.sync_api import sync_playwright


class Handler(SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass


def check(page, origin, folder):
    def button(prefix):
        return page.get_by_role('button', name=re.compile('^' + prefix))

    def bounds(node):
        box = node.bounding_box()
        if not box:
            raise AssertionError(f'Missing {node}')
        return tuple(box[k] for k in ('x', 'y', 'width', 'height'))

    def capture(state):
        # Wait for actual paint stability, not just a semantics tree update.
        previous = None
        for _ in range(20):
            image = page.screenshot()
            if image == previous:
                (folder / f'{state}.png').write_bytes(image)
                return Image.open(BytesIO(image)).convert('RGB')
            previous = image
            page.wait_for_timeout(100)
        raise AssertionError(f'{state}: paint did not settle')

    page.goto(origin + '/?scene=settings.policy&lang=ko')
    page.locator('flt-semantics-placeholder').evaluate('node => node.click()')
    button('도구 권한').click()
    group = button('대화 [0-9]')
    button('실행 환경 [0-9]').wait_for()
    width, height = page.viewport_size["width"], page.viewport_size["height"]
    page.mouse.move(width * .65, height * .7)
    for _ in range(8):
        if group.count() and 90 <= bounds(group)[1] <= height - 300:
            break
        page.mouse.wheel(0, height // 3)
        page.wait_for_timeout(350)
    group.click()
    row = button('그룹 기본값')
    row.wait_for()
    page.mouse.move(1, 1)
    page.keyboard.press("Shift+Tab")  # Leave the disclosure header before probing its neighbor.
    rest = capture('expanded')
    x, y, w, h = bounds(group)
    target = bounds(row)
    row.hover()
    hover = capture('hover')
    if target != bounds(row) or target[:3] != (x, y + h, w) or target[3] < 48:
        raise AssertionError(f'Expanded target {target} does not fill parent {(x,y,w,h)}')
    # Exercise the gutter itself. Text and arrow must not be part of these probes.
    left, right = round(x + 3), round(x + w - 3)
    mid = round(target[1] + target[3] / 2)
    page.mouse.move(left, mid)
    page.mouse.down()
    pressed = capture('pressed')
    if bounds(row) != target:
        raise AssertionError('Pressed row moved')
    for state, before, after in [('hover', rest, hover), ('pressed', hover, pressed)]:
        for px in (left, right):
            for py in (round(target[1]+4), mid, round(target[1]+target[3]-4)):
                if before.getpixel((px, py)) == after.getpixel((px, py)):
                    raise AssertionError(f'{state}: missing edge feedback at {(px,py)}')
            for py in (round(y+h-5), round(target[1]+target[3]+5)):
                if before.getpixel((px, py)) != after.getpixel((px, py)):
                    raise AssertionError(f'{state}: feedback escaped at {(px,py)}')
    print(folder.name, 'OK', target, flush=True)


def check_sizes(origin, output, sizes):
    # Playwright's sync objects must never cross thread boundaries.
    with sync_playwright() as pw:
        browser = pw.chromium.launch()
        for width, height in sizes:
            for theme in ['dark', 'light']:
                folder = output / f'{width}-{theme}'
                folder.mkdir(parents=True, exist_ok=True)
                page = browser.new_page(viewport=dict(width=width, height=height), color_scheme=theme,
                                        service_workers='block')
                errors = []
                page.on('pageerror', lambda error: errors.append(str(error)))
                page.on('response', lambda r: errors.append(f'{r.status} {r.url}') if r.status >= 400 else None)
                page.route('**/*', lambda route: route.continue_() if route.request.url.startswith(origin + '/') else route.abort())
                page.set_default_timeout(10000)
                try:
                    check(page, origin, folder)
                    if errors:
                        raise AssertionError(errors)
                except Exception:
                    page.screenshot(path=folder / 'failure.png')
                    raise
                finally:
                    page.close()
        browser.close()


def main(web, output, parallel=False):
    if not (web / 'main.dart.js').is_file():
        raise SystemExit('Build test/capture_scene.dart first')
    handler = partial(Handler, directory=str(web))
    with ThreadingHTTPServer(('127.0.0.1', 0), handler) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        origin = f'http://127.0.0.1:{server.server_port}'
        sizes = [(1280, 800), (390, 844)]
        try:
            if parallel:
                with ThreadPoolExecutor(max_workers=2) as pool:
                    desktop = pool.submit(check_sizes, origin, output, sizes[:1])
                    check_sizes(origin, output, sizes[1:])
                    desktop.result()
            else:
                check_sizes(origin, output, sizes)
        finally:
            server.shutdown()


if __name__ == '__main__':
    main(Path(sys.argv[1]), Path(sys.argv[2]), '--parallel' in sys.argv[3:])
