# /// script
# requires-python = ">=3.11"
# dependencies = ["httpx", "playwright", "websockets"]
# ///
"""Long transcript, oversized Markdown and reading during a growing reply."""
import asyncio
import json
import re
from pathlib import Path
import sys
import time

import httpx
from playwright.async_api import async_playwright
import websockets

from mock_fixture import require_mock_url
from setup_fixture import setup

BASE, CODE, DEST = sys.argv[1:4]
OUT = Path(DEST)


async def seed(token):
    async with websockets.connect(BASE.replace('http', 'ws', 1) + '/ws?token=' + token, max_size=None) as ws:
        await ws.send('{"type":"open"}')
        assert json.loads(await ws.recv())['type'] == 'opened'
        prompts = [f'질문 {i:03} @say 과거 답변 {i:03} ' + '이전 대화 내용입니다. ' * 3 for i in range(100)]
        prompts += ['긴 입력 ' + '가나다라마바사 ' * 800 + '@say INPUT-OK', '보고서 @document 24']
        for index, prompt in enumerate(prompts, 1):
            await ws.send(json.dumps({'type': 'user_message', 'text': prompt}))
            deadline = time.monotonic() + 30
            last = 'submitted'
            while True:
                try:
                    event = json.loads(await asyncio.wait_for(ws.recv(), deadline - time.monotonic()))
                except TimeoutError as exc:
                    raise TimeoutError(f'seed turn {index}/{len(prompts)}, last event: {last}') from exc
                last = event['type']
                assert event['type'] != 'error', event
                if event['type'] == 'created':
                    cid = event['conversation']['id']
                if event['type'] == 'turn_done':
                    break
        await ws.send(json.dumps({'type': 'open', 'id': cid}))
        items = json.loads(await ws.recv())['items']
        assert len([i for i in items if i['type'] == 'user']) == len(prompts)
        assert len(items[-1]['text']) > 35000 and items[-1]['text'].endswith('END-DOCUMENT')
        print('ok: seeded', len(prompts), 'turns;', len(items[-1]['text']), 'characters', flush=True)
        return cid


async def inspect(browser, token, cid, device, width, height):
    page = await browser.new_page(viewport={'width': width, 'height': height}, color_scheme='dark')
    page.set_default_timeout(5000)
    errors = []
    pages = []
    page.on('response', lambda r: pages.append(r.status) if '/items?' in r.url and 'before=' in r.url else None)
    page.on('pageerror', lambda e: errors.append(str(e)))
    page.on('console', lambda msg: errors.append(msg.text[:180]) if msg.type == 'error' else None)
    await page.add_init_script(f"localStorage.setItem('flutter.core.url', JSON.stringify('{BASE}'));"
                               f"localStorage.setItem('flutter.core.token', JSON.stringify('{token}'));")
    host = page.locator('flt-semantics-host')
    end = host.get_by_text('END-DOCUMENT', exact=False).or_(host.get_by_label('END-DOCUMENT', exact=False)).first
    latest = host.get_by_role('button', name='Scroll to latest')
    x = width * 0.6
    # Compare body pixels, not the keyboard focus ring on the reader action.
    clip = {'x': 300 if width > 600 else 12, 'y': 90, 'width': width - (380 if width > 600 else 84), 'height': 230}

    async def frame():
        return await page.screenshot(clip=clip)

    async def wheel(amount):
        await page.mouse.move(x, 360)
        await page.mouse.wheel(0, amount)
        await page.wait_for_timeout(350)

    try:
        started = time.monotonic()
        await page.goto(BASE + '/c/' + cid)
        await page.locator('flt-semantics-placeholder').wait_for(state='attached')
        await page.evaluate("document.querySelector('flt-semantics-placeholder').click()")
        await end.wait_for()
        await host.get_by_role('button', name='Branch from here').last.wait_for()
        print('ok:', device, 'opened in', round(time.monotonic() - started, 2), 's', flush=True)
        for theme in ['dark', 'light']:
            await page.emulate_media(color_scheme=theme)
            await page.wait_for_timeout(300)
            await page.screenshot(path=OUT / f'{device}-{theme}.png')
        tail = await frame()
        if device == 'mobile':
            # Code now wraps inline, including its last line, without a separate reader.
            assert not await host.get_by_role('button', name='View full text').count()
            last_line = "print(7, '" + 'x' * 140 + "')"
            await host.get_by_text(last_line, exact=False).or_(host.get_by_label(last_line, exact=False)).last.wait_for()
            await page.screenshot(path=OUT / 'mobile-inline-code.png')
            await wheel(-650)
            assert tail != await frame(), 'cannot scroll within inline code'
            await wheel(650)
            assert tail == await frame(), 'returning to the last code line moved the transcript'
            print('ok: mobile inline code reaches final line and returns to chat end', flush=True)
        await wheel(1800)
        assert tail == await frame(), 'did not open at bottom'
        await wheel(-1400)
        await latest.wait_for()
        assert tail != await frame(), 'cannot scroll within large answer'
        await page.screenshot(path=OUT / f'{device}-middle.png')
        middle = await frame()
        if device == 'mobile':
            await host.get_by_role('button', name='Open navigation').click()
        await host.get_by_role('button', name=re.compile(r'^Settings(?:\s|$)')).evaluate('el => el.click()')
        await page.wait_for_url('**/settings')
        await host.get_by_role('button', name='Back', exact=True).click()
        await page.wait_for_url(BASE + '/c/' + cid)
        await latest.wait_for()
        await page.mouse.move(x, 360)
        await page.wait_for_timeout(350)
        assert middle == await frame(), 'settings round trip moved the transcript'
        print('ok:', device, 'settings preserves reading position', flush=True)
        # Synchronize with the actual Flutter transition, not unrelated browser navigation.
        await latest.click(no_wait_after=True)
        await latest.wait_for(state='hidden')
        await page.mouse.move(x, 360)
        await page.wait_for_timeout(400)
        assert tail == await frame(), 'jump to latest missed the end'
        await host.get_by_role('textbox').last.click()
        await page.wait_for_timeout(200)
        await page.keyboard.type('@slow 0.012 reading*280 END-LIVE')
        await page.keyboard.press('Enter')
        stop = host.get_by_role('button', name='Stop', exact=True)
        await stop.wait_for()
        await wheel(-1700)
        await latest.wait_for()
        before = await frame()
        await stop.wait_for(state='hidden')
        await page.screenshot(path=OUT / f'{device}-reading.png')
        assert before == await frame(), 'reading position changed during streaming'
        # Synchronize with the actual Flutter transition, not unrelated browser navigation.
        await latest.click(no_wait_after=True)
        await latest.wait_for(state='hidden')
        await host.get_by_role('button', name='Branch from here').last.wait_for()
        await page.wait_for_timeout(350)
        await page.screenshot(path=OUT / f'{device}-latest.png')
        # Cross the whole oversized input and answer, not just their last viewport.
        await wheel(-200000)
        await page.screenshot(path=OUT / f'{device}-older.png')
        oldest = host.get_by_text('과거 답변 000', exact=False).or_(host.get_by_label('과거 답변 000', exact=False))
        # Each prepend retains its reading anchor. Scroll again to cross each boundary.
        for _ in range(10):
            if len(pages) >= 4 and await oldest.first.is_visible():
                break
            await wheel(-200000)
        await oldest.first.wait_for()
        await wheel(-200000)
        assert len(pages) >= 4 and all(status == 200 for status in pages), pages
        print('ok:', device, 'history pages:', len(pages), flush=True)
        # An oversized wheel event stops at the estimated sliver boundary.
        # Reach the measured first row before checking the overscroll invariant.
        for _ in range(4):
            previous = await frame()
            await wheel(-200000)
            if await frame() == previous:
                break
        await oldest.first.wait_for()
        first = await frame()
        await wheel(-2000)
        assert first == await frame(), 'not anchored to first turn'
        await page.screenshot(path=OUT / f'{device}-first.png')
        # Synchronize with the actual Flutter transition, not unrelated browser navigation.
        await latest.click(no_wait_after=True)
        await latest.wait_for(state='hidden')
        await page.wait_for_timeout(400)
        bottom = await frame()
        await wheel(2000)
        assert bottom == await frame(), 'jump from first turn missed the end'
        assert not errors, errors
        print('ok:', device, 'scroll, follow and reading anchor', flush=True)
    except Exception:
        await page.screenshot(path=OUT / f'{device}-failed.png')
        print(errors, flush=True)
        raise
    finally:
        await page.close()


async def regenerate_answer(browser, token, device, width, height):
    page = await browser.new_page(viewport={'width': width, 'height': height}, color_scheme='light')
    page.set_default_timeout(12000)
    await page.add_init_script(f"localStorage.setItem('flutter.core.url', JSON.stringify('{BASE}'));"
                               f"localStorage.setItem('flutter.core.token', JSON.stringify('{token}'));")
    host = page.locator('flt-semantics-host')
    retry = host.get_by_role('button', name='Regenerate answer', exact=True)
    try:
        await page.goto(BASE + '/new')
        await page.locator('flt-semantics-placeholder').evaluate('el => el.click()')
        await host.get_by_role('textbox', name='Message Unum').click()
        await page.wait_for_timeout(200)
        await page.keyboard.type('Check status @say All systems ready.')
        await page.keyboard.press('Enter')
        await retry.wait_for()
        cid = page.url.split('/c/')[1]
        await retry.click()
        await host.get_by_role('button', name='Cancel', exact=True).last.wait_for()
        for theme in ['light', 'dark']:
            await page.emulate_media(color_scheme=theme)
            await page.wait_for_timeout(350)
            await page.screenshot(path=OUT / f'{device}-regenerate-{theme}.png')
        async with page.expect_response(lambda r: r.url.endswith('/regenerate')) as response:
            await retry.last.click()
        assert (await (await response.value).json())['id'] == cid
        await host.get_by_role('button', name='Branch from here').wait_for()
        assert page.url.endswith('/c/' + cid)
        await page.wait_for_timeout(350)
        await page.screenshot(path=OUT / f'{device}-regenerated.png')
        print('ok:', device, 'regenerate keeps the same conversation', flush=True)
    finally:
        await page.close()


async def retry_failed_turn(browser, token, device, width, height):
    page = await browser.new_page(viewport={'width': width, 'height': height}, color_scheme='dark')
    page.set_default_timeout(12000)
    await page.add_init_script(f"localStorage.setItem('flutter.core.url', JSON.stringify('{BASE}'));"
                               f"localStorage.setItem('flutter.core.token', JSON.stringify('{token}'));")
    sent = []
    page.on('websocket', lambda ws: ws.on('framesent', lambda frame: sent.append(json.loads(frame))))
    host = page.locator('flt-semantics-host')
    retry = host.get_by_role('button', name='Retry', exact=True)
    try:
        await page.goto(BASE + '/new')
        await page.locator('flt-semantics-placeholder').evaluate('el => el.click()')
        composer = host.get_by_role('textbox', name='Message Unum')
        await composer.click()
        await page.wait_for_timeout(200)
        await page.keyboard.type('Check status @fail 503 unavailable-on-resume')
        await page.keyboard.press('Enter')
        await retry.wait_for()
        cid = page.url.split('/c/')[1]
        assert cid
        for theme in ['dark', 'light']:
            await page.emulate_media(color_scheme=theme)
            await page.wait_for_timeout(300)
            await page.screenshot(path=OUT / f'{device}-retry-{theme}.png')
        # Exercise both the live error and the restored transcript.
        for restored in [False, True]:
            if restored:
                await page.reload()
                await page.locator('flt-semantics-placeholder').evaluate('el => el.click()')
            await retry.click()
            await retry.wait_for(state='hidden')
            await retry.wait_for()
            assert page.url.endswith('/c/' + cid)
        async with websockets.connect(BASE.replace('http', 'ws', 1) + '/ws?token=' + token) as ws:
            await ws.send(json.dumps({'type': 'open', 'id': cid}))
            items = json.loads(await asyncio.wait_for(ws.recv(), 5))['items']
            assert [i['type'] for i in items].count('user') == 1
            assert sum(i['type'] == 'error' and '503' in i['message'] for i in items) == 3
        assert sum(e['type'] == 'user_message' for e in sent) == 1
        assert [e['command']['name'] for e in sent if e['type'] == 'execute_command'] == ['resume'] * 2
        print('ok:', device, 'repeated 503 retries keep the same chat and prompt', flush=True)
    except Exception:
        print((await host.aria_snapshot())[-1200:] if await host.count() else 'No semantics', flush=True)
        raise
    finally:
        await page.close()


async def main():
    url = httpx.get(BASE + '/api/status').json()['llm_defaults']['base_url']
    require_mock_url(url)
    token = setup(BASE, CODE, device='history-test')
    cid = await seed(token)
    mobile = httpx.post(BASE + f'/api/conversations/{cid}/branch', headers={'Authorization': 'Bearer ' + token},
                        json={'turn': 101, 'regenerate': False}).raise_for_status().json()['id']
    async with async_playwright() as p:
        browser = await p.chromium.launch()
        try:
            await asyncio.gather(retry_failed_turn(browser, token, 'desktop', 1280, 800),
                                 retry_failed_turn(browser, token, 'mobile', 390, 844))
            await asyncio.gather(regenerate_answer(browser, token, 'desktop', 1280, 800),
                                 regenerate_answer(browser, token, 'mobile', 390, 844))
            chats = httpx.get(BASE + '/api/conversations', headers={'Authorization': 'Bearer ' + token})
            rows = chats.raise_for_status().json()
            assert sum(bool(row.get('is_main')) for row in rows) == 1
            assert len([row for row in rows if not row.get('is_main')]) == 6, 'retry created an extra conversation'
            await inspect(browser, token, cid, 'desktop', 1280, 800)
            await inspect(browser, token, mobile, 'mobile', 390, 844)
        finally:
            await browser.close()


asyncio.run(main())
