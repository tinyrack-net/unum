# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright==1.66.1", "pillow==12.2.0"]
# ///
"""Chromium regression checks for the offline test/capture_scene.dart build."""

import re
import sys
import threading
from functools import partial
from http.server import SimpleHTTPRequestHandler
from io import BytesIO
from pathlib import Path
from typing import NamedTuple

from PIL import Image, ImageChops
from playwright.sync_api import sync_playwright

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from loopback_http import ThreadingHTTPServer


class Handler(SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass


class Box(NamedTuple):
    x: float
    y: float
    w: float
    h: float

    @property
    def right(self):
        return self.x + self.w

    @property
    def center(self):
        return self.y + self.h / 2


def box(node):
    rect = node.bounding_box()
    if not rect:
        raise AssertionError(f'Missing {node}')
    return Box(*(round(rect[k], 2) for k in ('x', 'y', 'width', 'height')))


def settled(page, path=None):
    # Allow a blinking caret, but not route transitions or scrolling.
    previous = None
    for _ in range(24):
        png = page.screenshot()
        image = Image.open(BytesIO(png)).convert('L')
        if previous is not None:
            delta = ImageChops.difference(previous, image).getbbox()
            if not delta or delta[2] - delta[0] <= 3:
                if path:
                    path.write_bytes(png)
                return image
        previous = image
        page.wait_for_timeout(90)
    raise AssertionError('Paint did not settle')


def check(page, origin, folder, scene):
    width = page.viewport_size['width']
    mobile = width == 390
    size = 48 if mobile else 40
    center = 8 + size / 2
    dialog = scene == 'model.edit' and not mobile
    failures = []

    def expect(ok, detail):
        if not ok and detail not in failures:
            failures.append(detail)

    def button(name):
        # Desktop navigation can include a second back button in the sidebar.
        return page.get_by_role('button', name=re.compile('^' + name)).last

    def heading(text):
        return page.get_by_role('heading', name=re.compile('^' + text))

    def control(node):
        r = box(node)
        expect(abs(r.center - center) < 1 and min(r.w, r.h) >= size and 0 <= r.x < r.right <= width,
               f'off-row or small {node}: {r}')
        return r

    # This form can fit a full window. Its body must overflow to test scrolling.
    if scene == 'agents.edit':
        page.set_viewport_size(dict(width=width, height=500))
    page.mouse.move(1, 1)
    page.goto(f'{origin}/?scene={scene}&lang=ko')
    page.locator('flt-semantics-placeholder').evaluate('node => node.click()')
    title = nav = marker = None
    actions = []
    if scene.startswith('chat.'):
        title = heading('Release review')
        nav = button('탐색 메뉴 열기' if mobile else '사이드바 전환')
        actions = [button('이 대화')]
        if mobile:
            actions.append(button('검색$'))
        page.get_by_role('textbox', name='Unum에 메시지 보내기').wait_for()
    elif scene == 'settings.search':
        nav = button('뒤로$')
        field = page.get_by_role('textbox', name='설정 검색')
        field.wait_for()
    elif scene == 'model.edit':
        marker = page.get_by_role('textbox', name='연결 이름')
        if dialog:
            title = page.get_by_role('dialog').get_by_text('Unum Demo', exact=True)
        else:
            nav, title, actions = button('뒤로$'), heading('Unum Demo'), [button('저장$')]
    elif scene == 'agents.edit':
        # Flutter merges this title into the route's banner. Measure its ink below.
        marker = page.get_by_role('textbox', name='이름', exact=True)
        nav, actions = button('뒤로$'), [button('저장$')]
    else:
        title = heading({'settings.agents': '에이전트$', 'settings.policy': '권한$',
                         'settings.mcp': 'MCP 서비스$'}[scene])
        if mobile:
            nav = button('설정으로 돌아가기')
        if scene == 'settings.agents':
            actions = [button('새 에이전트')]
        elif scene == 'settings.mcp':
            actions = [button('검색$'), button('보기:'), button('서버 추가')]

    for node in [nav, title, marker, *actions]:
        if node is not None:
            node.wait_for()
    path = None if scene in ('chat.long', 'settings.mcp') else folder / f'{scene}.png'
    image = settled(page, path)

    def row():
        left = control(nav) if nav else None
        right = [control(a) for a in actions]
        if left:
            # The split settings sidebar ends before the main pane. The header
            # belongs to that pane, not to the centered 768px reading column.
            expect(left.x == 8 if mobile else 256 <= left.x <= 300, f'navigation inset {left}')
        if right:
            inset = width - right[-1].right
            expect(inset == 8 if mobile else 0 <= inset <= 24.5, f'action inset {inset:.2f}')
        t = box(title) if title else None
        if t:
            expect(0 < t.h <= 28 and t.w > 0 and 0 <= t.x < t.right <= width and
                   (0 < t.y < 80 if dialog else abs(t.center - center) <= 1), f'title {t}')
            if left:
                expect(abs(t.x - left.right - 8) < 1, f'title gap {t.x - left.right:.2f}')
            if not left and not dialog:
                expect(256 <= t.x <= 300, f'heading tied to body column {t}')
        slots = [r for r in [left, t, *right] if r]
        expect(all(a.right <= b.x + .1 for a, b in zip(slots, slots[1:])), f'overlap {slots}')
        return left, t, right

    before = row()
    left, t, right = before
    print(folder.name, scene, before, flush=True)
    if scene == 'settings.search':
        initial = box(field)
        expect(abs(initial.x - left.right - 8) < 1 and initial.right <= width and initial.y == left.y,
               f'search field {initial}')
        page.keyboard.insert_text('에이전트')
        clear = button('검색어 지우기')
        clear.wait_for()
        settled(page)
        # Flutter also exposes a native input overlay, narrower than the field.
        typed = box(page.get_by_role('textbox').last)
        expect(typed == initial and control(nav) == left and control(clear).right <= initial.right,
               f'typing moved search {initial} -> {typed}')
        clear.click()
        field.wait_for()
        expect(box(field) == initial and control(nav) == left, 'clearing moved search')
    elif scene == 'settings.mcp':
        actions[0].click()
        field = page.get_by_role('textbox', name='서비스 검색')
        field.wait_for()
        settled(page)
        after = [box(n) if n.count() else None for n in [button('취소$'), *actions[1:]]]
        expect(after == right, f'search changed actions {right} -> {after}')
        expect(not nav or (nav.count() and box(nav) == left), 'search replaced navigation')
        r = box(field)
        expect(abs(r.x - t.x) < 1 and r.right <= right[0].x + .1 and r.y == right[0].y,
               f'search field did not replace title in place {r}')
        if after == right:
            button('취소$').click()
            title.wait_for()
            settled(page)
            expect(row() == before, 'closing search moved header')
    elif scene in ('chat.history', 'model.edit', 'agents.edit', 'settings.policy'):
        if scene == 'settings.policy':
            # Open the long detail; the policy overview itself fits on screen.
            button('도구 권한').click()
            # Like agents.edit, an editor's title joins the route's banner.
            title, nav = None, button('뒤로$')
            actions = [button('검색$'), button('보기:'), button('저장$')]
            marker = page.get_by_role('button', name=re.compile('^전체 기본값'))
            marker.wait_for()
            image = settled(page)
            before = row()
            left, t, right = before
        # Compare the actual foreground in the one-line title slot. A faded
        # floating header can retain unchanged bounds in the semantics tree.
        if t:
            crop = (round(t.x), round(t.y), round(t.right), round(t.y + t.h))
        else:
            crop = (round(left.right), 8, round(right[0].x), 8 + size)

        def ink(frame):
            return frame.crop(crop).point(lambda v: 255 if (v > 165 if mobile else v < 100) else 0)

        original = ink(image)
        bounds = original.getbbox()
        expect(bounds and 8 <= bounds[3] - bounds[1] <= 28 and
               abs(crop[1] + (bounds[1] + bounds[3]) / 2 - (t.center if dialog else center)) <= 4,
               f'missing or wrapped painted title {bounds}')
        if not t and bounds:
            expect(7 <= bounds[0] <= 12, f'editor title gap {bounds[0]}')
        y = box(marker).y if marker else None
        page.mouse.move(width * .63, 385)
        page.mouse.wheel(0, 360 if marker else -360)
        if not marker:
            button('최신 메시지로 이동').wait_for()
        frame = settled(page)
        if marker:
            expect(box(marker).y < y - 32, f'body did not scroll from {y}')
        expect(row() == before, 'header moved while scrolling')
        kept = ImageChops.darker(original, ink(frame)).histogram()[255]
        total = original.histogram()[255]
        expect(total > 30 and kept >= .85 * total, f'title disappeared on scroll ({kept}/{total})')
    if mobile and scene == 'chat.long':
        nav.click()
        button('탐색 메뉴 닫기').wait_for()
        drawer = settled(page, folder / 'drawer.png')
        # The empty outer gutter must show the drawer, not the chat canvas.
        background = drawer.getpixel((2, 112))
        expect(background != image.getpixel((2, 112)), 'drawer surface did not open')
        expect(all(drawer.getpixel((2, y)) == background for y in range(80)),
               'session header painted a strip across the drawer')
    if failures:
        raise AssertionError('; '.join(failures))


def main(web, output):
    js = web / 'main.dart.js'
    if not js.is_file() or b'Unknown scene:' not in js.read_bytes():
        raise SystemExit('Build the offline test/capture_scene.dart entry point first')
    failures = []
    handler = partial(Handler, directory=str(web))
    with ThreadingHTTPServer(('127.0.0.1', 0), handler) as server, sync_playwright() as pw:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        origin = f'http://127.0.0.1:{server.server_port}'
        browser = pw.chromium.launch()
        for width, height, theme in [(390, 844, 'dark'), (1280, 800, 'light')]:
            folder = output / f'{width}-{theme}'
            folder.mkdir(parents=True, exist_ok=True)
            page = browser.new_page(viewport=dict(width=width, height=height), color_scheme=theme,
                                    locale='ko-KR', service_workers='block')
            page.set_default_timeout(6000)
            page.route('**/*', lambda r: r.continue_() if r.request.url.startswith(origin + '/') else r.abort())
            page.route_web_socket('**/*', lambda ws: ws.close())
            page.on('pageerror', lambda err: failures.append(f'{folder.name}: {err}'))
            for scene in ('chat.history', 'settings.agents', 'model.edit', 'settings.policy',
                          'settings.search', 'agents.edit', 'chat.long', 'settings.mcp'):
                try:
                    page.set_viewport_size(dict(width=width, height=height))
                    check(page, origin, folder, scene)
                except Exception as error:
                    failures.append(f'{folder.name} {scene}: {error}')
            page.close()
        browser.close()
        server.shutdown()
    if failures:
        raise SystemExit('\n'.join(failures))


if __name__ == '__main__':
    main(Path(sys.argv[1]), Path(sys.argv[2]))
