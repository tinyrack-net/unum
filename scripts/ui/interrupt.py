# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright", "pillow"]
# ///
import sys, functools, threading, re
from PIL import Image
from pathlib import Path
from playwright.sync_api import sync_playwright
from capture import Handler, ThreadingHTTPServer, DEVICES

phase = sys.argv[1]
web = Path('out/base-ui' if phase == 'before' else '.') / 'app/build/capture'
out = Path('out/interrupt') / phase
out.mkdir(parents=True, exist_ok=True)
with ThreadingHTTPServer(('127.0.0.1', 0), functools.partial(Handler, directory=str(web))) as server, sync_playwright() as pw:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    origin = f'http://127.0.0.1:{server.server_port}'
    browser = pw.chromium.launch()
    for device, (w, h) in DEVICES.items():
        for theme in ['light', 'dark']:
            for scene in ['chat.running', 'settings.chat']:
                page = browser.new_page(viewport=dict(width=w,height=h), color_scheme=theme, locale='ko-KR', has_touch=w<600, service_workers='block')
                errors = []
                page.on('pageerror', lambda e: errors.append(str(e)))
                page.route('**/*', lambda r: r.continue_() if r.request.url.startswith(origin+'/') else r.abort())
                page.goto(f'{origin}/?scene={scene}&lang=ko')
                page.locator('flt-semantics-placeholder').evaluate('el=>el.click()')
                page.wait_for_timeout(850)
                host = page.locator('flt-semantics-host')
                print(host.aria_snapshot()[-550:], errors)
                if scene == 'chat.running':
                    page.get_by_role('textbox').last.click(timeout=3000)
                    page.keyboard.insert_text('변경한 파일도 정리해 주세요.')
                    page.wait_for_timeout(500)
                    print(host.aria_snapshot()[-300:])
                page.screenshot(path=out/f'{device}-{theme}-{scene}.png')
                if scene == 'settings.chat':
                    page.get_by_role('button', name='기본 전송 방식').first.click(timeout=3000)
                else:
                    send_box = page.get_by_role('button',name='현재 답변에 반영',exact=True).last.bounding_box()
                    def open_options():
                        box = page.get_by_role('button',name='현재 답변에 반영', exact=True).last.bounding_box(timeout=3000)
                        x, y = box['x']+box['width']/2, box['y']+box['height']/2
                        if w < 600:
                            host.evaluate('e => e.inert = true')
                            cdp = page.context.new_cdp_session(page)
                            cdp.send('Input.dispatchTouchEvent',dict(type='touchStart',touchPoints=[dict(x=x,y=y)]))
                            page.wait_for_timeout(720)
                            cdp.send('Input.dispatchTouchEvent',dict(type='touchEnd',touchPoints=[]))
                            host.evaluate('e => e.inert = false')
                        else:
                            page.mouse.click(x,y,button='right')
                    open_options()
                page.wait_for_timeout(500)
                print(host.aria_snapshot()[-350:])
                page.screenshot(path=out/f'{device}-{theme}-{scene}-options.png')
                if phase == 'after':
                    labels = ['방향 수정', '대기열에 추가', '중단하고 전송']
                    def choice(label):
                        return page.get_by_role('button',name=re.compile(re.escape(label))).last
                    def detail(name, rects, above=40):
                        x = max(0, min(r['x'] for r in rects)-32)
                        y = max(0, min(r['y'] for r in rects)-above)
                        right = min(w, max(r['x']+r['width'] for r in rects)+32)
                        bottom = min(h, max(r['y']+r['height'] for r in rects)+32)
                        src = out/f'{device}-{theme}-{scene}{name}.png'
                        Image.open(src).crop((x,y,right,bottom)).save(src.with_stem(src.stem+'-detail'))
                    def check_sheet():
                        for label in labels:
                            rect = choice(label).bounding_box(timeout=3000)
                            assert rect and rect['y'] >= 0 and rect['y']+rect['height'] <= h+1, rect
                        if scene == 'chat.running':
                            assert '기본값' not in host.aria_snapshot()
                    check_sheet()
                    detail('-options', [choice(label).bounding_box() for label in labels], 95)
                    if scene == 'chat.running':
                        rect = send_box
                        detail('', [dict(x=rect['x']-200,y=rect['y'],width=rect['width']+200,height=rect['height'])], 80)
                        close = page.get_by_role('button',name=re.compile('닫기|취소')).last
                        if close.count():
                            close.click(timeout=3000)
                        else:
                            page.mouse.click(w//2, h//3)
                        page.wait_for_timeout(450)
                        print(host.aria_snapshot()[-450:]); assert '변경한 파일도 정리해 주세요.' in host.aria_snapshot()
                        assert not choice(labels[-1]).count()
                        page.screenshot(path=out/f'{device}-{theme}-{scene}-cancel.png')
                        open_options()
                        page.wait_for_timeout(450)
                        check_sheet()
                    choice(labels[-1]).click(timeout=3000)
                    page.wait_for_timeout(650)
                    snapshot = host.aria_snapshot()
                    print(snapshot[-480:])
                    page.screenshot(path=out/f'{device}-{theme}-{scene}-interrupt.png')
                    if scene == 'settings.chat':
                        assert '기본 전송 방식 중단하고 전송' in snapshot
                        detail('-interrupt',[choice('기본 전송 방식').bounding_box()],75)
                    else:
                        assert '변경한 파일도 정리해 주세요.' in snapshot and 'textbox: 변경한' not in snapshot
                page.close()
                assert not errors, errors
    browser.close()
    server.shutdown()