# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright", "httpx", "websockets"]
# ///
"""Fresh isolated mock stack: instruction and system prompt lifecycles, session-private developer grants."""
import asyncio
import json
import pathlib
import re
import sys
import uuid

import httpx
import websockets
from playwright.async_api import async_playwright

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
from mock_fixture import require_mock_url
import e2e

BASE, CODE, OUT = sys.argv[1:4]


async def prompt_checks(c, token, cid, second, baseline):
    """Texts shared by every agent: saved over HTTP, observed by the mock model."""
    marker = 'TEST-INSTRUCTION-842'
    assert (await c.get('prompts', headers={'authorization': ''})).status_code == 401
    response = (await c.get('prompts')).raise_for_status()
    assert response.headers['cache-control'] == 'no-store'
    initial = response.json()
    assert initial['revision'] == 0 and all(b['content'] == b['default_content'] for b in initial['blocks'])
    assert baseline.startswith(initial['blocks'][0]['content'])
    # Other model-facing texts are visible, never editable.
    references = {g['id']: {p['id']: p['content'] for p in g['prompts']} for g in initial['references']}
    assert {group: list(prompts) for group, prompts in references.items()} == {
        'compaction': ['main', 'fragment', 'create', 'update', 'current_task', 'preferences', 'limit', 'prior', 'handoff'],
        'goal': ['continue', 'objective'],
        'continuation': ['resume'],
        'background': ['reports', 'parent_messages', 'prior_status'],
        'attachments': ['files', 'media', 'capture', 'audio_omitted', 'file_unavailable', 'images_omitted'],
    }
    assert all(text.strip() for prompts in references.values() for text in prompts.values())
    assert references['compaction']['handoff'].endswith('{{summary}}')

    def body(current, *extra, **changes):
        blocks = [dict(dict(id=b['id'], enabled=b['enabled'], name=b['name'],
                            content=b['content'] if b['kind'] == 'custom' else None), **changes.get(b['id'], {}))
                  for b in current['blocks']]
        return {'revision': current['revision'], 'blocks': [*extra, *blocks]}

    async def system():
        return e2e.answer((await e2e.chat(token, '@say {{system}}', cid))[1])

    custom = {'id': str(uuid.uuid4()), 'enabled': True, 'name': 'Marker', 'content': marker + ' {{literal}}'}
    changed = body(initial, custom, tools={'content': '{{#if env_exec}}\nShell: {{env_exec}}{{/if}}'},
                   chats={'enabled': False})
    saved = (await c.put('prompts', json=changed)).raise_for_status().json()
    assert saved['revision'] == 1 and saved['blocks'][0]['kind'] == 'custom'
    assert saved['references'] == initial['references']
    assert (await c.put('prompts', json={**body(saved), 'references': saved['references']})).status_code == 400
    assert (await c.get('prompts', headers=second)).json() == saved
    assert (await c.put('prompts', headers=second, json=changed)).status_code == 409
    for invalid in (body(saved, tools={'content': '{{unknown}}'}), body(saved, tools={'content': '{{#if env_exec}}'}),
                    body(saved, base={'id': 'missing'}), body(saved, custom)):
        assert (await c.put('prompts', json=invalid)).status_code == 400
    text = await system()
    assert text.startswith(marker + ' {{literal}}\n') and '\nShell: env_exec\n' in text
    assert 'Past chats' not in text and 'Code mode (runtime_run)' not in text
    # Removing a text never removes the tools it describes.
    _, reply = await e2e.chat(token, e2e.script(e2e.execute('chats_search', {'query': 'nothing'}), '@say ok'), cid)
    assert all(e['ok'] for e in reply if e['type'] == 'tool_result'), reply

    # Delegated and scheduled runs share the same configuration.
    task = {'title': 'check', 'task': '@say CHECK_INSTRUCTIONS'}
    _, reply = await e2e.chat(token, e2e.script(e2e.call('subagent_run', {'tasks': [task]}), '@say ok'), cid,
                              on_request=lambda _: {'type': 'approve'})
    assert [r['summary'] for r in json.loads(e2e.outputs(reply))['results']] == ['present'], reply
    trigger = dict(frequency='weekly', weekdays=[1], date='2026-01-01', time='09:00', timezone='UTC')
    schedule = (await c.post('schedules', json=dict(name='check', trigger=trigger, notify='never',
        action=dict(type='agent', prompt='@say CHECK_INSTRUCTIONS')))).raise_for_status().json()
    (await c.post(f'schedules/{schedule}', json=dict(operation='run', revision=1))).raise_for_status()
    for _ in range(100):
        runs = (await c.get(f'schedules/{schedule}')).raise_for_status().json()
        if runs and runs[0]['state'] not in ('queued', 'running'):
            break
        await asyncio.sleep(.1)
    assert (runs[0]['state'], runs[0]['result']) == ('succeeded', 'present'), runs
    (await c.post(f'schedules/{schedule}', json=dict(operation='delete', revision=1))).raise_for_status()

    # A turn keeps the texts it started with, also across a permission change.
    policy = (await c.get('settings/policy')).json()

    def reset(_):
        with httpx.Client(base_url=c.base_url, headers=c.headers) as http:
            restored = {'revision': saved['revision'], 'blocks': body(initial)['blocks']}
            http.put('prompts', json=restored).raise_for_status()
            http.put('settings/policy', json={**policy, 'rules': {**policy['rules'], 'time_now': 'deny'}}).raise_for_status()
        return {'type': 'dismiss'}
    ask = e2e.call('ask_user', {'question': 'Continue?', 'options': ['Yes', 'No']})
    _, reply = await e2e.chat(token, e2e.script(ask, '@say CHECK_INSTRUCTIONS'), cid,
                              on_request=reset)
    assert e2e.answer(reply) == 'present', reply
    current = (await c.get('settings/policy')).json()
    (await c.put('settings/policy', json={**current, 'rules': policy['rules']})).raise_for_status()
    assert await system() == baseline
    print('ok   system prompts: order, templates, delegation, schedules and turn snapshots', flush=True)


async def main():
    async with httpx.AsyncClient(base_url=BASE + '/api/') as c:
        url = (await c.get('status')).json()['llm_defaults']['base_url']
        require_mock_url(url)
        auth = {'email': 'admin@localhost.invalid', 'password': '00000000', 'device_name': 'instructions'}
        token = (await c.post('setup', json={**auth, 'setup_code': CODE,
                 "use_server_key": True, "provider": {"name":"Server", "preset":"bifrost", 'base_url': url, 'model': 'mock-model'}})).raise_for_status().json()['token']
        other = (await c.post('auth/login', json=auth)).raise_for_status().json()['token']
        second = {'authorization': 'Bearer ' + other}
        key = 'agents'
        assert (await c.get(key)).status_code == 401
        c.headers['authorization'] = 'Bearer ' + token

        async def profiles(headers=None):
            response = (await c.get(key, headers=headers)).raise_for_status()
            assert response.headers['cache-control'] == 'no-store'
            return response.json()

        initial = await profiles()
        [default] = initial['agents']
        assert default['id'] == initial['default_id'] and default['name'] == 'Unum'
        assert default['allow_subagent'] and default['description'].strip()
        assert default['enabled'] and not default['instructions'] and not default['agent_edit']

        async def save(agent):
            current = await profiles()
            agents = [agent if a['id'] == agent['id'] else a for a in current['agents']]
            body = {**current, 'agents': agents}
            result = (await c.put(key, json=body)).raise_for_status().json()
            assert result == {**body, 'revision': current['revision'] + 1}
            return result

        limit = await save({**default, 'instructions': '🍎' * 16000})
        assert (await c.put(key, headers=second, json=initial)).status_code == 409
        for invalid in ([], [default, default], [{**default, 'instructions': '🍎' * 16001}]):
            assert (await c.put(key, json={**limit, 'agents': invalid})).status_code == 400
        assert await profiles() == limit
        await save(default)

        async def granted(token):
            """The direct browser is the only consumer of the per-login grant."""
            url = BASE.replace('http', 'ws', 1) + '/ws/direct-browser/default?token=' + token
            try:
                async with websockets.connect(url):
                    return True
            except websockets.InvalidStatus as e:
                # Past the grant, this stack has no browser to open.
                assert e.response.status_code in (403, 503), e.response.status_code
                return e.response.status_code == 503

        assert (await c.get('diagnostics/prompt')).status_code == 404
        assert not await granted(token)
        assert (await c.put('diagnostics', headers={'authorization': ''}, json={'enabled': True})).status_code == 401
        await c.put('diagnostics', json={'enabled': True})
        assert await granted(token) and not await granted(other)
        _, reply = await e2e.chat(token, '@say {{system}}')
        baseline = e2e.answer(reply)
        assert baseline.startswith('You are Unum') and 'Custom instructions' not in baseline
        value = {**default, 'instructions': 'Answer concisely.\n한글 日本語'}
        saved = await save(value)
        assert await profiles(second) == saved
        cid, reply = await e2e.chat(token, '@say {{system}}')
        # The agent's own instructions follow everything Unum inserts.
        assert e2e.answer(reply).startswith(baseline)
        assert e2e.answer(reply).rstrip().endswith(value['instructions'])
        await save({**value, 'enabled': False})
        assert (await profiles())['agents'][0]['instructions'] == value['instructions']
        _, reply = await e2e.chat(token, '@say {{system}}', cid)
        assert e2e.answer(reply) == baseline
        await prompt_checks(c, token, cid, second, baseline)
        await c.post('auth/logout', headers=second)
        assert (await c.get('prompts', headers=second)).status_code == 401
        # A turn keeps the instructions it started with; a change applies from the next turn.
        await save({**default, 'instructions': 'TEST-INSTRUCTION-842'})
        async with e2e.Chat(token) as chat:
            await chat.open(cid)
            script = e2e.script(e2e.call('ask_user', {'question': 'Continue?', 'options': ['Yes', 'No']}),
                                '@say CHECK_INSTRUCTIONS')
            await chat.ws.send(json.dumps({'type': 'user_message', 'text': script}))
            events = []
            while True:
                event = await chat.recv(5)
                events.append(event)
                if event['type'] == 'request':
                    await save(value)
                    await chat.ws.send(json.dumps({'type': 'respond', 'request': event['id'],
                                                  'response': {'type': 'choose', 'option': 0}}))
                if event['type'] == 'turn_done':
                    break
            assert any(event['type'] == 'request' for event in events)
            assert e2e.answer(events) == 'present'
            assert e2e.answer(await chat.turn('@say CHECK_INSTRUCTIONS')) == 'absent'
            # Agent editing: tools appear only with the toggle, writes ask by default
            # and apply from the next turn without changing the running one.
            assert 'instructions_' not in e2e.answer(await chat.turn('@say {{tools}} {{system}}'))
            await c.put('settings/policy', json={**(await c.get('settings/policy')).json(), 'mode': 'smart'})
            await save({**default, 'instructions': 'Be brief.', 'agent_edit': True})
            read = e2e.execute('instructions_read')
            replaced = {'name': 'instructions_write', 'arguments': {
                'revision': '', 'old': 'Be brief.', 'new': 'TEST-INSTRUCTION-842'}}
            approvals = []

            def approve(event):
                approvals.append(event['request'])
                return {'type': 'approve'}
            events = await chat.turn(e2e.script(read, '@say {{last}}'), approve)
            revision = json.loads(e2e.answer(events))['revision']
            replaced['arguments']['revision'] = revision
            events = await chat.turn(e2e.script(e2e.call('tool_execute', replaced), '@say CHECK_INSTRUCTIONS'), approve)
            assert [r['tool'] for r in approvals] == ['instructions_write'], approvals
            assert 'next user message' in e2e.outputs(events)
            assert e2e.answer(events) == 'absent'
            assert (await profiles())['agents'] == [{**default, 'instructions': 'TEST-INSTRUCTION-842', 'agent_edit': True}]
            assert e2e.answer(await chat.turn('@say CHECK_INSTRUCTIONS')) == 'present'
            # A stale revision never overwrites a concurrent edit.
            events = await chat.turn(e2e.script(e2e.call('tool_execute', replaced), '@say {{last}}'), approve)
            assert 'changed since' in e2e.answer(events), e2e.answer(events)
            await c.put('settings/policy', json={**(await c.get('settings/policy')).json(), 'mode': 'auto'})
            await save(value)
        await c.put('diagnostics', json={'enabled': False})
        print('API, isolation, limits and byte parity OK', flush=True)
        async with async_playwright() as pw:
            browser = await pw.chromium.launch()
            page = await browser.new_page()
            page.set_default_timeout(5000)
            errors = []
            page.on('pageerror', lambda e: errors.append(str(e)))
            await page.add_init_script(f"localStorage.setItem('flutter.core.url', JSON.stringify('{BASE}'));"
                                       f"localStorage.setItem('flutter.core.token', JSON.stringify('{token}'));")
            host = page.locator('flt-semantics-host')

            async def visit(route):
                await page.goto(BASE + route)
                await page.wait_for_selector('flt-semantics-placeholder', state='attached')
                await page.evaluate("document.querySelector('flt-semantics-placeholder')?.click()")

            async def capture(name):
                for width, height in [(1280, 800), (390, 844)]:
                    await page.set_viewport_size({'width': width, 'height': height})
                    for scheme in ('dark', 'light'):
                        await page.emulate_media(color_scheme=scheme)
                        await page.wait_for_timeout(300)
                        await page.screenshot(path=pathlib.Path(OUT) / f'{name}-{width}-{scheme}.png')
                await page.set_viewport_size({'width': 1280, 'height': 800})

            async def enable_developer():
                await visit('/settings/about')
                version = host.get_by_role('button', name='Unum version')
                for _ in range(3):
                    await version.click()
                for count in (2, 1):
                    hint = f'{count} more taps to enable developer options'
                    await host.get_by_text(hint).or_(host.locator(f'[aria-label*="{hint}"]')).first.wait_for()
                    await version.click()
                await host.get_by_role('button', name='Developer options').first.wait_for()
                await host.get_by_role('button', name='Developer options').first.click()
                await page.wait_for_url('**/settings/developer')

            async def disable_developer():
                await visit('/settings/developer')
                await host.get_by_role('switch', name='Developer options').click()
                await page.wait_for_url('**/settings')

            try:
                await visit('/settings/agents')
                await host.get_by_role('button', name='New agent').first.wait_for()
                await host.get_by_role('button', name=re.compile(r'^Unum\b')).last.click()
                await page.wait_for_url('**/settings/agents/' + default['id'])
                await host.get_by_role('switch', name='Use custom instructions').wait_for()
                await capture('instructions')
                assert await host.get_by_role('button', name='Unum version').count() == 0
                await enable_developer()
                open_tab = host.get_by_role('button', name='Open new tab', exact=True).first
                await open_tab.wait_for()
                await capture('developer')
                # Simulate loss of the per-login diagnostics grant on server restart.
                (await c.put('diagnostics', json={'enabled': False})).raise_for_status()
                assert not await granted(token)
                async with page.expect_response(lambda r: r.url.endswith('/api/diagnostics') and r.ok):
                    await open_tab.click()
                assert await granted(token)
                await disable_developer()
                assert not await granted(token)
                await save(default)
                # The prompts page is part of developer options.
                await visit('/settings/developer/prompts')
                await page.wait_for_url('**/settings')
                await enable_developer()
                await host.get_by_role('button', name=re.compile('^Prompts')).first.click()
                await page.wait_for_url('**/settings/developer/prompts')
                await host.get_by_role('button', name=re.compile('^Compaction prompts')).first.click()
                await page.wait_for_url('**/settings/developer/prompts/compaction')
                await host.get_by_role('button', name=re.compile('^Summary rules')).first.click()
                await page.wait_for_url('**/settings/developer/prompts/compaction/main')
                await visit('/settings/developer/prompts')
                await host.get_by_role('button', name=re.compile('^System prompts')).first.click()
                await page.wait_for_url('**/settings/developer/prompts/system')
                await host.get_by_role('button', name=re.compile('Core principles')).first.wait_for()
                await capture('prompts')
                prompts = (await c.get('prompts')).raise_for_status().json()
                blocks = [dict(id=b['id'], enabled=b['enabled'], name=None, content=None) for b in prompts['blocks']]
                blocks.insert(0, dict(id=str(uuid.uuid4()), enabled=True, name='Remote prompt', content='From another device'))
                (await c.put('prompts', json={'revision': prompts['revision'], 'blocks': blocks})).raise_for_status()
                await host.get_by_role('button', name=re.compile('Remote prompt')).first.wait_for()
                print('ok   developer grant renewal and live system prompts', flush=True)
                # Edit through the real client, then observe the text at the model.
                await host.get_by_role('button', name=re.compile('Remote prompt')).first.click()
                await page.wait_for_url('**/settings/developer/prompts/system/' + blocks[0]['id'])
                await host.get_by_role('textbox', name=re.compile('^Text')).last.click()
                await page.wait_for_timeout(200)  # Flutter attaches its text input after focus.
                await page.keyboard.press('Control+A')
                await page.keyboard.type('EDITED-IN-APP-731')
                async with page.expect_response(lambda r: r.url.endswith('/api/prompts') and r.request.method == 'PUT') as put:
                    await host.get_by_role('button', name='Save', exact=True).last.click()
                assert (await put.value).status == 200
                assert e2e.answer((await e2e.chat(token, '@say {{system}}'))[1]).startswith('EDITED-IN-APP-731\n')
                # The list switch saves immediately and applies from the next message.
                await visit('/settings/developer/prompts/system')
                toggle = host.get_by_role('switch', name='Use Remote prompt')
                for text in (baseline, None):
                    async with page.expect_response(lambda r: r.url.endswith('/api/prompts') and r.request.method == 'PUT') as put:
                        await toggle.click()
                    assert (await put.value).status == 200
                    seen = e2e.answer((await e2e.chat(token, '@say {{system}}'))[1])
                    assert seen == text if text else seen.startswith('EDITED-IN-APP-731\n')
                print('ok   prompt edited and disabled in the app reaches the model', flush=True)
                edited = (await c.get('prompts')).raise_for_status().json()
                # Ending a login is not the switch: it never resets the account.
                third = (await c.post('auth/login', json=auth)).raise_for_status().json()['token']
                (await c.post('auth/logout', headers={'authorization': 'Bearer ' + third})).raise_for_status()
                assert (await c.get('prompts')).json() == edited
                await visit('/settings/developer')
                developer = host.get_by_role('switch', name='Developer options')
                await developer.click()
                await host.get_by_role('button', name='Cancel', exact=True).last.click()
                await host.get_by_role('button', name='Reset and turn off', exact=True).wait_for(state='detached')
                assert await developer.get_attribute('aria-checked') == 'true'
                assert (await c.get('prompts')).json() == edited and await granted(token)
                await developer.click()
                confirm = host.get_by_role('button', name='Reset and turn off', exact=True).last
                await confirm.wait_for()
                await capture('developer-off')
                async with page.expect_response(lambda r: r.url.endswith('/api/prompts') and r.request.method == 'DELETE') as deleted:
                    await confirm.click()
                assert (await deleted.value).status == 200
                await page.wait_for_url('**/settings')
                assert not await granted(token)
                current = (await c.get('prompts')).raise_for_status().json()
                assert current == {**prompts, 'revision': edited['revision'] + 1}
                assert all(b['kind'] != 'custom' and b['enabled'] and b['content'] == b['default_content'] for b in current['blocks'])
                assert (await c.put('prompts', json={'revision': edited['revision'], 'blocks': blocks})).status_code == 409
                assert e2e.answer((await e2e.chat(token, '@say {{system}}'))[1]) == baseline
                assert (await c.delete('prompts')).raise_for_status().json() == current
                print('ok   switching developer options off resets prompts after consent', flush=True)
                await visit('/settings/notes/browse')
                await host.get_by_role('button', name='New note').first.wait_for()
                note = (await c.post('notes', json={'title': 'Remote note', 'content': 'From another device'})).raise_for_status().json()
                await host.get_by_role('button', name=re.compile('Remote note')).first.wait_for()
                await page.context.set_offline(True)
                (await c.post('notes', json={'id': note['id'], 'revision': note['revision'],
                    'title': 'Recovered note', 'content': 'Edited while offline'})).raise_for_status()
                await page.context.set_offline(False)
                await host.get_by_role('button', name=re.compile('Recovered note')).first.wait_for(timeout=10000)
                await capture('synced-notes')
                print('ok   remote notes and offline rename without manual refresh', flush=True)
                # A profile chooses its own model. Overriding only the model must
                # keep the profile's instructions and persist both on the turn.
                provider = (await c.get('settings/providers')).raise_for_status().json()['default_id']
                reviewer = {**default, 'id': str(uuid.uuid4()), 'name': 'Reviewer',
                            'instructions': 'TEST-INSTRUCTION-842',
                            'model': {'provider': provider, 'model': 'mock-other'}}
                current = await profiles()
                (await c.put(key, json={**current, 'agents': [*current['agents'], reviewer]})).raise_for_status()

                def picker(agent, model):
                    return host.get_by_role('button', name=re.compile('^'+re.escape(f'This chat · {agent} · {model}')+r'( · Set for this chat)?$')).last

                async def choose(label):
                    option = re.compile('^' + re.escape(label) + r'\b')
                    await host.get_by_text(option).or_(host.get_by_label(option)).last.click()

                await visit('/')
                await picker('Unum', 'mock-model').click()
                await capture('agent-picker')
                await host.get_by_role('button', name=re.compile('^Agent')).last.click()
                await choose('Reviewer')
                await host.get_by_role('button', name=re.compile(r'^Model.*mock-other')).last.click()
                await choose('mock-model')
                await page.keyboard.press('Escape')
                await picker('Reviewer', 'mock-model').wait_for()
                await host.get_by_role('textbox').last.click()
                await page.wait_for_timeout(200)  # Flutter attaches its text input after focus.
                await page.keyboard.type('@say CHECK_INSTRUCTIONS')
                await page.keyboard.press('Enter')
                await page.wait_for_url('**/c/*')
                await host.get_by_text('present', exact=True).or_(host.get_by_label('present', exact=True)).first.wait_for()
                await visit('/c/' + page.url.rsplit('/', 1)[-1])
                await picker('Reviewer', 'mock-model').wait_for()
                print('ok   agent picker, manual model override and reload', flush=True)
                assert not errors, errors
            finally:
                await browser.close()


asyncio.run(main())
