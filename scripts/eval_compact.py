# /// script
# requires-python = ">=3.11"
# dependencies = ["httpx>=0.27", "websockets>=13"]
# ///
"""Disposable Compact protocol smoke (default) or billable Bifrost evaluation."""
import argparse
import asyncio
import json
import os
from pathlib import Path
import secrets
import shutil
import socket
import subprocess
import tempfile
import threading
import time

import httpx
import websockets

import mock_llm

ROOT = Path(__file__).resolve().parents[1]
MODEL = 'opencode-go/deepseek-v4.1-flash'
SCENARIOS = {
    'chat': ('주말 모임 이름은 달빛산책, 장소는 솔빛공원. 토요일 대신 일요일로 바꿨어. 도시락은 각자준비.',
             '모임 이름, 장소, 최종 요일, 도시락 준비 방식',
             ['달빛산책', '솔빛공원', '일요일', '각자준비'], '토요일'),
    'coding': ('PAY-2841 경로는 src/payment/retry.rs. 배포 금지(NO_DEPLOY). 재현 테스트 완료. '
               'REDIS_LOCK 폐기 후 DB_TX로 변경. 다음 작업은 TEST_32.',
               '티켓 번호, 파일 경로, 배포 제한 코드, 최종 결정 코드, 남은 테스트 코드',
               ['PAY-2841', 'src/payment/retry.rs', 'NO_DEPLOY', 'DB_TX', 'TEST_32'], 'REDIS_LOCK'),
    'tools': ('첨부 검수 AUDIT-73. 대상은 old.csv 대신 ledger.csv. 파일 변경 금지(READ_ONLY). '
              '미첨부 시 상태 코드는 WAIT_UPLOAD.',
              '검수 번호, 최종 대상 파일명, 제한 코드, 현재 첨부 상태 코드',
              ['AUDIT-73', 'ledger.csv', 'READ_ONLY', 'WAIT_UPLOAD'], 'old.csv'),
}


class ServerError(Exception):
    pass


class ProviderError(Exception):
    pass


def check_error(message):
    # Never echo provider payloads, URLs, tool arguments or exception messages.
    for label in ('429', '503', 'Model context exceeded', 'timeout', 'timed out',
                  'Invalid or empty compaction response', 'LLM response was truncated', 'LLM'):
        if label in message:
            raise ProviderError(label)
    for label in ('Compaction made no progress', 'No room for a summary',
                  'Compaction depth limit reached', 'Latest message exceeds'):
        if label in message:
            raise ServerError(label)
    raise ServerError('server_error')


async def evaluate(base, code, model, args):
    async with httpx.AsyncClient(base_url=base + '/api/', trust_env=False) as c:
        for _ in range(100):
            try:
                (await c.get('status')).raise_for_status()
                break
            except httpx.ConnectError:
                await asyncio.sleep(.1)
        else:
            raise RuntimeError('local server did not start')
        checked = await c.post('llm/connections/check', json=dict(setup=dict(setup_code=code),
                                                                  connection=dict(kind='server')))
        data = dict(email='admin@localhost.invalid', setup_code=code, password=secrets.token_hex(), device_name='compact-eval',
                    connection=dict(draft_id=checked.raise_for_status().json()['draft_id'], default_model=model))
        token = (await c.post('setup', json=data)).raise_for_status().json()['token']
        c.headers['Authorization'] = 'Bearer ' + token
        provider = (await c.get('settings/providers')).raise_for_status().json()['default_model']['provider']
        policy = (await c.get('settings/policy')).raise_for_status().json()
        policy['rules'] = {'*': 'deny'}
        if args.scenario == 'tools':
            policy['rules']['file_list'] = 'auto'
        (await c.put('settings/policy', json=policy)).raise_for_status()
    url = base.replace('http:', 'ws:') + '/ws?token=' + token
    ok = True
    for run in range(1, args.repeat + 1):
        result = dict(run=run, scenario=args.scenario, system='failed', provider='unknown',
                      quality='not_scored', issues=[], checkpoints=[], file_lists=0)
        try:
            async with websockets.connect(url, max_size=None) as ws:
                await exercise(ws, provider, model, args, result)
            result.update(system='passed', provider='ok')
            if args.live:
                result['quality'] = 'failed' if result['issues'] else 'passed'
        except ProviderError as exc:
            result.update(system='incomplete', provider=str(exc))
        except ServerError as exc:
            result['error'] = str(exc)
        except Exception as exc:
            result['error'] = type(exc).__name__
        print(json.dumps(result, ensure_ascii=False), flush=True)
        ok &= result['system'] == 'passed' and not result['issues']
    return ok


async def exercise(ws, provider, model, args, result):
    seed, question, facts, stale = SCENARIOS[args.scenario]
    tools = args.scenario == 'tools'
    instruction = ('먼저 file_list를 conversation_id=current로 정확히 한 번 호출해 이 채팅의 첨부를 확인해. 다른 도구 금지. '
                   if tools else '도구 사용 금지. ')
    probe = f'{question}를 원문 그대로 출력해. 폐기된 값은 제외해.'
    await ws.send(json.dumps(dict(type='open')))
    assert json.loads(await asyncio.wait_for(ws.recv(), 10))['type'] == 'opened'
    covered = 0

    def score(target, text):
        if args.live:
            missing = [f for f in facts if f not in text]
            obsolete = target == 'answer' and stale in text
            if missing or obsolete:
                result['issues'].append(dict(stage=result['stage'], target=target,
                                             missing=missing, stale=obsolete))

    async def turn(stage, window, text=None, expected=None):
        nonlocal covered
        result['stage'] = stage
        selection = dict(mode='pinned', provider=provider, model=model, context_window=window)
        if text is None:
            req = dict(type='execute_command', command=dict(name='compact', instructions='최신 결정과 식별자 유지'))
        else:
            prompt = instruction + text if text == probe else text + '\n' + instruction + 'OK만 답해.'
            if not args.live:
                prompt += (' @call file_list {"conversation_id":"current"}' if tools else '') + ' @say OK'
            req = dict(type='user_message', text=prompt)
        start = time.monotonic()
        await ws.send(json.dumps(dict(req, selection=selection)))
        events, answer, calls, results = [], '', [], []
        async with asyncio.timeout(300):
            while True:
                e = json.loads(await ws.recv())
                kind = e['type']
                if kind == 'error':
                    check_error(e.get('message', ''))
                elif kind == 'tool_call':
                    assert tools and text is not None and e['name'] == 'file_list' and e['arguments'] == {'conversation_id':'current'}
                    calls.append(e['id'])
                elif kind == 'tool_result':
                    assert e['id'] in calls and e['ok'] and json.loads(e['output'])['files'] == []
                    results.append(e['id'])
                elif kind in ('compacted', 'context_usage'):
                    events.append(e)
                elif kind == 'assistant_start':
                    answer = ''
                elif kind == 'assistant_delta':
                    answer += e['text']
                elif kind == 'turn_done':
                    break
        assert calls == results and bool(answer.strip()) == (text is not None)
        result['file_lists'] += len(results)
        if tools and text is not None and len(results) != 1:
            result['issues'].append(dict(stage=stage, file_lists=len(results)))
        if text == probe:
            score('answer', answer)
        markers = [(i, e['checkpoint']) for i, e in enumerate(events) if e['type'] == 'compacted']
        assert [m['trigger'] for _, m in markers] == ([expected] if expected else [])
        for i, m in markers:
            assert 0 < i < len(events) - 1
            before, after = events[i-1]['usage'], events[i+1]['usage']
            total = after['fixed'] + after['history']
            result['checkpoints'].append(dict(stage=stage, trigger=expected, window=after['window'],
                covered=m['covered_until'], before=m['before'], history=after['history'], fixed=after['fixed'],
                total=total, limit=after['fixed'] + after['budget'], seconds=round(time.monotonic()-start, 2)))
            assert before['model'] == after['model'] == m['model'] == model
            assert before['window'] == after['window'] == window and after['fixed'] > 0
            assert before['history'] == m['before'] > m['after'] == after['history'] >= after['summary'] > 0
            assert after['history'] < after['budget'] and m['covered_until'] > covered and m['summary'].strip()
            covered = m['covered_until']
            score('summary', m['summary'])
        assert any(e.get('usage', {}).get('window') == window for e in events)

    # Synthetic background varies across scenarios. Never read a user's workspace.
    line = {
        'chat': '준비 기록 {i}: 참가 인원과 물품 수량을 확인했다.\n',
        'coding': 'fn retry_{i}(attempt: u32) -> bool {{ attempt < 3 }} // test case {i}: ok\n',
        'tools': '{{"record":{i},"action":"inspect","rows":12,"status":"verified"}}\n',
    }[args.scenario]
    background = ''.join(line.format(i=j) for j in range(2100))
    await turn('seed', 131072, '합성 기억 평가. ' + seed + ' 참고용 과거 기록:\n' + background)
    await turn('auto', 32768, probe, 'auto')
    for i in range(1, args.manual + 1):
        await turn(f'append-{i}', 32768, f'추가 기록 {i}. ' + ' log' * 1800)
        await turn(f'manual-{i}', 32768, expected='manual')
    await turn('16K', 16384, probe)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--live', action='store_true', help='billable: BIFROST_BASE_URL + BIFROST_DEV_API_KEY or deploy/.env')
    parser.add_argument('--scenario', choices=SCENARIOS, default='coding')
    parser.add_argument('--repeat', type=int, choices=range(1, 11), default=1)
    parser.add_argument('--manual', type=int, choices=range(1, 31), default=1)
    args = parser.parse_args()
    if not __debug__:
        parser.error('requires assertions')
    server = None
    if args.live and os.getenv('BIFROST_DEV_API_KEY') and os.getenv('BIFROST_BASE_URL'):
        if not os.environ['BIFROST_BASE_URL'].startswith('https://'):
            parser.error('expected HTTPS Bifrost endpoint')
        llm = dict(LLM_BASE_URL=os.environ['BIFROST_BASE_URL'],
                   LLM_API_KEY=os.environ['BIFROST_DEV_API_KEY'], LLM_MODEL=MODEL)
    elif args.live:
        path = ROOT / 'deploy/.env'
        if not path.is_file():
            parser.error('missing deploy/.env')
        llm = dict(line.strip().split('=', 1) for line in path.read_text().splitlines()
                   if line.startswith(('LLM_BASE_URL=', 'LLM_API_KEY=', 'LLM_MODEL=')))
        if not (llm.get('LLM_MODEL') == MODEL and llm.get('LLM_API_KEY') and
                llm.get('LLM_BASE_URL', '').startswith('https://')):
            parser.error('expected HTTPS Bifrost settings and ' + MODEL)
    else:
        server = mock_llm.Server(('127.0.0.1', 0), mock_llm.Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        llm = dict(LLM_BASE_URL=f'http://127.0.0.1:{server.server_port}/v1',
                   LLM_API_KEY='mock', LLM_MODEL='mock-model')
    print('LIVE' if args.live else 'MOCK (protocol only)', llm['LLM_MODEL'], flush=True)
    with tempfile.TemporaryDirectory() as tmp:
        with socket.socket() as sock:
            sock.bind(('127.0.0.1', 0))
            addr = f'127.0.0.1:{sock.getsockname()[1]}'
        code = secrets.token_hex(12)
        env = dict(PATH=os.environ['PATH'], CORE_DATA_DIR=tmp, CORE_LISTEN=addr,
                   CORE_SETUP_CODE=code, **llm)
        binary = shutil.copy2(ROOT / 'target/debug/unum-server', tmp)
        proc = subprocess.Popen([binary], cwd=tmp, env=env, stdout=subprocess.DEVNULL,
                                stderr=subprocess.DEVNULL)
        try:
            return asyncio.run(evaluate('http://' + addr, code, llm['LLM_MODEL'], args))
        finally:
            proc.terminate()
            proc.wait()
            if server:
                server.shutdown()
                server.server_close()


if __name__ == '__main__':
    try:
        raise SystemExit(not main())
    except Exception as exc:
        raise SystemExit('Evaluation setup failed: ' + type(exc).__name__) from None
