# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright==1.66.1", "pillow==12.2.0"]
# ///
"""Verify semantic targets AND painted edges in a real, offline Flutter build."""

import re
from math import ceil, floor
import sys
import threading
from concurrent.futures import ThreadPoolExecutor
from functools import partial
from http.server import SimpleHTTPRequestHandler
from io import BytesIO
from pathlib import Path

from PIL import Image, ImageChops
from playwright.sync_api import sync_playwright

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from loopback_http import ThreadingHTTPServer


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

    # The narrow Japanese editor used to put the save command on a second line.
    if page.viewport_size['width'] == 390:
        page.set_viewport_size(dict(width=320, height=700))
        page.goto(origin + '/?scene=model.edit&lang=ja')
        page.locator('flt-semantics-placeholder').evaluate('node => node.click()')
        back = button('戻る')
        banner = page.get_by_role('banner', name='Unum Demo', exact=True)
        action = button('(変更を)?保存')
        banner.wait_for()
        back.wait_for()
        action.wait_for()
        image = capture('editor-header-ja')
        bx, by, bw, bh = bounds(back)
        ax, ay, aw, ah = bounds(action)
        if by + bh/2 != ay + ah/2 or min(ah, bh) < 48 or not (0 <= bx < bx+bw < ax < ax+aw <= 320):
            raise AssertionError(f'Wrapped or overlapping controls: {bounds(back)}, {bounds(action)}')
        # The banner spans the page, so measure the painted title between controls.
        slot = image.crop((round(bx+bw), 0, round(ax), round(by+bh+8)))
        dark = page.evaluate("matchMedia('(prefers-color-scheme: dark)').matches")
        ink = slot.point(lambda v: 255 if (v > 165 if dark else v < 100) else 0).getbbox()
        if not ink or not (7 <= ink[0] <= 12 and ink[2] < slot.width and
                           by <= ink[1] < ink[3] <= by+bh and 8 <= ink[3]-ink[1] <= 28 and
                           abs((ink[1]+ink[3])/2 - (by+bh/2)) <= 4):
            raise AssertionError(f'Missing, wrapped or overlapping editor title: {ink}')
        page.set_viewport_size(dict(width=390, height=844))

    # Compare actual paint, not textbox semantics: the native editable target
    # extends beyond the painted row. The two selects must tile the same rails.
    page.goto(origin + '/?scene=model.edit&lang=ko')
    page.locator('flt-semantics-placeholder').evaluate('node => node.click()')
    url = page.get_by_role('textbox', name='API 기본 URL')
    url.wait_for()
    page.mouse.move(1, 1)
    idle = capture('provider-rest')
    url.hover()
    url_hover = capture('provider-url')
    url_paint = ImageChops.difference(idle, url_hover).getbbox()
    if not url_paint:
        raise AssertionError('URL input has no hover feedback')
    left, top, right, bottom = url_paint
    # The demo has single-line labels at both widths. Check painted height:
    # the browser's editable semantics extend outside the visual bounds.
    # Rows can start on half pixels. Rasterize the logical
    # rectangle outwards, while checking the exact logical target height.
    # One reserved feedback line: 12 label + 17/19 control + 18 support,
    # plus 16 vertical padding and two 4px gaps. Both fields use this rail.
    field_height = 73 if page.viewport_size['width'] == 390 else 71
    url_y = bounds(url)[1]
    if (top, bottom) != (floor(url_y), ceil(url_y + field_height)):
        raise AssertionError(f'URL row should be {field_height}px, got {url_paint}')
    next_y = url_y + field_height + 1
    heading = page.get_by_role('heading', name='인증', exact=True)
    heading_y = bounds(heading)[1]
    if '비워 두면 기존 키를 유지합니다.' not in page.locator('body').aria_snapshot():
        raise AssertionError('Credential preservation notice missing')
    if not page.get_by_role('heading', name='고급 설정', exact=True).count():
        raise AssertionError('Advanced settings must be a section, not a button')
    # The desktop pane starts after the 256px sidebar and 1px divider.
    # Its centered 768px column has half-pixel edges at 1280px.
    width = page.viewport_size['width']
    rail_x = 16 if width == 390 else (width + 257 - 768) / 2
    rail_w = width - 32 if width == 390 else 768
    # Sample only whole pixels inside the straight section between end caps.
    inner_left, inner_right = ceil(rail_x + 16), floor(rail_x + rail_w - 16)
    for name, prefix in [('protocol', 'API 프로토콜'), ('auth', '인증 방식')]:
        field = button(prefix)
        if field.count() != 1:
            raise AssertionError(f'{name}: expected a single labelled trigger spanning the field')
        x, y, w, h = bounds(field)
        if name == 'auth':
            if not next_y <= heading_y < y:
                raise AssertionError('Authentication needs a separate group')
            next_y = heading_y + bounds(heading)[3]
            if not next_y <= y <= next_y + 24:
                raise AssertionError('Authentication row separated from its heading')
        if ((x, w, h) != (rail_x, rail_w, 48) or (floor(x), ceil(x+w)) != (left, right)
                or (name == 'protocol' and y != next_y)):
            raise AssertionError(f'{name}: {bounds(field)} does not tile the URL rails {url_paint}')
        next_y = y+h+1
        bottom = ceil(y+h)
        expected = (left, floor(y), right, bottom)
        for part, dx, dy in [('label', 24, 10), ('gap', w/2, h/2), ('value', w-56, h-10)]:
            page.mouse.move(left + dx, y + dy)
            painted = capture(f'provider-{name}-{part}')
            diff = ImageChops.difference(idle, painted)
            # Like the key below, measure straight edges independently. A
            # rounded end cap can touch the next raster line at its tangent.
            top = floor(y)
            middle = floor(y+h/2)
            vertical = diff.crop((inner_left, 0, inner_right, idle.height)).getbbox()
            horizontal = diff.crop((0, middle, idle.width, middle+1)).getbbox()
            if vertical != (0, top, inner_right-inner_left, bottom) or horizontal != (left, 0, right, 1):
                raise AssertionError(f'{name} {part}: {vertical}, {horizontal} != {expected}')
            # No paint may cross the straight divider or enter a neighbor.
            if name == 'protocol' and diff.crop((0, 0, idle.width, top)).getbbox():
                raise AssertionError(f'{name}: leaked into URL')
            if name == 'auth' and diff.crop((0, bottom, idle.width, idle.height)).getbbox():
                raise AssertionError(f'{name}: leaked into key')
            for px in (left+1, right-2):
                # Sample the square edge at the divider and the middle.
                edge = floor(y)+2 if name == 'protocol' else bottom-3
                for py in (edge, round(y+h/2)):
                    if painted.getpixel((px, py)) != url_hover.getpixel((px, url_paint[3]-12)):
                        raise AssertionError(f'{name} {part}: mismatched corner at {px}, {py}')
        print(folder.name, name, 'OK', expected, flush=True)
    key = page.get_by_role('textbox', name=re.compile('^API 키'))
    key.hover()
    diff = ImageChops.difference(idle, capture('provider-key'))
    # Exclude the two rounded end caps from the vertical sample. Verify the
    # full horizontal span separately along the straight center line.
    key_paint = diff.crop((inner_left, 0, inner_right, idle.height)).getbbox()
    center = floor(next_y + field_height/2)
    span = diff.crop((0, center, idle.width, center+1)).getbbox()
    if key_paint != (0, floor(next_y), inner_right-inner_left, ceil(next_y+field_height)) or span != (left,0,right,1):
        raise AssertionError(f'Key must keep guidance outside its {field_height}px target: {key_paint}')
    print(folder.name, 'URL and key', url_paint, key_paint, flush=True)
    protocol = button('API 프로토콜')
    x, y, _, _ = bounds(protocol)
    page.mouse.click(x + 4, y + 10)
    page.get_by_text('Anthropic Messages', exact=True).last.wait_for()
    page.goto('about:blank')
    page.goto(origin + '/?scene=settings.policy&lang=ko')
    page.locator('flt-semantics-placeholder').evaluate('node => node.click()')
    button('도구 권한').click()
    # Groups following the default have no summary. Expandable buttons are
    # groups, unlike the settings sidebar entries with the same names.
    group = page.get_by_role('button', name='대화', exact=True, expanded=False)
    page.get_by_role('button', name='실행 환경', exact=True, expanded=False).wait_for()
    width, height = page.viewport_size["width"], page.viewport_size["height"]
    page.mouse.move(width * .65, height * .7)
    for _ in range(8):
        if group.count() and 90 <= bounds(group)[1] <= height - 300:
            break
        page.mouse.wheel(0, height // 3)
        page.wait_for_timeout(350)
    group.click()
    group = page.get_by_role('button', name='대화', exact=True, expanded=True)
    row = button('기본 권한').last  # The expanded group follows the page default.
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
                page = browser.new_page(viewport=dict(width=width, height=height), color_scheme=theme, has_touch=width == 390,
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
