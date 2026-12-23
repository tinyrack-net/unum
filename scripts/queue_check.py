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


async def tool_boundary(token):
    async with Socket(token) as chat:
        await chat.open()
        await chat.snapshot([])
        await chat.send('user_message', text='@call ask_user {"question":"Pick?","options":["A","B"]} @say stale')
        while True:
            event = await chat.recv()
            assert event['type'] not in ('turn_done', 'error')
            if event['type'] == 'request':
                break
        item = entry('@say updated', steer=True)
        state = await chat.add(item)
        assert state['pending'] == [item]
        await chat.send('respond', request=event['id'], response={'type': 'choose', 'option': 0})
        events = []
        while True:
            e = await chat.recv()
            events.append(e)
            if e['type'] == 'turn_done':
                break
        order = [e['type'] for e in events]
        assert order.index('tool_result') < order.index('queue_applied') < order.index('assistant_delta'), order
        assert answer(events) == 'updated', events
        print('ok:   steering waits for a user choice and its committed tool result')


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


async def main():
    async with httpx.AsyncClient(base_url=BASE) as client:
        defaults = (await client.get('/api/status')).raise_for_status().json()['llm_defaults']
        mock = f"http://host.docker.internal:{os.environ['MOCK_LLM_PORT']}/v1"
        if defaults['base_url'] != mock or defaults['model'] != 'mock-model':
            raise RuntimeError('queue tests require the isolated mock LLM fixture')
        setup = await client.post('/api/setup', json={
            'setup_code': CODE, 'password': PASSWORD, 'device_name': 'queue', 'use_server_key': True,
            'provider': dict(name='Mock', preset='bifrost', base_url=mock, model='mock-model'),
        })
        token = setup.raise_for_status().json()['token']
        upload = await client.post('/api/attachments?name=queued.txt', content=b'queue fixture',
                                   headers={'authorization': f'Bearer {token}'})
        file = upload.raise_for_status().json()
        async with asyncio.timeout(30):
            await reuse(client, token)
    async with asyncio.timeout(40):
        await steering(token, file)
        await tool_boundary(token)
        await controls(token)


if __name__ == '__main__':
    asyncio.run(main())
