# /// script
# requires-python = ">=3.11"
# dependencies = ["httpx", "playwright", "websockets"]
# ///
"""Fresh mock stack: context window switch, persisted marker, command picker."""
import asyncio
import env_fixture
import base64
import json
import pathlib
import sys

import httpx
import websockets
from playwright.async_api import async_playwright
from setup_fixture import setup

BASE, CODE, OUT = sys.argv[1:4]


def check_meter(event, cid, request_id, minimum=0):
    assert event['id'] == cid and event['request_id'] == request_id, event
    rev = event['revision']
    assert type(rev) is int and minimum <= rev < 2**64, (minimum, event)
    usage = event['usage']
    if event['type'] == 'context_usage' or event['running'] or usage is not None:
        assert usage and usage['fixed'] > 0 and usage['history'] >= 0, event
        assert usage['compact_at'] == usage['budget'] * 9 // 10, usage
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
            url = '/api/agents'
            original = (await api.get(url)).raise_for_status().json()
            profiles = [
                {**agent, 'enabled': True, 'inherit_instructions': False, 'instructions': ' extra' * 400}
                if agent['id'] == original['default_id'] else agent
                for agent in original['agents']
            ]
            saved = (await api.put(url, json={**original, 'agents': profiles})).raise_for_status().json()
            try:
                for ws in (reader, writer):
                    await receive(ws, 'context_changed')
                    await ws.send('{"type":"usage","request_id":205}')
                    updated = await receive(ws, 'context_usage')
                    check_meter(updated, cid, 205, current['revision'])
                    assert updated['usage']['fixed'] > current['usage']['fixed'] + 300, updated
            finally:
                (await api.put(url, json={**original, 'revision': saved['revision']})).raise_for_status()


async def exercise(token):
    url = BASE.replace('http', 'ws', 1) + '/ws?token=' + token
    async with websockets.connect(url, max_size=None) as ws:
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
        provider = httpx.get(BASE + '/api/settings/providers', headers={'Authorization':'Bearer '+token}).raise_for_status().json()['default_model']['provider']
        # A new chat already has a meter: system prompt and tools only.
        fresh = await usage(request_id=1)
        assert fresh['history'] == 0 and fresh['fixed'] > 0 and not fresh['measured'], fresh
        assert fresh['window_source'] == 'fallback' and fresh['window'] == 32768, fresh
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
        checkpoints = []

        def checkpoint(events, trigger, route):
            [index] = [i for i, e in enumerate(events) if e['type'] == 'compacted']
            marker = events[index]['checkpoint']
            assert marker['trigger'] == trigger and marker['model'] == route['model'], marker
            # The mock returns one standalone replacement, never a stack of handoffs.
            assert marker['summary'] == 'Handoff from ' + route['model'], marker
            assert marker['covered_until'] > (checkpoints[-1]['covered_until'] if checkpoints else 0), marker
            before = next(e for e in reversed(events[:index]) if e['type'] == 'context_usage')
            after = next(e for e in events[index+1:] if e['type'] == 'context_usage')
            check_meter(after, cid, None, check_meter(before, cid, None) + 1)
            assert before['usage']['history'] == marker['before'] > marker['after'], marker
            assert after['usage']['history'] == marker['after'] >= after['usage']['summary'] > 0, after
            meter = after['usage']
            assert meter['model'] == route['model'] and meter['window'] == route['context_window'], meter
            assert meter['history'] <= meter['budget'], meter
            if trigger == 'auto':
                assert marker['before'] >= before['usage']['compact_at'], marker
            checkpoints.append(marker)

        events = await turn(type='user_message', selection=small, text='Continue @say resumed')
        checkpoint(events, 'auto', small)
        assert ''.join(e['text'] for e in events if e['type'] == 'assistant_delta') == 'resumed'

        # Grow the same chat again. A preview cannot advance the checkpoint.
        events = await turn(type='user_message', selection=large, text='Next ' + ' bar' * 40000 + ' @say ready')
        assert not any(e['type'] == 'compacted' for e in events)
        preview = await usage(request_id=4, selection=small)
        assert preview['history'] > preview['budget'] and preview['summary'] > 0, preview
        assert (await usage(request_id=5))['model'] == large['model']
        events = await turn(type='user_message', selection=small,
                            text='Continue @call file_list {"conversation_id":"current"} @say resumed {{last}}')
        checkpoint(events, 'auto', small)
        kinds = [e['type'] for e in events]
        call, result = kinds.index('tool_call'), kinds.index('tool_result')
        assert kinds.index('compacted') < call < result < kinds.index('assistant_delta'), kinds
        tool = events[result]
        assert events[call]['name'] == 'file_list' and tool['id'] == events[call]['id'], tool
        assert tool['ok'] and json.loads(tool['output'])['files'] == [], tool
        assert ''.join(e['text'] for e in events if e['type'] == 'assistant_delta') == 'resumed ' + tool['output']
        previous = next(e for e in reversed(events[:result]) if e['type'] == 'context_usage')
        committed = next(e for e in events[result+1:kinds.index('assistant_delta')] if e['type'] == 'context_usage')
        check_meter(committed, cid, None, previous['revision'] + 1)
        assert committed['usage']['history'] > previous['usage']['history'], (previous, committed)

        await turn(type='user_message', text='More work ' + ' bar' * 250 + ' @say done')
        manual = {**small, 'model': 'mock-model'}
        # A temporary manual route must not replace the saved route on stop.
        # Wait for the summarizer, not just turn start or the initial meter.
        await ws.send(json.dumps(dict(type='execute_command', selection=manual,
                                      command={'name': 'compact', 'instructions': '@hold-compact'})))

        async def until(peer, kind, phase=None):
            async with asyncio.timeout(8):
                while True:
                    event = json.loads(await peer.recv())
                    if event['type'] == kind and (phase is None or event['activity']['phase'] == phase):
                        return event
                    assert event['type'] in ('activity', 'context_usage', 'conversations_changed'), event

        await until(ws, 'activity', phase='compacting')
        async with websockets.connect(url, max_size=None) as peer:
            await peer.send(json.dumps(dict(type='open', id=cid)))
            live = await until(peer, 'opened')
            assert live['running'] and live['activity']['phase'] == 'compacting', live['activity']
            check_meter(live, cid, None)
            assert live['usage']['model'] == manual['model'], live['usage']
            assert [i['checkpoint'] for i in live['items'] if i['type'] == 'compacted'] == checkpoints
            for request in (dict(type='execute_command', command={'name': 'compact', 'instructions': ''}),
                            dict(type='user_message', text='Concurrent @say unexpected')):
                await peer.send(json.dumps(request))
                busy = await until(peer, 'error')
                assert 'still in progress' in busy['message'], busy
            await peer.send('{"type":"stop"}')
            for client in (ws, peer):
                done = await until(client, 'turn_done')
                assert done['stopped'], done

    # A fresh client sees no partial marker or rejected input and can retry.
    async with websockets.connect(url, max_size=None) as ws:
        await ws.send(json.dumps(dict(type='open', id=cid)))
        reopened = await until(ws, 'opened')
        assert not reopened['running'] and reopened['items'] == live['items'], cid
        assert (await usage(request_id=9))['model'] == small['model']
        events = await turn(type='execute_command', selection=manual,
                            command={'name': 'compact', 'instructions': 'keep paths'})
        assert not events[-1]['stopped'], events[-1]
        checkpoint(events, 'manual', manual)
        assert not any(e['type'] in ('assistant_delta', 'tool_call') for e in events)
        print('compact: concurrent requests rejected, stop, reconnect and retry OK', flush=True)
        saved = await usage(request_id=6)
        assert saved['model'] == small['model'] and saved['history'] == checkpoints[-1]['after'], saved

    # Reconnect on a fresh transport, not just another open on the same socket.
    async with websockets.connect(url, max_size=None) as ws:
        await ws.send(json.dumps({'type': 'open', 'id': cid}))
        opened = json.loads(await asyncio.wait_for(ws.recv(), 8))
        assert opened['type'] == 'opened' and not opened['running']
        items = opened['items']
        assert [i['checkpoint'] for i in items if i['type'] == 'compacted'] == checkpoints
        assert sum(i['type'] == 'user' for i in items) == 5
        [stored] = [i for i in items if i['type'] == 'tool']
        assert stored['id'] == tool['id'] and stored['ok'] and stored['output'] == tool['output'], stored
        # A legacy open must not inject an untagged refresh before this reply.
        assert await usage(request_id=7) == saved
        events = await turn(type='user_message', text='After reconnect @say back')
        assert not any(e['type'] == 'compacted' for e in events)
        assert ''.join(e['text'] for e in events if e['type'] == 'assistant_delta') == 'back'
        assert (await usage(request_id=8))['model'] == small['model']

    # A provider that still rejects the compacted input must not loop.
    async with websockets.connect(url, max_size=None) as ws:
        await ws.send('{"type":"open"}')
        await until(ws, 'opened')
        await turn(type='user_message', selection=small, text=' old' * 2500 + ' @say ready')
        await ws.send(json.dumps(dict(type='user_message', selection=small,
                                      text='Continue @fail 413 context_length_exceeded')))
        errors, triggers = [], []
        async with asyncio.timeout(10):
            while True:
                event = json.loads(await ws.recv())
                if event['type'] == 'error':
                    errors.append(event['message'])
                elif event['type'] == 'compacted':
                    triggers.append(event['checkpoint']['trigger'])
                elif event['type'] == 'turn_done':
                    break
        assert triggers == ['overflow'] and len(errors) == 1 and 'Model context exceeded' in errors[0], (triggers, errors)
        events = await turn(type='user_message', selection=large, text='Continue @say recovered')
        assert ''.join(e['text'] for e in events if e['type'] == 'assistant_delta') == 'recovered'

    await snapshots(token, large, small)
    print('running snapshot, stop, scoped refresh, two-client model switch OK', flush=True)
    return cid


async def attachments(token):
    headers = {'Authorization': 'Bearer ' + token}
    async with httpx.AsyncClient(base_url=BASE, headers=headers) as client, websockets.connect(
            BASE.replace('http', 'ws', 1) + '/ws?token=' + token) as ws:
        provider = (await client.get('/api/settings/providers')).json()['default_model']['provider']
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
            'env': 'test-linux', 'path': '/etc/os-release', 'name': 'system.txt'}]}) + ' @say File attached.')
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
        chats = []
        for _ in range(2):
            await send(type='open')
            files = {name: await upload(name, b'Project plan') for name in ('spring.txt', 'summer.txt')}
            chat, _ = await turn('mock-model', list(files.values()), 'Compare these two plans. @say Ready.')
            chats.append((chat, files))
        return cid, data, chats


async def capture(page, size, state):
    for scheme in ('light', 'dark'):
        await page.emulate_media(color_scheme=scheme)
        await page.wait_for_timeout(300)
        await page.screenshot(path=pathlib.Path(OUT) / f'reattach-{size}-{state}-{scheme}.png')


async def context_menu(page, host, name, size):
    tile = host.get_by_role('button', name=name, exact=True).first
    await tile.wait_for()
    box = await tile.bounding_box()
    point = dict(x=box['x'] + box['width'] / 2, y=box['y'] + box['height'] / 2)
    # Flutter's accessibility overlay translates touches into semantic clicks.
    # Deliver the pointer gesture to the canvas, then restore the overlay.
    await host.evaluate('el => el.inert = true')
    try:
        if size == 'mobile':
            cdp = await page.context.new_cdp_session(page)
            await cdp.send('Input.dispatchTouchEvent', dict(type='touchStart', touchPoints=[point]))
            await page.wait_for_timeout(650)  # Hold past the long-press threshold.
            await cdp.send('Input.dispatchTouchEvent', dict(type='touchEnd', touchPoints=[]))
            await cdp.detach()
        else:
            await page.mouse.click(**point, button='right')
    finally:
        await host.evaluate('el => el.inert = false')
    await host.get_by_role('button', name='View', exact=True).wait_for()


async def reattach(browser, token, size, width, height, cid, files):
    mobile = size == 'mobile'
    page = await browser.new_page(viewport=dict(width=width, height=height), has_touch=mobile)
    page.set_default_timeout(5000)
    await page.add_init_script(f"localStorage.setItem('flutter.core.url', JSON.stringify('{BASE}'));"
                               f"localStorage.setItem('flutter.core.token', JSON.stringify('{token}'));")
    uploads = []
    page.on('request', lambda r: uploads.append(r.url) if r.method == 'POST'
            and r.url.split('?')[0] == BASE + '/api/attachments' else None)
    messages = []
    done = asyncio.Event()

    def observe(ws):
        if '/ws?' not in ws.url:
            return

        def sent(frame):
            event = json.loads(frame)
            if event['type'] == 'user_message':
                messages.append(event)

        def received(frame):
            if json.loads(frame)['type'] == 'turn_done':
                done.set()

        ws.on('framesent', sent)
        ws.on('framereceived', received)

    page.on('websocket', observe)
    host = page.locator('flt-semantics-host')
    try:
        await page.goto(BASE + '/c/' + cid)
        await page.locator('flt-semantics-placeholder').evaluate('(e) => e.click()')
        await host.get_by_role('button', name=next(iter(files)), exact=True).wait_for()
        await host.get_by_role('textbox').last.click()
        await page.wait_for_timeout(200)
        await page.keyboard.insert_text('Compare the dates.')
        for index, name in enumerate(files):
            await context_menu(page, host, name, size)
            attach = host.get_by_role('button', name='Attach to message', exact=True)
            await attach.wait_for()
            if not index:
                await capture(page, size, 'menu')
            await (attach.tap() if mobile else attach.click())
            await attach.wait_for(state='hidden')
            await host.get_by_role('button', name='Remove', exact=True).nth(index).wait_for()
        snapshot = await host.aria_snapshot()
        assert all(snapshot.count(name) >= 2 for name in files), snapshot
        await capture(page, size, 'composer')
        send = host.get_by_role('button', name='Send', exact=True)
        await (send.tap() if mobile else send.click())
        await host.get_by_role('button', name='Remove', exact=True).first.wait_for(state='hidden')
        # This checks persistence and identity, not provider latency. Wait for
        # the already-submitted turn without ever sending a second request.
        try:
            await asyncio.wait_for(done.wait(), 30)
        except TimeoutError as exc:
            raise TimeoutError(f'{size}: reattach turn incomplete; messages={len(messages)}, uploads={len(uploads)}') from exc
        [message] = messages
        assert message['text'] == 'Compare the dates.', message
        assert message['attachments'] == message['attachment_refs'] == list(files.values()), message
        # Reopen independently to verify persistence, not the optimistic UI.
        async with websockets.connect(BASE.replace('http', 'ws', 1) + '/ws?token=' + token) as peer:
            await peer.send(json.dumps(dict(type='open', id=cid)))
            opened = json.loads(await asyncio.wait_for(peer.recv(), 5))
            original, repeated = [item for item in opened['items'] if item['type'] == 'user']
            assert repeated['attachments'] == original['attachments'], repeated
        assert not uploads, uploads
        print(size, 'reattach: two chips, original IDs, no upload OK', flush=True)
    except Exception:
        print(size, await host.aria_snapshot() if await host.count() else 'No semantics', flush=True)
        raise
    finally:
        await page.close()


async def main():
    token = setup(BASE, CODE, device='context-test')
    env_fixture.pair(BASE, token)
    compact_id = await exercise(token)
    cid, data, chats = await attachments(token)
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
            await page.keyboard.press('ControlOrMeta+a')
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
        await page.goto(BASE + '/c/' + compact_id)
        await page.locator('flt-semantics-placeholder').evaluate('(e) => e.click()')
        marker = host.get_by_text('Context compacted').or_(host.get_by_label('Context compacted')).last
        await marker.click()
        await host.get_by_text('Handoff from mock-model').or_(host.get_by_label('Handoff from mock-model')).first.wait_for()
        for size, w, h in [('desktop', 1280, 800), ('mobile', 390, 844)]:
            await page.set_viewport_size({'width': w, 'height': h})
            for scheme in ('dark', 'light'):
                await page.emulate_media(color_scheme=scheme)
                await page.wait_for_timeout(250)
                await page.screenshot(path=pathlib.Path(OUT) / f'compact-{size}-{scheme}.png')
        await page.goto(BASE + '/c/' + cid)
        await page.locator('flt-semantics-placeholder').evaluate('(e) => e.click()')
        attachment = host.get_by_role('button', name='system.txt', exact=True).last
        await attachment.wait_for()
        for size, w, h in [('desktop', 1280, 800), ('mobile', 390, 844)]:
            await page.set_viewport_size({'width': w, 'height': h})
            for scheme in ('dark', 'light'):
                await page.emulate_media(color_scheme=scheme)
                await page.wait_for_timeout(250)
                await page.screenshot(path=pathlib.Path(OUT) / f'attachment-{size}-{scheme}.png')
        await attachment.click()
        await host.get_by_role('button', name='Close', exact=True).first.wait_for()
        download = host.get_by_role('button', name='Download', exact=True).first
        if not await download.count():
            await host.get_by_role('button', name='More', exact=True).first.click()
        async with page.expect_download(timeout=5000) as pending:
            await download.click()
        saved = await pending.value
        assert saved.suggested_filename == 'system.txt' and (await saved.path()).read_bytes() == data
        print('attachment download OK')
        await page.goto(BASE + '/settings/files/browse')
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
        for dims, chat in zip([('desktop', 1280, 800), ('mobile', 390, 844)], chats, strict=True):
            await reattach(browser, token, *dims, *chat)
        await browser.close()


asyncio.run(main())
