"""Two halves of scripts/test external. Only synthetic data on its reserved stack."""
import asyncio
import json
import os
from pathlib import Path
import re
import sys

import httpx
from websockets.asyncio.client import connect


LONG = '@count 1 600 0.1'


def write(title, then):
    args = {'name': 'notes_write', 'arguments': {'title': title, 'content': title}}
    return '@call tool_execute ' + json.dumps(args) + '\n' + then


async def send(ws, kind, **fields):
    await ws.send(json.dumps(dict(type=kind, **fields)))


async def until(ws, kind, **match):
    async with asyncio.timeout(10):
        while True:
            e = json.loads(await ws.recv())
            if e['type'] == kind and all(e.get(k) == v for k, v in match.items()):
                return e
            assert e['type'] not in ('error', 'queue_applied', 'turn_done'), e
            if e['type'] == 'tool_result':
                assert e['ok'], e


def check(snapshot, ids, statuses, approvals, replies=None):
    items = snapshot['items']
    runs = [i['run'] for i in items if i['type'] == 'subagent']
    assert len(runs) == len(ids) and {r['task']['title']: r['id'] for r in runs} == ids, runs
    assert {r['task']['title']: r['status'] for r in runs} == statuses, runs
    requests = [i for i in items if i['type'] == 'request']
    assert len(requests) == len(approvals), requests
    assert {r['id']: r['state']['state'] for r in requests} == approvals, requests
    if replies is not None:
        assert not snapshot['running']
        assert [i['text'] for i in items if i['type'] == 'assistant'] == replies, items


class Probe:
    def __init__(self, base, client):
        self.ws = base.replace('http:', 'ws:') + '/ws'
        self.client = client

    def socket(self, path='?compact_runs=true'):
        return connect(self.ws + path, additional_headers={'Authorization': self.client.headers['Authorization']})

    async def snapshot(self, cid):
        async with self.socket() as ws:
            await send(ws, 'open', id=cid)
            return await until(ws, 'opened')

    async def fork_file(self):
        upload = await self.client.post('/api/attachments?name=shared.txt', content=b'shared')
        fid = upload.raise_for_status().json()['id']
        async with self.socket() as ws:
            await send(ws, 'open')
            await until(ws, 'opened')
            await send(ws, 'user_message', text='@say hello', attachments=[fid])
            cid = (await until(ws, 'created'))['conversation']['id']
            await until(ws, 'turn_done')
        result = await self.client.post(f'/api/conversations/{cid}/branch', json={'turn': 0, 'regenerate': False})
        fork = result.raise_for_status().json()['id']
        assert (await self.snapshot(fork))['items'][0]['attachments'][0]['id'] == fid
        (await self.client.post(f'/api/conversations/{cid}/archive')).raise_for_status()
        (await self.client.delete(f'/api/conversations/{cid}')).raise_for_status()
        return fork, fid

    async def verify_fork(self, fork, fid):
        async with self.socket() as ws:
            await send(ws, 'open', id=fork)
            await until(ws, 'opened')
            await send(ws, 'user_message', text='@call file_read ' + json.dumps({'id': fid}) + '\n@say done')
            assert 'shared' in (await until(ws, 'tool_result', ok=True))['output']
            await until(ws, 'turn_done')
        timeline = (await self.client.get('/api/files')).raise_for_status().json()
        assert len([t for t in timeline['transfers'] if t['file']['id'] == fid]) == 1

    async def spawn(self, tasks, foreground='@say parent'):
        batch = {'tasks': [{'title': k, 'task': v} for k, v in tasks.items()]}
        async with self.socket() as ws:
            await send(ws, 'open')
            await until(ws, 'opened')
            await send(ws, 'user_message', text='@call subagent_spawn ' + json.dumps(batch) + '\n' + foreground)
            cid = (await until(ws, 'created'))['conversation']['id']
            runs = (await until(ws, 'subagent_batch'))['runs']
            ids = {r['task']['title']: r['id'] for r in runs}
            assert ids.keys() == tasks.keys(), runs
            # Lose the connection even before the receipt/approval is delivered.
            ws.transport.abort()
        async with asyncio.timeout(12):
            while True:
                s = await self.snapshot(cid)
                approvals = {i['request']['arguments']['title']: i['id'] for i in s['items']
                             if i['type'] == 'request' and i['request']['tool'] == 'notes_write'}
                if approvals.keys() == ids.keys() and s['running'] == (foreground == LONG):
                    break
                await asyncio.sleep(.08)
        check(s, ids, dict.fromkeys(ids, 'waiting_for_approval'), dict.fromkeys(approvals.values(), 'pending'))
        return cid, ids, approvals

    async def inspect(self, cid, rid, progress=False):
        async with self.socket(f'/subagents/{cid}/{rid}') as ws:
            async with asyncio.timeout(10):
                while True:
                    r = json.loads(await ws.recv())
                    assert r['id'] == rid, r
                    if not progress or r.get('response'):
                        ws.transport.abort()
                        return r

    async def notes(self, expected):
        result = (await self.client.post('/api/notes/search', json={'query': 'Recovery'})).raise_for_status().json()
        assert sorted(n['title'] for n in result['results']) == sorted(expected), result
        for n in result['results']:
            note = (await self.client.get('/api/notes/' + n['id'])).raise_for_status().json()
            assert note['revision'] == 1 and note['content'] == n['title'], note

    async def stop(self):
        cid, ids, req = await self.spawn({k: write(k, '@say kept') for k in ('RecoveryKeep', 'RecoveryCancel')}, LONG)
        keep, cancel = req['RecoveryKeep'], req['RecoveryCancel']
        async with self.socket() as ws:
            await send(ws, 'open', id=cid)
            assert (await until(ws, 'opened'))['running']
            await send(ws, 'stop')
            assert (await until(ws, 'turn_done'))['stopped']
            check(await self.snapshot(cid), ids, dict.fromkeys(ids, 'waiting_for_approval'),
                  {keep: 'pending', cancel: 'pending'})
            path = '/api/subagents/' + ids['RecoveryCancel'] + '/stop'
            assert (await self.client.post(path)).raise_for_status().json() is True
            assert (await until(ws, 'request_updated', id=cancel))['state']['state'] == 'cancelled'
            await send(ws, 'respond', request=keep, response={'type': 'approve'})
            while True:
                run = (await until(ws, 'subagent'))['run']
                if run['id'] == ids['RecoveryKeep'] and run['status'] == 'completed':
                    break
        await self.notes(['RecoveryKeep'])
        print('Foreground stop leaves both approvals; HTTP cancel drops one; sibling writes once.')
        return cid, ids, req

    async def failure(self):
        name = 'RecoveryFail'
        cid, ids, req = await self.spawn({name: write(name, '@fail 400 synthetic-failure')})
        async with self.socket() as ws:
            await send(ws, 'open', id=cid)
            await until(ws, 'opened')
            await send(ws, 'respond', request=req[name], response={'type': 'approve'})
            await until(ws, 'turn_done')
        check(await self.snapshot(cid), ids, {name: 'failed'}, {req[name]: 'approved'}, ['parent', 'mock: no script'])
        run = await self.inspect(cid, ids[name])
        assert '400' in run['result'] and run['finished_at'], run
        print('Child model failure produces one idle continuation.')
        return cid, ids, req

    async def crash(self):
        name = 'RecoveryStream'
        cid, ids, req = await self.spawn({k: write(k, LONG) for k in (name, 'RecoveryWait')})
        async with self.socket() as ws:
            await send(ws, 'open', id=cid)
            await until(ws, 'opened')
            await send(ws, 'respond', request=req[name], response={'type': 'approve'})
            first = await self.inspect(cid, ids[name], progress=True)
            ws.transport.abort()
        async with self.socket(f'/subagents/{cid}/{ids[name]}') as inspector:
            async with asyncio.timeout(8):
                while True:
                    current = json.loads(await inspector.recv())
                    assert current['status'] == 'running' and current['response'].startswith(first['response']), current
                    if current['response'] != first['response']:
                        break
        check(await self.snapshot(cid), ids, {name: 'running', 'RecoveryWait': 'waiting_for_approval'},
              {req[name]: 'approved', req['RecoveryWait']: 'pending'}, ['parent'])
        await self.notes(['RecoveryKeep', 'RecoveryFail', name])
        print('Reconnected to increasing progress and pending approval. Ready for SIGKILL.')
        return cid, ids, req

    async def restore(self, stopped, failure, crash):
        cid, ids, req = crash
        approvals = {req['RecoveryStream']: 'approved', req['RecoveryWait']: 'cancelled'}
        s = await self.snapshot(cid)
        check(s, ids, dict.fromkeys(ids, 'interrupted'), approvals, ['parent'])
        assert not any(i['type'] == 'error' for i in s['items']), s
        for rid in ids.values():
            run = await self.inspect(cid, rid)
            assert run['status'] == 'interrupted' and run['finished_at'], run
        cid, ids, req = failure
        check(await self.snapshot(cid), ids, {'RecoveryFail': 'failed'}, {req['RecoveryFail']: 'approved'},
              ['parent', 'mock: no script'])
        cid, ids, req = stopped
        statuses = {'RecoveryKeep': 'completed', 'RecoveryCancel': 'cancelled'}
        approvals = {req['RecoveryKeep']: 'approved', req['RecoveryCancel']: 'cancelled'}
        s = await self.snapshot(cid)
        check(s, ids, statuses, approvals)
        assert not s['running']
        before = [i['text'] for i in s['items'] if i['type'] == 'assistant']
        assert 'mock: no script' not in before
        async with self.socket() as ws:
            await send(ws, 'open', id=cid)
            await until(ws, 'opened')
            for text in ('resume', 'again'):
                await send(ws, 'user_message', text='@say ' + text)
                await until(ws, 'turn_done')
        check(await self.snapshot(cid), ids, statuses, approvals, before + ['resume', 'mock: no script', 'again'])
        await self.notes(['RecoveryKeep', 'RecoveryFail', 'RecoveryStream'])
        print('Restored: two interrupted workers, zero orphan approvals, one held report consumed once, no replay.')


async def main():
    base, phase, manifest = sys.argv[1:]
    assert re.fullmatch(r'unum-[0-9a-f]{12}-[0-9a-f]{16}-\d+', os.environ['STACK'])
    assert re.fullmatch(r'http://127\.0\.0\.1:\d+', base)
    path = Path(manifest)
    async with httpx.AsyncClient(base_url=base, trust_env=False,
                                 headers={'Authorization': 'Bearer ' + sys.stdin.read()}) as client:
        probe = Probe(base, client)
        if phase == 'before':
            url = '/api/settings/policy'
            policy = (await client.get(url)).raise_for_status().json()
            policy.update(mode='smart', rules={'notes_write': 'ask', 'subagent_run': 'auto'})
            (await client.put(url, json=policy)).raise_for_status()
            path.write_text(json.dumps([await probe.fork_file(), await probe.stop(), await probe.failure(), await probe.crash()]))
        else:
            assert phase == 'after'
            fork, *runs = json.loads(path.read_text())
            await probe.restore(*runs)
            await probe.verify_fork(*fork)


if __name__ == '__main__':
    asyncio.run(main())
