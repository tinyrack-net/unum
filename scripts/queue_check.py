# /// script
# requires-python = ">=3.11"
# dependencies = ["websockets>=13", "httpx>=0.27"]
# ///
"""Queue protocol on an isolated mock stack. Run with scripts/test queue."""

import asyncio
import base64
import json
import os
from uuid import uuid4

import httpx

from ui.mock_fixture import require_mock_url
from e2e import BASE, CODE, PASSWORD, Chat, answer


def entry(text, *, steer=False, attachments=()):
    return dict(id=str(uuid4()), text=text, attachments=list(attachments), steer=steer)


def user(item, expected):
    assert item['type'] == 'user' and item['text'] == expected['text'], item
    assert item.get('attachments', []) == expected['attachments'], item


class Socket(Chat):
    async def open(self, cid=None):
        await self.send('open', id=cid, queue=True)
        return await self.recv()

    async def recv(self, timeout=8):
        while True:
            event = await super().recv(timeout)
            if event['type'] != 'context_usage':
                return event

    async def send(self, kind, **fields):
        await self.ws.send(json.dumps(dict(type=kind, **fields)))

    async def until(self, *types):
        # Never skip a turn boundary, error or promotion looking for a later event.
        events = []
        async with asyncio.timeout(10):
            while True:
                event = await self.recv()
                events.append(event)
                kind = event['type']
                if kind in types:
                    return events
                assert kind in ('activity', 'assistant_start', 'assistant_delta', 'thought'), events

    async def snapshot(self, pending, paused=False, after=None):
        state = (await self.until('queue_changed'))[-1]
        assert state['pending'] == pending and state['paused'] is paused, state
        revision = state['revision']
        assert type(revision) is int and (after is None or revision > after), state
        return revision

    async def start(self, text):
        opened = await self.open()
        assert opened['type'] == 'opened' and not opened['running'], opened
        await self.send('user_message', text=text)
        # A blank chat has no conversation until its first direct send.
        events = await self.until('created', 'queue_changed')
        if events[-1]['type'] == 'queue_changed':
            assert events[-1]['pending'] == []
            events = await self.until('created')
        cid = events[-1]['conversation']['id']
        first = await self.until('assistant_delta', 'queue_changed')
        if first[-1]['type'] == 'queue_changed':
            assert first[-1]['pending'] == []
            first = await self.until('assistant_delta')
        assert answer(first), first
        return cid, answer(first)

    async def add(self, item, *, error=False):
        ids = [a['id'] for a in item['attachments']]
        await self.send('queue_add', **{**item, 'attachments': ids})
        # The direct acknowledgement and broadcast can race each other.
        got = {}
        needed = {'queue_ack'} if error else {'queue_ack', 'queue_changed'}
        while needed:
            event = (await self.until(*needed))[-1]
            got[event['type']] = event
            needed.remove(event['type'])
        ack = got['queue_ack']
        assert ack['id'] == item['id'] and bool(ack.get('message')) is error, ack
        return got.get('queue_changed')

    async def done(self, expected):
        events = await self.until('turn_done')
        assert not events[-1].get('stopped') and answer(events) == expected, events


async def steering(token, file):
    async with Socket(token) as owner, Socket(token) as peer:
        cid, prefix = await owner.start('@slow 0.05 first word*40 last')
        assert (await peer.open(cid))['running']
        revision = await peer.snapshot([])
        follow = entry('@say follow', attachments=[file])
        steer = entry('@say redirected', steer=True)
        for item, pending in [(follow, [follow]), (steer, [follow, steer])]:
            state = await peer.add(item)
            assert state['pending'] == pending and not state['paused'], state
            assert state['revision'] > revision, state
            revision = state['revision']
        # Read the owner's whole stream, including deltas received during adds.
        # Removal snapshots can precede or follow their corresponding promotion.
        events = []
        pending = [[follow], [follow, steer], [follow], []]
        revisions = []
        turns = []
        applied = []
        while len(turns) < 2 or pending:
            e = await owner.recv(8)
            kind = e['type']
            if kind == 'queue_changed':
                assert e['pending'] == pending.pop(0) and not e['paused'], e
                assert not revisions or e['revision'] > revisions[-1], e
                revisions.append(e['revision'])
            elif kind == 'queue_applied':
                item = [steer, follow][len(applied)]
                assert len(turns) == len(applied), e
                assert e['id'] == item['id'] and e['steer'] is item['steer'], e
                user(e['item'], item)
                applied.append(e)
                events.append(e)
            elif kind == 'turn_done':
                assert not e.get('stopped') and len(applied) == len(turns) + 1, e
                turns.append(events)
                events = []
            else:
                assert kind in ('activity', 'assistant_start', 'assistant_delta', 'thought'), e
                events.append(e)
        assert revisions[1] == revision, revisions
        first, second = turns
        boundary = first.index(applied[0])
        assert prefix + answer(first[:boundary]) == 'first ' + 'word ' * 40 + 'last', first
        assert answer(first[boundary:]) == 'redirected', first
        assert second[0] == applied[1] and any(e['type'] == 'activity' for e in second), second
        assert answer(second) == 'follow', second
        print('ok:   steering during final streaming regenerates before turn_done; follow-up starts separately')
    async with Socket(token) as replay:
        opened = await replay.open(cid)
        assert await replay.snapshot([]) == revisions[-1]
        users = [i for i in opened['items'] if i['type'] == 'user']
        assert len(users) == 3, users
        user(users[1], steer)
        user(users[2], follow)
        print('ok:   both promoted messages and the attachment replay exactly once')


async def queue_modes(client, token):
    url = '/api/settings/chat'
    defaults = dict(defaultSendMode='steer', steeringMode='all', followUpMode='one-at-a-time')
    alternate = dict(defaultSendMode='follow-up', steeringMode='one-at-a-time', followUpMode='all')
    assert (await client.get(url)).raise_for_status().json() == defaults
    for invalid in [{}, {'defaultSendMode': 'all'}, {'steeringMode': 'each'}, {'followUp': 'all'}]:
        assert (await client.patch(url, json=invalid)).status_code in (400, 422)
    await tool_boundary(client, token, alternate)
    await tool_boundary(client, token, defaults)
    patch = dict(defaultSendMode='interrupt')
    expected = {**defaults, **patch}
    assert (await client.patch(url, json=patch)).raise_for_status().json() == expected
    assert (await client.get(url)).raise_for_status().json() == expected
    await interrupt(token)
    assert (await client.patch(url, json=defaults)).raise_for_status().json() == defaults
    await interrupt(token)


async def interrupt(token):
    # The client resolves the default. The same explicit wire flag must also
    # override steer, and ordinary adds must stay ordinary under either default.
    async with Socket(token) as chat:
        cid, prefix = await chat.start('@slow 0.05 busy*300 stale')
        follow = [entry('@say first'), entry('@say second')]
        for i, item in enumerate(follow, 1):
            state = await chat.add(item)
            assert state['pending'] == follow[:i] and not state['paused'], state
        # A failed reservation must not cancel the live reply or pause the queue.
        invalid = entry('@say invalid', attachments=[{'id': str(uuid4())}])
        await chat.add({**invalid, 'interrupt': True}, error=True)
        await chat.until('assistant_delta')
        urgent = {**entry('@say urgent'), 'interrupt': True}
        await chat.send('queue_add', **urgent)

        # The direct ack can race the stop and promotion broadcasts.
        ack = None
        revision = state['revision']
        pending = state['pending']
        order = [{k: v for k, v in urgent.items() if k != 'interrupt'}, *follow]
        for item in [None, *order]:
            events = []
            applied = False
            while True:
                event = await chat.recv()
                kind = event['type']
                if kind == 'queue_ack':
                    assert ack is None and event['id'] == urgent['id'] and not event.get('message'), event
                    ack = event
                elif kind == 'queue_changed':
                    assert event['revision'] > revision and not event['paused'], event
                    revision = event['revision']
                    pending = event['pending']
                    if item is None:
                        assert pending == order, event
                elif kind == 'queue_applied':
                    assert item and not applied and event['id'] == item['id'] and not event['steer'], event
                    user(event['item'], item)
                    applied = True
                elif kind == 'turn_done':
                    assert bool(event.get('stopped')) == (item is None), event
                    break
                else:
                    assert kind in ('activity', 'assistant_start', 'assistant_delta', 'thought'), event
                    assert item is None or applied, event
                    events.append(event)
            if item is None:
                assert 'stale' not in prefix + answer(events), events
            else:
                assert applied and answer(events) == item['text'].removeprefix('@say '), events
        assert ack and pending == [], (ack, pending)

    async with Socket(token) as replay:
        opened = await replay.open(cid)
        assert not opened['running'] and await replay.snapshot([]) == revision
        users = [i for i in opened['items'] if i['type'] == 'user']
        assert len(users) == 4, users
        for actual, expected in zip(users[1:], order, strict=True):
            user(actual, expected)
        print('ok:   interrupt stops streaming, runs first and preserves both FIFO follow-ups exactly once')


async def tool_boundary(client, token, modes):
    async with Socket(token) as chat:
        await chat.open()
        await chat.snapshot([])
        await chat.send('user_message', text='@call ask_user {"questions": [{"type": "single", "question":"Pick?","options":["A","B"]}]} @say stale')
        while True:
            event = await chat.recv()
            assert event['type'] not in ('turn_done', 'error')
            if event['type'] == 'request':
                break
        steer = [entry('@say ' + text, steer=True) for text in 'ABC']
        follow = [entry('@say ' + text) for text in 'XY']
        pending = []
        for item in [steer[0], follow[0], steer[1], follow[1], steer[2]]:
            pending.append(item)
            assert (await chat.add(item))['pending'] == pending
        # Change modes while all messages are already queued, from another connection.
        for key, value in modes.items():
            (await client.patch('/api/settings/chat', json={key: value})).raise_for_status()
        assert (await client.get('/api/settings/chat')).json() == modes
        await chat.send('respond', request=event['id'], response={'type': 'answers', 'answers': [{'selected': [0]}]})
        expected = ['C' if modes['steeringMode'] == 'all' else 'ABC']
        expected += ['Y'] if modes['followUpMode'] == 'all' else ['X', 'Y']
        applied = []
        for index, text in enumerate(expected):
            events = []
            while True:
                e = await chat.recv()
                events.append(e)
                assert e['type'] not in ('error', 'queue_error', 'request'), e
                if e['type'] == 'queue_applied':
                    item = (steer + follow)[len(applied)]
                    assert e['id'] == item['id'] and e['steer'] is (index == 0), e
                    user(e['item'], item)
                    applied.append(e['id'])
                if e['type'] == 'turn_done':
                    break
            order = [e['type'] for e in events]
            if index == 0:
                assert order.index('tool_result') < order.index('queue_applied'), order
            assert order.index('queue_applied') < order.index('assistant_delta'), order
            assert answer(events) == text, events
        assert len(applied) == 5
        print('ok:   tool boundary, independent live queue modes, FIFO and separate events:', modes)


async def controls(token):
    async with Socket(token) as owner, Socket(token) as peer:
        cid, _ = await owner.start('@slow 0.05 busy*200')
        assert (await peer.open(cid))['running']
        revision = await peer.snapshot([])
        keep = entry('@say original')
        drop = entry('@say discarded')
        for item, pending in [(keep, [keep]), (drop, [keep, drop])]:
            state = await owner.add(item)
            revision = await peer.snapshot(pending, after=revision)
            assert state['revision'] == revision and state['pending'] == pending, state

        async def change(action, pending, paused=False, **fields):
            nonlocal revision
            await peer.send('queue_change', revision=revision, action=action, **fields)
            revision = await peer.snapshot(pending, paused, revision)
            assert await owner.snapshot(pending, paused) == revision

        stale = revision
        await change('move', [drop, keep], id=drop['id'], index=0)
        await owner.send('queue_change', revision=stale, action='remove', id=keep['id'])
        assert (await owner.until('queue_error'))[-1]['message']
        await change('remove', [keep], id=drop['id'])
        await peer.send('queue_change', revision=revision, action='begin_edit', id=keep['id'])
        assert (await peer.until('queue_editing'))[-1]['id'] == keep['id']
        await owner.send('queue_change', revision=revision, action='remove', id=keep['id'])
        assert (await owner.until('queue_error'))[-1]['message']
        keep = {**keep, 'text': '@say edited'}
        await change('edit', [keep], id=keep['id'], text=keep['text'])
        await change('pause', [keep], paused=True)
        await change('resume', [keep])
        steer = entry('@say interrupt')
        await owner.add(steer)
        revision = await peer.snapshot([keep, steer], after=revision)
        steer = {**steer, 'steer': True}
        await change('steer', [keep, steer], id=steer['id'])
        print('ok:   both sockets see controls; stale revision cannot remove an item')

        await peer.send('stop')
        needed = {'turn_done', 'queue_changed'}
        while needed:
            e = (await peer.until(*needed))[-1]
            needed.remove(e['type'])
            if e['type'] == 'turn_done':
                assert e['stopped'], e
            else:
                assert e['paused'] and e['revision'] > revision, e
                revision = e['revision']
                assert [i['id'] for i in e['pending']] == [keep['id'], steer['id']], e
                pending = e['pending']

    async with Socket(token) as chat:
        opened = await chat.open(cid)
        assert not opened['running'] and sum(i['type'] == 'user' for i in opened['items']) == 1
        assert await chat.snapshot(pending, True) == revision
        await chat.send('queue_change', revision=revision, action='remove', id=steer['id'])
        revision = await chat.snapshot([keep], True, revision)
        await chat.add(entry('@say invalid', attachments=[{'id': str(uuid4())}]), error=True)
        extra = entry('@say extra')
        state = await chat.add(extra)
        assert state['pending'] == [keep, extra] and state['paused'], state
        assert state['revision'] > revision, state
        await chat.send('queue_change', revision=state['revision'], action='resume')
        for item, remaining in [(keep, [extra]), (extra, [])]:
            promoted = changed = False
            while not (promoted and changed):
                events = await chat.until('queue_changed', 'queue_applied')
                e = events[-1]
                if not promoted:
                    assert len(events) == 1, events  # promotion precedes Activity
                if e['type'] == 'queue_changed':
                    assert not e['paused'] and e['revision'] > state['revision'], e
                    assert e['pending'] in (state['pending'], remaining), e
                    changed = e['pending'] == remaining
                    state = e
                else:
                    assert not promoted and e['id'] == item['id'] and not e['steer'], e
                    user(e['item'], item)
                    promoted = True
            await chat.done(item['text'].removeprefix('@say '))
        print('ok:   stop pauses pending work; reconnect, failed add, idle enqueue and FIFO resume')


async def reuse(client, token):
    # Seed two existing attachments in a single chat, one supplied by Unum.
    client.headers['authorization'] = f'Bearer {token}'
    png = base64.b64decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=')

    async def upload(name):
        r = await client.post('/api/attachments', params={'name': name}, content=png)
        return r.raise_for_status().json()

    async def until_done(socket):
        events = []
        while True:
            event = await socket.recv()
            assert event['type'] not in ('error', 'request'), event['type']
            events.append(event)
            if event['type'] == 'turn_done':
                return events

    async with Socket(token) as chat:
        await chat.open()
        await chat.snapshot([])
        image = await upload('old.png')
        await chat.send('user_message', attachments=[image['id']],
                        text='@call file_send {"files":[{"name":"result.txt","text":"reference-marker"}]} @say done')
        seed = await until_done(chat)
        cid = next(e['conversation']['id'] for e in seed if e['type'] == 'created')
        note = next(e['file'] for e in seed if e['type'] == 'assistant_attachment')
        fresh = await upload('new.png')
        files = [note, fresh, image]
        refs = [image['id'], note['id']]
        probe = '@say {{images}} {{attached}}'
        await chat.send('user_message', text=probe, attachments=[a['id'] for a in files], attachment_refs=refs)
        count, metadata = answer(await until_done(chat)).split(' ', 1)
        assert count == '2' and json.loads(metadata) == files, (count, metadata)
        print('ok:   ordered user and assistant references plus new upload reach the model with both images')
        before = (await client.get('/api/files')).raise_for_status().json()
        await chat.send('user_message', text='@slow 0.025 waiting*60')
        await chat.until('assistant_delta')
        item = entry(probe, attachments=[image, note])
        await chat.send('queue_add', **{**item, 'attachments':refs, 'attachment_refs':refs})
        events = await until_done(chat)
        assert any(e['type'] == 'queue_ack' and not e.get('message') for e in events)
        events = await until_done(chat)
        count, metadata = answer(events).split(' ', 1)
        assert count == '1' and json.loads(metadata) == [image, note], (count, metadata)
        after = (await client.get('/api/files')).raise_for_status().json()
        assert before == after, 'reusing a file must not create another transfer or change its expiry'
        print('ok:   queued references preserve metadata and send no new bytes or transfers')
    async with Socket(token) as reopened:
        items = (await reopened.open(cid))['items']
        assert [i for i in items if i['type']=='user'][-1]['attachments'] == [image, note]
        await reopened.snapshot([])
        await reopened.send('user_message', text='@call file_read ' + json.dumps({'id':note['id']}) + ' @say {{last}}')
        assert answer(await until_done(reopened)) == 'reference-marker'
        print('ok:   reopening and explicitly reading the referenced ID still returns the original')

        async def invoke(tool, args):
            await reopened.send('user_message', text=f'@call {tool} {json.dumps(args)} @say {{{{last}}}}')
            events = await until_done(reopened)
            assert not any(e['type'] == 'assistant_attachment' for e in events)
            return answer(events)

        before = (await client.get('/api/files')).raise_for_status().json()
        original = json.loads(await invoke('file_write', {'name':'sample.md', 'text':'# Title\nold'}))
        result = json.loads(await invoke('file_edit', {'id':original['id'], 'edits':[
            {'after_line':1,'text':'insert'}, {'start_line':2,'text':'new'}]}))
        assert result['id'] != original['id'] and result['lines'] == 3
        assert await invoke('file_read', {'id':original['id']}) == '# Title\nold'
        excerpt = await invoke('file_read', {'id':result['id'],'text':{'find':'new','context':1}})
        assert '2: insert\n3: new' in excerpt, excerpt
        assert before == (await client.get('/api/files')).raise_for_status().json()
        async with Socket(token) as elsewhere:
            await elsewhere.open()
            await elsewhere.snapshot([])
            await elsewhere.send('user_message', text='@call file_read ' + json.dumps({'id':original['id']}) + ' @say {{last}}')
            assert answer(await until_done(elsewhere)) == '# Title\nold', 'drafts are readable from another chat'
        batch = {'files':[{'id':result['id']}]}
        await reopened.send('user_message', text='@call file_send ' + json.dumps(batch) + ' @say done')
        sent = [e['file'] for e in await until_done(reopened) if e['type']=='assistant_attachment']
        assert [f['id'] for f in sent] == [result['id']], sent
        print('ok:   immutable file edits, numbered excerpts and exact draft publication')


async def worker_goal_isolation(token):
    from e2e import call, execute, script

    # Nested {{tools}} would expand in the parent, not the worker.
    create = {'objective': 'replace'}
    update = {'status': 'completed', 'reason': 'child'}
    probe = script(call('goal_get', {}), call('goal_control', {'action': 'clear'}),
                   execute('goal_get', {}), execute('goal_control', {'action': 'clear'}),
                   call('goal_create', create), call('goal_update', update),
                   execute('goal_create', create), execute('goal_update', update), '@say CHECK_TOOLS')
    for mode in ('subagent_run', 'subagent_spawn'):
        async with Socket(token) as chat:
            await chat.open()
            task = call(mode, {'tasks': [{'title': 'Check tool scope', 'task': probe}]})
            active = mode == 'subagent_spawn'
            if active:
                # Keep the foreground goal active until the worker has finished.
                await chat.send('execute_command', command=dict(name='goal', objective=script(
                    task, '@slow 0.1 waiting*150')))
            else:
                await chat.send('user_message', text=script(task, '@say done'))
            worker = None
            async with asyncio.timeout(12):
                while True:
                    event = await chat.recv()
                    kind = event['type']
                    assert kind != 'error', event
                    if kind == 'request':
                        await chat.send('respond', request=event['id'], response={'type': 'approve'})
                    elif kind == 'goal_changed' and event['goal']:
                        assert active and event['goal']['status'] == 'active', event
                    elif kind == 'subagent' and event['run']['status'] == 'completed':
                        worker = event['run']
                        if active:
                            await chat.send('execute_command', command={'name': 'goal_clear'})
                    elif kind == 'turn_done':
                        assert worker and bool(event.get('stopped')) == active, event
                        break
            tools = set(worker['result'].split(','))
            assert 'tool_search' in tools and not tools.intersection({'goal_create', 'goal_update', 'goal_get', 'goal_control'}), tools
            assert [a['ok'] for a in worker['activity']] == [False] * 8, worker['activity']
            assert all('TOOL_NOT_FOUND' in a['output'] for a in worker['activity'])
            print('ok:  ', mode, 'sees no goal schemas and cannot call goal tools directly or via wrapper')


async def goals(token):
    async def collect(chat, until='turn_done'):
        events = []
        while True:
            event = await chat.recv()
            assert event['type'] not in ('error', 'request', 'command_result'), event
            events.append(event)
            if event['type'] == until:
                return events

    async def start(chat, objective):
        await chat.send('execute_command', command=dict(name='goal', objective=objective))

    def changes(events):
        return [e['goal'] for e in events if e['type'] == 'goal_changed']

    schema = None

    def check_tools(events):
        nonlocal schema
        digest, names = answer(events).removesuffix('done').split(':', 1)
        assert len(digest) == 64
        if schema is None:
            schema = digest
        assert digest == schema, 'ordered tool schemas changed with goal state'
        names = names.split(',')
        assert sorted(n for n in names if n.startswith('goal_')) == [
            'goal_control', 'goal_create', 'goal_get', 'goal_update'], events

    report = '@call goal_update {"status":"completed","reason":"verified"}'

    async with Socket(token) as chat:
        await chat.open()
        await chat.send('user_message', text='@call goal_control {"action":"pause"} ' + report + ' @say {{schemas}}:{{tools}}')
        missing = await collect(chat)
        check_tools(missing)
        assert not changes(missing) and [e['ok'] for e in missing if e['type'] == 'tool_result'] == [False, False]
        await start(chat, '@call goal_control {"action":"pause"} @say should-not-run')
        paused = await collect(chat)
        assert changes(paused)[-1]['status'] == 'paused' and paused[-1]['stopped'], paused
        assert not answer(paused)
        await chat.send('user_message', text='@call goal_get {} @say {{last}}')
        assert json.loads(answer(await collect(chat)))['status'] == 'paused'
        await chat.send('user_message', text='@call goal_control {"action":"resume"} '
                        '@call goal_update {"status":"completed","reason":"verified"} @say done')
        resumed = await collect(chat)
        assert [g['status'] for g in changes(resumed)] == ['active', 'completed'], resumed
        await chat.send('user_message', text='@call goal_control {"action":"resume"} @say rejected')
        invalid = await collect(chat)
        assert [e['ok'] for e in invalid if e['type'] == 'tool_result'] == [False]
        await chat.send('user_message', text='@call goal_control {"action":"clear"} @call goal_get {} @say {{last}}')
        cleared = await collect(chat)
        assert changes(cleared) == [None] and answer(cleared) == 'null', cleared
        print('ok:   goal_get and automatic pause/resume/clear without approval; invalid resume rejected')

    async with Socket(token) as chat:
        from e2e import call, calls, script

        await chat.open()
        await start(chat, '@call goal_control {"action":"pause"} @say should-not-run')
        paused = changes(await collect(chat))[-1]
        assert paused['status'] == 'paused', paused
        # Finish the foreground reply before the worker delivers its report.
        # The fixture waits for a turn boundary instead of racing a one-second sleep.
        task = '@slow 0 waiting CHECK_IDLE_GOAL'
        spawn = call('subagent_spawn', {'tasks': [{'title': 'Idle goal', 'task': task}]})
        await chat.send('user_message', text=script(spawn, '@say {{schemas}}:{{tools}}'))
        foreground = await collect(chat)
        check_tools(foreground)
        assert not changes(foreground)
        assert not any(e['type'] == 'subagent' and e['run']['status'] == 'completed' for e in foreground)
        # main() verified this fixture port with require_mock_url before setup.
        async with httpx.AsyncClient(trust_env=False, timeout=5) as local:
            release = await local.post(f"http://127.0.0.1:{os.environ['MOCK_LLM_PORT']}/fixture/foreground-done")
            assert release.raise_for_status().json() == {'released': True}
        resumed = await collect(chat)
        assert any(e['type'] == 'subagent' and e['run']['status'] == 'completed' for e in resumed), resumed
        assert not any(e['type'] == 'queue_applied' for e in resumed), resumed
        assert calls(resumed) == ['goal_control'], resumed
        assert [e['ok'] for e in resumed if e['type'] == 'tool_result'] == [True], resumed
        assert [(g['id'], g['status'], g['objective']) for g in changes(resumed)] == [
            (paused['id'], 'paused', schema)], resumed
        check_tools(resumed)
        print('ok:   idle worker completion preserves foreground goal schemas and edits the paused goal')

    async with Socket(token) as chat:
        await chat.open()
        finish = '@call goal_update {"status":"completed","reason":"verified"} @say done'
        await start(chat, '@call goal_control {"action":"edit","objective":"Second"} '
                    '@call goal_control {"action":"pause"} @say should-not-run')
        edited = await collect(chat)
        assert [(g['objective'], g['status']) for g in changes(edited)][1:] == [
            ('Second', 'active'), ('Second', 'paused')], edited
        await chat.send('user_message', text='@call goal_control {"action":"edit","objective":"Third"} @say kept')
        kept = await collect(chat)
        assert [(g['objective'], g['status']) for g in changes(kept)] == [('Third', 'paused')], kept
        assert answer(kept) == 'kept', kept
        await chat.send('user_message', text='@call goal_create {"objective":"Rejected"} ' + report + ' @say {{schemas}}:{{tools}}')
        paused = await collect(chat)
        check_tools(paused)
        assert [e['ok'] for e in paused if e['type'] == 'tool_result'] == [False, False], paused
        assert not changes(paused), paused
        await chat.send('user_message', text='@call goal_control '
                        '{"action":"edit","objective":"Fourth","resume":true} ' + finish)
        resumed = await collect(chat)
        assert [(g['objective'], g['status']) for g in changes(resumed)] == [
            ('Fourth', 'active'), ('Fourth', 'completed')], resumed
        await chat.send('user_message', text='@call goal_control {"action":"edit","objective":"Fifth"} @say rejected')
        invalid = await collect(chat)
        assert not changes(invalid) and [e['ok'] for e in invalid if e['type'] == 'tool_result'] == [False]
        print('ok:   goal edits keep the turn running, resume only on request and reject completed goals')

    async with Socket(token) as chat:
        await chat.open()
        await chat.send('user_message', text='@say {{schemas}}:{{tools}}')
        ordinary = await collect(chat)
        check_tools(ordinary)
        assert not changes(ordinary)
        cid = next(e['conversation']['id'] for e in ordinary if e['type'] == 'created')
        async with Socket(token) as peer:
            assert (await peer.open(cid)).get('goal') is None
            await peer.snapshot([])
            script = ('@call goal_create {"objective":"Verify release"} '
                      '@call goal_create {"objective":"Replacement"} @say {{schemas}}:{{tools}} ' + report + ' @say done')
            await chat.send('user_message', text=script)
            event = changes(await collect(peer, 'goal_changed'))[-1]
            assert event['status'] == 'active' and event['objective'] == 'Verify release', event
            events = await collect(chat)
            assert [e['ok'] for e in events if e['type'] == 'tool_result'] == [True, False, True], events
            check_tools(events)
            assert [(g['status'], g['continuations']) for g in changes(events)] == [
                ('active', 0), ('active', 1), ('completed', 1)]
            assert changes(events)[-1]['objective'] == 'Verify release'
        async with Socket(token) as peer:
            opened = await peer.open(cid)
            assert opened['goal'] == changes(events)[-1]
            assert [i['text'] for i in opened['items'] if i['type'] == 'user'] == ['@say {{schemas}}:{{tools}}', script]
        await chat.send('user_message', text='@say {{schemas}}:{{tools}}')
        available = await collect(chat)
        check_tools(available)
        assert not changes(available)
        await chat.send('user_message', text='@call goal_create {"objective":"Replacement"} ' + report + ' @say done')
        replaced = changes(await collect(chat))
        assert [(g['objective'], g['status']) for g in replaced] == [
            ('Replacement', 'active'), ('Replacement', 'completed')], replaced
        assert replaced[0]['continuations'] == 0 and not replaced[0].get('reason')
        assert replaced[0]['id'] != opened['goal']['id']
        print('ok:   agent keeps goal tools stable, protects unfinished goals and replaces completed goals')

    async with Socket(token) as chat:
        await chat.open()
        objective = '@say partial ' + report + ' @say done'
        await start(chat, objective)
        events = await collect(chat)
        cid = next(e['conversation']['id'] for e in events if e['type'] == 'created')
        assert answer(events) == 'partialdone', events
        states = changes(events)
        assert [(g['status'], g['continuations']) for g in states] == [
            ('active', 0), ('active', 1), ('completed', 1)], states
        async with Socket(token) as peer:
            opened = await peer.open(cid)
            assert opened['goal'] == states[-1] and opened['goal']['reason'] == 'verified'
            assert [i['text'] for i in opened['items'] if i['type'] == 'user'] == [objective]
        await chat.send('user_message', text='@say {{schemas}}:{{tools}}')
        check_tools(await collect(chat))
        print('ok:   goal continuation, explicit completion, clean transcript and stable goal tools')

        await start(chat, report + ' @call time_now {} @say again '
                    '@call goal_update {"status":"blocked","reason":"dependency"} @say blocked')
        state = changes(await collect(chat))[-1]
        assert state['status'] == 'blocked' and state['reason'] == 'dependency', state
        await chat.send('user_message', text='@call goal_create {"objective":"Unauthorized"} @say {{schemas}}:{{tools}}')
        rejected = await collect(chat)
        check_tools(rejected)
        assert not changes(rejected)
        assert [e['ok'] for e in rejected if e['type'] == 'tool_result'] == [False]
        replacement = dict(name='goal', objective='@say x ' * 21 + report + ' @say done')
        for attempt in (replacement, dict(replacement, replace_goal=dict(state, id=str(uuid4())))):
            await chat.send('execute_command', command=attempt)
            await chat.until('error')
        await chat.send('execute_command', command=dict(replacement, replace_goal=state))
        events = await collect(chat)
        state = changes(events)[-1]
        assert answer(events) == 'x' * 21 + 'done', events
        assert state['status'] == 'completed' and state['continuations'] == 21, state
        await chat.send('execute_command', command=dict(name='goal_clear'))
        await collect(chat, 'goal_changed')
        print('ok:   more tools invalidate completion, blocked and 21 uninterrupted plain replies')

        await start(chat, '@slow 0.05 start word*50')
        await collect(chat, 'assistant_delta')
        await chat.send('execute_command', command=dict(name='goal_pause'))
        events = await collect(chat)
        assert changes(events)[-1]['status'] == 'paused' and events[-1]['stopped'], events
        await chat.send('execute_command', command=dict(name='goal_resume'))
        assert changes(await collect(chat, 'goal_changed'))[-1]['status'] == 'active'
        await chat.send('execute_command', command=dict(name='goal_clear'))
        assert changes(await collect(chat))[-1] is None
        print('ok:   pause during streaming, resume and clear')


async def main():
    async with httpx.AsyncClient(base_url=BASE) as client:
        defaults = (await client.get('/api/status')).raise_for_status().json()['llm_defaults']
        require_mock_url(defaults['base_url'])
        if defaults['model'] != 'mock-model':
            raise RuntimeError('queue tests require the isolated mock LLM fixture')
        checked = await client.post('/api/llm/connections/check', json={
            'setup': {'setup_code': CODE}, 'connection': {'kind': 'server'}})
        setup = await client.post('/api/setup', json={
            'email': 'admin@localhost.invalid', 'setup_code': CODE, 'password': PASSWORD, 'device_name': 'queue',
            'connection': dict(draft_id=checked.raise_for_status().json()['draft_id'], default_model='mock-model'),
        })
        token = setup.raise_for_status().json()['token']
        upload = await client.post('/api/attachments?name=queued.txt', content=b'queue fixture',
                                   headers={'authorization': f'Bearer {token}'})
        file = upload.raise_for_status().json()
        async with asyncio.timeout(30):
            await reuse(client, token)
            await queue_modes(client, token)
    async with asyncio.timeout(40):
        await steering(token, file)
        await controls(token)
        await goals(token)
        await worker_goal_isolation(token)


if __name__ == '__main__':
    asyncio.run(main())
