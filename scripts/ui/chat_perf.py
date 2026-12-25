# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright>=1.48", "httpx"]
# ///
"""uv run scripts/ui/chat_perf.py [--web app/build/web] [--headed]

Use an existing Flutter JS profile build. JSON lines measure browser callbacks,
Flutter submissions (not presented frames), and logical pixels at submission.
--mode open measures socket snapshot delivery to the first transcript submission.
--mode long-turn --rows 1284 simulates a single turn with mixed activity.
The fixture emulates server windowing only when negotiated by the client.
Use --turns 5, 15 or 25 to compare increasing history lengths.
--mode retention also accepts release builds. It checks for detached browser
selection menus after repeatedly opening the same two long conversations.
"""

from account_fixture import account as fixture_account
import argparse
import asyncio
from collections import deque
import json
import math
import re
import sys
import threading
from pathlib import Path
from urllib.parse import parse_qs, unquote, urlsplit

import httpx
from playwright.async_api import TimeoutError as PlaywrightTimeoutError, async_playwright

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
import mock_llm

MODES = ('idle', 'scroll', 'follow', 'stream-scroll', 'open')
API = {
    '/api/agents': dict(revision=0, default_id='default', agents=[]),
    '/api/me': fixture_account(), '/api/status': dict(name='Unum', version='test', configured=True, auth=dict(mode='password'),
                        llm_defaults=dict(base_url='', model='', has_key=False, presets=[])),
    '/api/conversations/example/summary': dict(id='example', title='Example chat', created_at=0, updated_at=0),
    '/api/conversations/page': dict(items=[dict(id='example', title='Example chat', created_at=0, updated_at=0)]),
    '/api/settings/chat': dict(defaultSendMode='steer', steeringMode='all', followUpMode='one-at-a-time'),
    '/api/schedules/unread': 0, '/api/settings/features': {},
    '/api/settings/providers': dict(providers=[], presets=[]),
}


def instrument(web):
    js = (web / 'main.dart.js').read_text(encoding='utf8')
    # Retain the object, not the layout-time value: wheel and ballistic updates
    # can change pixels without another applyContentDimensions call.
    for name, pattern, probe in [
        ('_TranscriptPosition.applyContentDimensions',
         r'\._TranscriptPosition\.prototype = \{(?:(?!\n  \};).)*?\n    applyContentDimensions\$2\([^)]*\) \{',
         'window.chatPosition = this;'),
        ('handleDrawFrame', r'\n    handleDrawFrame\$0\(\) \{',
         'if (window.turnFrames) window.turnStart = performance.now();'),
        ('renderScene', r'\n    renderScene\$2\([^)]*\) \{', '''
         if (window.chatPosition) {
           if (window.turnFrames && Number.isFinite(window.turnStart)) {
             turnFrames.push(performance.now() - window.turnStart);
             window.turnStart = undefined;
           }
           window.chatLast = window.chatPosition._pixels;
           window.firstTranscript ??= performance.now();
           window.chatSample?.scenes.push([performance.now(), window.chatLast]);
         }'''),
    ]:
        js, count = re.subn(pattern, lambda m: m[0] + probe, js, flags=re.S)
        if count != 1:
            sys.exit(f'Profile JS anchor {name}: expected 1 match, found {count}')
    return js


def body(text, stream=False):
    return dict(model='mock-model', messages=[dict(role='user', content=text)], stream=stream)


def stats(values):
    if not values:
        return None
    values = sorted(values)
    return {k: round(values[math.ceil(q * len(values)) - 1], 2)
            for k, q in [('p50', .5), ('p95', .95), ('max', 1)]}


def report(sample, mode, chunks):
    seconds = sample['ms'] / 1000

    def timing(times):
        return dict(count=len(times), hz=round(len(times) / seconds, 1),
                    gap_ms=stats([b - a for a, b in zip(times, times[1:])]))

    prev = sample['initial']
    steps = []
    for t, px in sample['scenes']:
        if px is None:
            raise RuntimeError('renderScene: invalid _TranscriptPosition._pixels anchor')
        if px != prev:
            steps.append((t, px - prev))
        prev = px
    if mode != 'idle' and not steps:
        raise RuntimeError(f'{mode}: no submitted scroll movement; check fixture and anchors')
    return dict(mode=mode, ms=round(sample['ms']), chunks=chunks, wheels=sample['wheels'],
                raf=timing(sample['raf']), scenes=timing([t for t, _ in sample['scenes']]),
                movement=timing([t for t, _ in steps]), net_px=round(prev - sample['initial'], 2),
                abs_step_px=stats([abs(d) for _, d in steps]))


async def retention(page, opened, errors):
    cdp = await page.context.new_cdp_session(page)
    # A row can be discarded during initial scroll correction before its HTML
    # menu ever reaches the DOM. Track creation, not just attached elements.
    await page.add_init_script("""
        window.menus = [];
        const add = EventTarget.prototype.addEventListener;
        EventTarget.prototype.addEventListener = function(type, ...args) {
            if (type === 'mousedown' && this.classList?.contains('web-selectable-region-context-menu'))
                menus.push(new WeakRef(this));
            return add.call(this, type, ...args);
        };
    """)
    await page.goto('http://127.0.0.1/c/example')
    samples = []
    for index in range(13):
        cid = 'other' if index % 2 else 'example'
        if index:
            await page.evaluate('''id => {
                history.pushState(null, '', '/c/' + id);
                dispatchEvent(new PopStateEvent('popstate'));
            }''', cid)
        if await asyncio.wait_for(opened.get(), 30) != cid:
            raise RuntimeError(f"Unexpected conversation while opening {cid}")
        await page.evaluate('''() => new Promise(resolve => requestAnimationFrame(() =>
            requestAnimationFrame(() => requestAnimationFrame(() => resolve()))))''')
        if index in (2, 12):
            await cdp.send('HeapProfiler.collectGarbage')
            samples.append(await page.evaluate('menus.filter(r => r.deref()?.isConnected === false).length'))
    created = await page.evaluate('menus.length')
    print(json.dumps(dict(mode='retention', created=created, detached=samples)), flush=True)
    if errors or created < 12 or samples[1] > samples[0] + 1:
        raise RuntimeError(f'Browser selection menu retention: {samples}, {errors}')


def long_turn(count):
    # Synthetic compact wire items, with a stable mix and no private data.
    yield dict(type='user', text='Check the simulation')
    for i in range(count - 1):
        block, j = divmod(i, 1283)
        key = f'{block}-{j}'
        if j == 0:
            yield dict(type='compacted', checkpoint=dict(summary='Checkpoint', model='mock',
                       before=1000, after=100, covered_until=500, created_at=1, trigger='manual'))
            continue
        # Interleave 78 batches, 153 runs, 169 files, 882 tools and 78 replies.
        group = (j * 78 - 1) // 1282
        offset = j - group * 1282 // 78 - 1
        if offset == 0 or (offset == 1 and group < 75):
            yield dict(type='subagent', run=dict(id=key, batch=f'{block}-{group}', model='mock',
                       status='completed', steps=5, started_at=1, finished_at=2, activity=[],
                       task=dict(agent='default', title='Check results', task='')))
        elif offset in (2, 3) or (offset == 4 and group < 13):
            yield dict(type='assistant_attachment', file=dict(id=key, name=f'report-{key}.txt',
                       mime='text/plain', size=800))
        elif offset == 11:
            yield dict(type='assistant', text=f'### Simulation {key}\n\n' +
                       '|Metric|A|B|\n|---|---:|---:|\n|Meals|5259|5139|\n\n**Validation in progress.**')
        else:
            yield dict(type='tool', id=key, name='env_exec', arguments=dict(cmd='check'),
                       ok=True, output='x' * 1850)


async def run(browser, web, js, client, doc, mode, args):
    live = mode in ('follow', 'stream-scroll')
    manual = mode in ('scroll', 'stream-scroll')
    page = await browser.new_page(viewport=dict(width=args.width, height=args.height), service_workers='block')
    errors = []
    page.on('pageerror', lambda e: errors.append(e.stack or str(e)))

    async def route(r):
        url = urlsplit(r.request.url)
        if url.netloc != '127.0.0.1':
            return await r.abort()
        if url.path.startswith('/api/'):
            if mode == 'retention' and url.path == '/api/conversations/page':
                return await r.fulfill(json=dict(items=[dict(id=i, title=i, created_at=0, updated_at=0)
                                                       for i in ('example', 'other')]))
            return await r.fulfill(json=API.get(url.path, []))
        if url.path == '/main.dart.js':
            return await r.fulfill(body=js, content_type='application/javascript')
        path = (web / ('index.html' if url.path == '/c/example' else unquote(url.path[1:]))).resolve()
        if path.is_relative_to(web) and path.is_file():
            mime = {'.js': 'application/javascript', '.wasm': 'application/wasm'}
            return await r.fulfill(path=path, content_type=mime.get(path.suffix))
        await r.fulfill(status=404)

    opened = asyncio.get_running_loop().create_future()
    visits = asyncio.Queue()

    bounded = False

    def socket(ws):
        def send(kind, **fields):
            ws.send(json.dumps(dict(type=kind, **fields)))

        def receive(msg):
            nonlocal bounded
            request = json.loads(msg)
            if request['type'] == 'open':
                bounded = parse_qs(urlsplit(ws.url).query).get('bounded_items') == ['true']
                if mode == 'retention':
                    send('opened', id=request['id'], running=False, items=[
                        dict(type='user', text='Report'), dict(type='assistant', text=doc * 2)])
                    visits.put_nowait(request['id'])
                elif not opened.done():
                    opened.set_result(send)
        ws.on_message(receive)

    chunks = 0

    async def stream(send):
        nonlocal chunks
        send('assistant_start')
        if args.live_list:
            # An unbroken ordered list stays in the mutable Markdown block.
            send('assistant_delta', text='## 진행 방식\n\n' + ''.join(
                f'{i}. **작업 항목** 스크롤할 때 화면이 멈추지 않는지 확인합니다.\n'
                for i in range(1, args.live_list + 1)))
        async with client.stream('POST', '/v1/chat/completions', json=body('@slow 0.012 reading*800', True)) as res:
            res.raise_for_status()
            async for line in res.aiter_lines():
                if line.startswith('data: {'):
                    text = json.loads(line[6:])['choices'][0]['delta'].get('content')
                    if text:
                        send('assistant_delta', text=text)
                        chunks += 1

    await page.route('**/*', route)
    await page.route_web_socket(re.compile('.*'), socket)
    await page.add_init_script('''
        localStorage.setItem('flutter.core.url', JSON.stringify(location.origin));
        localStorage.setItem('flutter.core.token', JSON.stringify('fixture'));
        addEventListener('wheel', () => { if (window.chatSample) chatSample.wheels++; }, true);
    ''')
    task = None
    try:
        if mode == 'retention':
            return await retention(page, visits, errors)
        await page.goto('http://127.0.0.1/c/example')
        send = await asyncio.wait_for(opened, 30)
        if mode == 'long-turn':
            if not bounded and not args.allow_unbounded:
                raise RuntimeError('Client did not negotiate bounded_items; use --allow-unbounded only for a baseline')
            items = list(deque(long_turn(args.rows), maxlen=50 if bounded else None))
            offset = args.rows - len(items)
            start = await page.evaluate('performance.now()')
            send('opened', id='example', running=True, items=items, item_start=offset,
                 turn_start=int(offset > 0))
            await page.wait_for_function('Number.isFinite(window.firstTranscript)', timeout=60000)
            elapsed = await page.evaluate('firstTranscript') - start
            await page.evaluate('''() => new Promise(resolve => requestAnimationFrame(() =>
                requestAnimationFrame(() => resolve())))''')
            if args.capture:
                await page.screenshot(path=args.capture)
            await page.evaluate('window.turnFrames = []; window.ticks = []; requestAnimationFrame(function tick(t) {'
                                'ticks.push(t); requestAnimationFrame(tick); })')
            for i in range(40):
                send('tool_call', id=f'live-{i}', name='env_exec', arguments=dict(cmd='check'))
                await asyncio.sleep(.025)
                send('tool_result', id=f'live-{i}', ok=True, output='ok')
                await asyncio.sleep(.025)
            ticks, frames = await page.evaluate('[ticks, turnFrames]')
            if errors or elapsed < 0 or len(ticks) < 2 or not frames:
                raise RuntimeError(f'Invalid long turn sample: {errors}')
            print(json.dumps(dict(mode=mode, rows=args.rows, delivered=len(items), first_ms=round(elapsed),
                                  frame_work_ms=stats(frames), submissions=len(frames),
                                  raf_gap_ms=stats([b-a for a, b in zip(ticks, ticks[1:])]))), flush=True)
            return
        if mode == 'open':
            items = [row for i in range(args.turns) for row in (
                dict(type='user', text=f'Question {i}'), dict(type='assistant', text=doc))]
            start = await page.evaluate('performance.now()')
            send('opened', id='example', running=False, items=items)
            await page.wait_for_function('Number.isFinite(window.firstTranscript)')
            elapsed = await page.evaluate('firstTranscript') - start
            if errors or elapsed < 0:
                raise RuntimeError(f'Invalid open sample: {errors}')
            print(json.dumps(dict(mode=mode, turns=args.turns, first_ms=round(elapsed))), flush=True)
            return
        send('opened', id='example', running=live, items=[dict(type='user', text='Report'),
             dict(type='assistant', text=doc), dict(type='user', text='Live')])
        try:
            await page.wait_for_function('Number.isFinite(window.chatLast)', timeout=10000)
        except PlaywrightTimeoutError as e:
            raise RuntimeError(f'Check renderScene/_TranscriptPosition._pixels anchors and fixture: {errors}') from e
        await page.mouse.move(args.width * .57, args.height * .45)
        if live:
            task = asyncio.create_task(stream(send))
        await asyncio.sleep(1)
        if manual:
            await page.mouse.wheel(0, -1700)
            await asyncio.sleep(.5)
        initial = chunks
        await page.evaluate('''() => {
            const s = window.chatSample = {initial: chatLast, start: performance.now(),
                                           scenes: [], raf: [], wheels: 0};
            requestAnimationFrame(function tick(t) {
                if (window.chatSample) { s.raf.push(t); requestAnimationFrame(tick); }
            });
        }''')
        loop = asyncio.get_running_loop()
        start = loop.time()
        n = 0
        if not manual:
            await asyncio.sleep(4)
        while manual and loop.time() - start < 4:
            await page.mouse.wheel(0, -30 if n % 120 < 60 else 30)
            n += 1
            await asyncio.sleep(max(0, start + n / 100 - loop.time()))
        sample = await page.evaluate('''() => {
            const s = window.chatSample; window.chatSample = null;
            s.ms = performance.now() - s.start; return s;
        }''')
        if task and task.done():
            await task
            raise RuntimeError('mock stream ended early')
        if errors or not sample['raf'] or (live and chunks == initial) or (manual and not sample['wheels']):
            raise RuntimeError(f'{mode}: invalid fixture activity: {errors}')
        print(json.dumps(report(sample, mode, chunks - initial)), flush=True)
    finally:
        if task:
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)
        await page.close()


async def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--web', type=Path, default=SCRIPTS.parent / 'app/build/web')
    parser.add_argument('--width', type=int, default=1280)
    parser.add_argument('--height', type=int, default=800)
    parser.add_argument('--turns', type=int, default=25)
    parser.add_argument('--live-list', type=int, default=0, help='seed the streaming reply with N list rows')
    parser.add_argument('--headed', action='store_true')
    parser.add_argument('--mode', choices=(*MODES, 'retention', 'long-turn'), action='append')
    parser.add_argument('--allow-unbounded', action='store_true', help='benchmark a legacy client')
    parser.add_argument('--rows', type=int, default=1284)
    parser.add_argument('--capture', type=Path)
    args = parser.parse_args()
    if args.rows < 1:
        parser.error('--rows must be positive')
    if args.turns < 1:
        parser.error('--turns must be positive')
    web = args.web.resolve()
    js = (web / 'main.dart.js').read_bytes() if set(args.mode or []) == {'retention'} else instrument(web)
    class StreamServer(mock_llm.Server):
        def handle_error(self, request, client_address):
            # A sample ends before the fixture finishes sending all 800 words.
            if not isinstance(sys.exception(), (ConnectionResetError, BrokenPipeError, ConnectionAbortedError)):
                super().handle_error(request, client_address)

    with StreamServer(('127.0.0.1', 0), mock_llm.Handler) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        url = f'http://127.0.0.1:{server.server_port}'
        async with httpx.AsyncClient(base_url=url, trust_env=False) as client, async_playwright() as pw:
            res = await client.post('/v1/chat/completions', json=body('@document 24'))
            doc = res.raise_for_status().json()['choices'][0]['message']['content']
            section = await client.post('/v1/chat/completions', json=body('@document 1'))
            answer = section.raise_for_status().json()['choices'][0]['message']['content']
            browser = await pw.chromium.launch(channel='chrome' if sys.platform == 'win32' else None,
                                               headless=not args.headed)
            print(f'{sys.platform} Chromium {browser.version} headed={args.headed}', file=sys.stderr)
            for mode in args.mode or MODES:
                await run(browser, web, js, client, answer if mode in ('open', 'retention') else doc, mode, args)
            await browser.close()
        server.shutdown()


if __name__ == '__main__':
    asyncio.run(main())
