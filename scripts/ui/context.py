# /// script
# requires-python = ">=3.11"
# dependencies = ["httpx", "playwright", "websockets"]
# ///
"""Fresh mock stack: context window switch, persisted marker, command picker."""
import asyncio
import base64
import json
import pathlib
import sys

import httpx
import websockets
from playwright.async_api import async_playwright

BASE, CODE, OUT = sys.argv[1:4]


def check_meter(event, cid, request_id, minimum=0):
    assert event['id'] == cid and event['request_id'] == request_id, event
    rev = event['revision']
    assert type(rev) is int and minimum <= rev < 2**64, (minimum, event)
    usage = event['usage']
    if event['type'] == 'context_usage' or event['running'] or usage is not None:
        assert usage and usage['fixed'] > 0 and usage['history'] >= 0, event
    return rev


async def snapshots(token, large, small):
    url = BASE.replace('http', 'ws', 1) + '/ws?token=' + token

    async def receive(ws, kind):
        event = json.loads(await asyncio.wait_for(ws.recv(), 8))
        assert event['type'] == kind, event
        return event

    async def idle(ws, cid, request_id, minimum, route):
        await ws.send(json.dumps(dict(type='open', id=cid, request_id=request_id)))
        opened = await receive(ws, 'opened')
        assert not opened['running'], opened
        rev = check_meter(opened, cid, request_id, minimum)
        refresh = await receive(ws, 'context_usage')
        check_meter(refresh, cid, request_id, rev)
        usage = refresh['usage']
        assert usage['model'] == route['model'] and usage['window'] == route['context_window'], usage
        assert usage['history'] > 0, usage
        return refresh

    async def stream(ws, until, minimum, route):
        meters, text = [], ''
        async with asyncio.timeout(8):
            while True:
                event = json.loads(await ws.recv())
                kind = event['type']
                assert kind != 'error', event
                if kind == 'context_usage':
                    minimum = check_meter(event, cid, None, minimum)
                    usage = event['usage']
                    assert usage['model'] == route['model'] and usage['window'] == route['context_window'], usage
                    meters.append(event)
                elif kind == 'assistant_delta':
                    text += event['text']
                if kind == until:
                    return meters, text, event
                assert kind != 'turn_done', event

    async with websockets.connect(url) as writer, websockets.connect(url) as reader:
        await writer.send('{"type":"open","request_id":200}')
        new = await receive(writer, 'opened')
        assert not new['running'], new
        initial = check_meter(new, None, 200)
        fresh = await receive(writer, 'context_usage')
        check_meter(fresh, None, 200, initial)
        assert fresh['usage']['history'] == 0, fresh
        # First delta is the readiness signal: the prompt has been counted and
        # the mock still has many chunks left. No sleep or polling for a cache.
        await writer.send(json.dumps(dict(type='user_message', selection=large,
                                          text='@slow 0.1 partial*200')))
        cid = (await receive(writer, 'created'))['conversation']['id']
        live, text, _ = await stream(writer, 'assistant_delta', 0, large)
        assert text and live and live[-1]['usage']['history'] > 0, live
        await reader.send(json.dumps(dict(type='open', id=cid, request_id=101)))
        running = await receive(reader, 'opened')
        assert running['running'], running
        rev = check_meter(running, cid, 101, live[-1]['revision'])
        if rev == live[-1]['revision']:
            assert running['usage'] == live[-1]['usage'], running

        await reader.send('{"type":"stop"}')
        for ws, minimum in ((writer, live[-1]['revision']), (reader, rev)):
            updates, _, done = await stream(ws, 'turn_done', minimum, large)
            assert done['stopped'], done
            if updates:
                rev = max(rev, updates[-1]['revision'])
        stopped = await idle(reader, cid, 102, rev, large)
        rev = stopped['revision']

        # A preview belongs only to the requester. The other socket must still
        # see the saved route, not a broadcast of the preview or idle refresh.
        await reader.send(json.dumps(dict(type='usage', request_id=103, selection=small)))
        preview = await receive(reader, 'context_usage')
        check_meter(preview, cid, 103, rev)
        assert preview['usage']['model'] == small['model'], preview
        assert preview['usage']['window'] == small['context_window'], preview
        await writer.send('{"type":"usage","request_id":201}')
        saved = await receive(writer, 'context_usage')
        check_meter(saved, cid, 201, rev)
        assert saved['usage']['model'] == large['model'], saved

        await writer.send(json.dumps(dict(type='user_message', selection=small,
                                          text='Continue ' + ' bar' * 500 + ' @say complete')))
        streams = [await stream(ws, 'turn_done', event['revision'], small)
                   for ws, event in ((writer, saved), (reader, preview))]
        for updates, text, done in streams:
            assert not done['stopped'] and text == 'complete', (text, done)
            assert updates and updates[-1]['revision'] > rev, updates
            assert updates[-1]['usage']['history'] > preview['usage']['history'], updates
        assert streams[0][0] == streams[1][0], streams
        current = await idle(reader, cid, 104, streams[0][0][-1]['revision'], small)
        async with httpx.AsyncClient(base_url=BASE, headers={'Authorization': 'Bearer '+token}) as api:
            url = '/api/settings/instructions'
            original = (await api.get(url)).raise_for_status().json()
            try:
                (await api.put(url, json={'enabled': True, 'content': ' extra' * 400})).raise_for_status()
                for ws in (reader, writer):
                    await receive(ws, 'context_changed')
                    await ws.send('{"type":"usage","request_id":205}')
                    updated = await receive(ws, 'context_usage')
                    check_meter(updated, cid, 205, current['revision'])
                    assert updated['usage']['fixed'] > current['usage']['fixed'] + 300, updated
            finally:
                (await api.put(url, json=original)).raise_for_status()


async def exercise(token):
    async with websockets.connect(BASE.replace('http', 'ws', 1) + '/ws?token=' + token, max_size=None) as ws:
        async def turn(**request):
            await ws.send(json.dumps(request))
            events = []
            while True:
                ev = json.loads(await asyncio.wait_for(ws.recv(), 8))
                assert ev['type'] != 'error', ev
                events.append(ev)
                if ev['type'] == 'turn_done':
                    return events

        cid = None

        async def usage(**request):
            await ws.send(json.dumps({'type': 'usage', **request}))
            while True:
                ev = json.loads(await asyncio.wait_for(ws.recv(), 8))
                assert ev['type'] != 'error', ev
                if ev['type'] == 'context_usage':
                    check_meter(ev, cid, request.get('request_id'))
                    return ev['usage']

        await ws.send('{"type":"open"}')
        assert json.loads(await ws.recv())['type'] == 'opened'
        provider = httpx.get(BASE + '/api/settings/providers', headers={'Authorization':'Bearer '+token}).raise_for_status().json()['default_id']
        # A new chat already has a meter: system prompt and tools only.
        fresh = await usage(request_id=1)
        assert fresh['history'] == 0 and fresh['fixed'] > 0 and not fresh['measured'], fresh
        assert fresh['window_source'] == 'fallback' and fresh['window'] == 32768, fresh
        assert fresh['compact_at'] == fresh['budget'] * 8 // 10, fresh
        pinned = await usage(request_id=2, selection={'mode': 'pinned', 'provider': provider, 'model': 'claude-sonnet-4-5', 'context_window': None})
        assert pinned['window_source'] == 'known' and pinned['window'] == 200000, pinned
        large = {'mode': 'pinned', 'provider': provider, 'model': 'mock-model', 'context_window': 131072}
        events = await turn(type='user_message', selection=large, text='Previous work ' + ' foo' * 40000 + ' @say ready')
        cid = next(e['conversation']['id'] for e in events if e['type'] == 'created')
        assert not any(e['type'] == 'compacted' for e in events)
        # The next request includes the large history even if the reply cost is estimated.
        reported = [e['usage'] for e in events if e['type'] == 'context_usage']
        assert reported[-1]['window_source'] == 'configured', reported[-1]
        assert 40000 < reported[-1]['history'] < reported[-1]['budget'], reported[-1]
        assert (await usage())['history'] > 40000
        small = {'mode': 'pinned', 'provider': provider,
                 'model': 'mock-other', 'context_window': 32768}
        events = await turn(type='user_message', selection=small, text='Continue @say resumed')
        marker = next(e['checkpoint'] for e in events if e['type'] == 'compacted')
        assert marker['trigger'] == 'auto' and marker['summary'] == 'Handoff from mock-other'
        assert ''.join(e['text'] for e in events if e['type'] == 'assistant_delta') == 'resumed'
        await turn(type='user_message', text='More work ' + ' bar' * 250 + ' @say done')
        events = await turn(type='execute_command', selection={**small, 'model': 'mock-model'},
                            command={'name': 'compact', 'instructions': 'keep paths'})
        assert any(e['type'] == 'compacted' and e['checkpoint']['model'] == 'mock-model' for e in events)
        assert any(e['type'] == 'compacted' and e['checkpoint']['trigger'] == 'manual' for e in events)
        assert not any(e['type'] == 'assistant_delta' for e in events)
        await ws.send(json.dumps({'type': 'open', 'id': cid}))
        opened = json.loads(await ws.recv())
        assert sum(i['type'] == 'compacted' for i in opened['items']) == 2
        # A legacy open must not inject an untagged refresh before this reply.
        # Manual compaction does not rewrite the last user message's route.
        assert (await usage(request_id=3))['model'] == 'mock-other'
        assert sum(i['type'] == 'user' for i in opened['items']) == 3

    await snapshots(token, large, small)
    print('running snapshot, stop, scoped refresh, two-client model switch OK', flush=True)


async def attachments(token):
    headers = {'Authorization': 'Bearer ' + token}
    async with httpx.AsyncClient(base_url=BASE, headers=headers) as client, websockets.connect(
            BASE.replace('http', 'ws', 1) + '/ws?token=' + token) as ws:
        provider = (await client.get('/api/settings/providers')).json()['default_id']
        async def upload(name, data):
            r = await client.post('/api/attachments', params={'name': name}, content=data)
            return r.raise_for_status().json()['id']
        async def send(**request):
            await ws.send(json.dumps(request))
            # Archive changes are delivered independently of the request reply.
            async with asyncio.timeout(5):
                while True:
                    event = json.loads(await ws.recv())
                    if event['type'] != 'conversations_changed':
                        return event
        async def turn(model, ids, text):
            event = await send(type='user_message', text=text, attachments=ids,
                               selection={'mode':'pinned','provider':provider,'model':model})
            answer = ''
            cid = None
            while event['type'] != 'turn_done':
                assert event['type'] != 'error', event
                if event['type'] == 'created':
                    cid = event['conversation']['id']
                if event['type'] == 'assistant_delta':
                    answer += event['text']
                event = json.loads(await asyncio.wait_for(ws.recv(), 5))
            return cid, answer
        assert (await send(type='ping'))['type'] == 'pong'
        assert (await send(type='open'))['type'] == 'opened'
        photo = await upload('icon.png', base64.b64decode(
            'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII='))
        note = await upload('note.txt', '첨부 본문'.encode())
        cid, answer = await turn('mock-model', [photo, note], '@call file_read ' +
                                 json.dumps({'id':note}) + ' @say {{images}} {{last}}')
        assert answer == '1 첨부 본문', answer
        meter = await send(type='usage', request_id=301)
        assert meter['type'] == 'context_usage', meter
        check_meter(meter, cid, 301)
        assert meter['usage']['model'] == 'mock-model' and meter['usage']['history'] > 0, meter
        first = (await send(type='open', id=cid))['items'][0]
        assert [a['id'] for a in first['attachments']] == [photo,note]
        assert (await send(type='user_message',text='duplicate',attachments=[note]))['type'] == 'error'
        await send(type='open')
        other = await upload('second.png', (await client.get('/api/attachments/' + photo)).content)
        _, answer = await turn('mock-text-only',[other], '@say {{images}} {{fallback}}')
        assert answer == '0 True', answer
        (await client.delete('/api/conversations/' + cid)).raise_for_status()
        assert (await client.get('/api/attachments/' + note)).status_code == 200
        assert (await send(type='open'))['type'] == 'opened'
        cid, _ = await turn('mock-model', [], '@call file_send ' + json.dumps({'files': [{
            'env': 'sandbox-1', 'path': '/etc/os-release', 'name': 'system.txt'}]}) + ' @say File attached.')
        items = (await send(type='open', id=cid))['items']
        files = [i['file'] for i in items if i['type'] == 'assistant_attachment']
        assert len(files) == 1, items
        sent = files[0]
        data = (await client.get('/api/attachments/' + sent['id'])).raise_for_status().content
        timeline = (await client.get('/api/files')).raise_for_status().json()
        assert timeline['days'] == 0
        entries = {t['file']['id']: t for t in timeline['transfers']}
        assert entries[note]['title'] is None and not entries[note]['received']
        assert entries[sent['id']]['received'] and entries[sent['id']]['conversation'] == cid
        assert timeline['bytes'] == sum(t['file']['size'] for t in entries.values())
        await turn('mock-model', [], '@call file_send ' + json.dumps({'files': [{'id': sent['id']}]}) + ' @say Again.')
        again = (await client.get('/api/files')).raise_for_status().json()
        assert again['bytes'] == timeline['bytes'] and len(again['transfers']) == len(timeline['transfers']) + 1
        (await client.put('/api/files/retention', json={'days':30})).raise_for_status()
        (await client.put('/api/files/' + note, json={'kept':True})).raise_for_status()
        (await client.delete('/api/files/' + other)).raise_for_status()
        assert (await client.get('/api/attachments/' + other)).status_code == 404
        return cid, data


async def main():
    url = httpx.get(BASE + '/api/status').json()['llm_defaults']['base_url']
    token = httpx.post(BASE + '/api/setup', json={'setup_code': CODE, 'password': '00000000',
        'device_name': 'context-test', 'use_server_key': True, 'provider': {'name':'Server','preset':'bifrost','base_url': url, 'model': 'mock-model'}}).raise_for_status().json()['token']
    await exercise(token)
    cid, data = await attachments(token)
    print('attachments, image fallback, heartbeat OK', flush=True)
    print('auto, manual, switch, replay OK', flush=True)
    async with async_playwright() as p:
        browser = await p.chromium.launch()
        page = await browser.new_page()
        page.set_default_timeout(5000)
        await page.add_init_script(f"localStorage.setItem('flutter.core.url', JSON.stringify('{BASE}'));"
                                   f"localStorage.setItem('flutter.core.token', JSON.stringify('{token}'));")
        await page.goto(BASE)
        await page.wait_for_selector('flt-semantics-placeholder', state='attached')
        await page.evaluate("document.querySelector('flt-semantics-placeholder')?.click()")
        host = page.locator('flt-semantics-host')
        box = host.get_by_role('textbox').last
        await box.click()
        await page.wait_for_timeout(200)
        await page.keyboard.type('/')
        await host.get_by_role('button', name='/compact').first.wait_for()
        help_option = host.get_by_role('button', name='/help').first
        await page.keyboard.press('ArrowDown')
        await host.locator('[aria-current=true]').filter(has_text='/help').first.wait_for()
        await page.keyboard.press('Escape')
        await help_option.wait_for(state='hidden')
        await page.keyboard.type('h')
        await help_option.wait_for()
        await page.keyboard.press('Tab')
        await help_option.wait_for(state='hidden')
        for size, w, h in [('desktop', 1280, 800), ('mobile', 390, 844)]:
            await page.set_viewport_size({'width': w, 'height': h})
            # Reacquire the editor when adaptive navigation changes the tree.
            await box.click()
            await page.keyboard.press('Control+a')
            await page.keyboard.press('Backspace')
            await help_option.wait_for(state='hidden')
            await page.keyboard.type('/')
            compact = host.get_by_role('button', name='/compact').first
            await compact.wait_for()
            await host.get_by_role('button', name='/resume').first.wait_for()
            assert '[focus]' not in await compact.inner_text()
            for scheme in ('dark', 'light'):
                await page.emulate_media(color_scheme=scheme)
                await page.wait_for_timeout(250)
                await page.screenshot(path=pathlib.Path(OUT) / f'{size}-{scheme}.png')
        await host.get_by_role('button', name='/help').first.click()
        await host.get_by_text('list commands', exact=False).or_(host.get_by_label('list commands', exact=False)).first.wait_for()
        print('command picker OK')
        await page.goto(BASE + '/c/' + cid)
        await page.locator('flt-semantics-placeholder').evaluate('(e) => e.click()')
        download = host.get_by_role('button', name='Download', exact=True).first
        await download.wait_for()
        for size, w, h in [('desktop', 1280, 800), ('mobile', 390, 844)]:
            await page.set_viewport_size({'width': w, 'height': h})
            for scheme in ('dark', 'light'):
                await page.emulate_media(color_scheme=scheme)
                await page.wait_for_timeout(250)
                await page.screenshot(path=pathlib.Path(OUT) / f'attachment-{size}-{scheme}.png')
        async with page.expect_download(timeout=5000) as pending:
            await download.click()
        saved = await pending.value
        assert saved.suggested_filename == 'system.txt' and (await saved.path()).read_bytes() == data
        print('attachment download OK')
        await page.goto(BASE + '/settings/files')
        await page.locator('flt-semantics-placeholder').evaluate('(e) => e.click()')
        await host.get_by_text('system.txt', exact=False).first.or_(host.get_by_label('system.txt', exact=False).first).first.wait_for()
        for size, w, h in [('desktop', 1280, 800), ('mobile', 390, 844)]:
            await page.set_viewport_size({'width': w, 'height': h})
            for scheme in ('dark', 'light'):
                await page.emulate_media(color_scheme=scheme)
                await page.wait_for_timeout(250)
                await page.screenshot(path=pathlib.Path(OUT) / f'files-{size}-{scheme}.png')
            await host.get_by_role('button', name='Filters', exact=True).last.click()
            await host.get_by_role('switch', name='Received', exact=True).click()
            await host.get_by_role('switch', name='Documents', exact=True).click()
            await host.get_by_role('button', name='Apply', exact=True).click()
            await host.get_by_role('button', name='Received', exact=True).wait_for()
            snapshot = await host.aria_snapshot()
            assert 'system.txt' in snapshot and 'note.txt' not in snapshot, snapshot
            await host.get_by_role('button', name='Reset', exact=True).click()
            await host.get_by_role('button', name='Filters', exact=True).last.wait_for()
        await browser.close()


asyncio.run(main())
