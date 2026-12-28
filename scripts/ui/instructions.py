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
from setup_fixture import setup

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


async def permission_checks(c, token):
    """Two agents, same live chat, no environment or external services."""
    profiles = (await c.get('agents')).raise_for_status().json()
    policy = (await c.get('settings/policy')).raise_for_status().json()
    default = next(a for a in profiles['agents'] if a['id'] == profiles['default_id'])
    agent = dict(default, id=str(uuid.uuid4()), name='Override fixture', allow_subagent=False)
    key = 'time_now'
    probe = e2e.script(e2e.call(key), '@say done')

    async def configure(rules):
        current = (await c.get('agents')).raise_for_status().json()
        body = dict(profiles, revision=current['revision'], agents=[*profiles['agents'], dict(agent, permissions=rules)])
        (await c.put('agents', json=body)).raise_for_status()
        assert (await c.get('agents')).json()['agents'][-1]['permissions'] == rules

    async def check(chat, selected, allowed, asks=False):
        events = await chat.turn(probe, selection={'mode':'agent','agent_id':selected['id']},
                                 on_request=lambda _: {'type':'approve'})
        assert [e['ok'] for e in events if e['type'] == 'tool_result'] == [allowed], (allowed, e2e.calls(events))
        assert sum(e['type'] == 'request' for e in events) == int(asks)

    try:
        (await c.put('settings/policy', json=dict(policy, mode='auto', rules={key:'deny'}))).raise_for_status()
        await configure({key:'auto'})
        async with e2e.Chat(token) as chat:
            await chat.open()
            await check(chat, default, False)
            await check(chat, agent, True)
            await check(chat, default, False)
            await configure({'*':'deny', key:'auto'})
            await check(chat, agent, True)
            await configure({key:'ask'})
            await check(chat, agent, True, asks=True)
            await configure({'*':'auto', key:'deny'})
            await check(chat, agent, False)
            await configure({'*':'auto'})
            await check(chat, agent, True)
            await configure({})
            await check(chat, agent, False)
        current = (await c.get('settings/policy')).raise_for_status().json()
        assert current['rules'] == {key:'deny'}
        (await c.put('settings/policy', json=dict(current, mode='deny', rules={}))).raise_for_status()
        assert (await c.get('settings/policy')).json()['mode'] == 'deny'
        await configure({key:'auto'})
        async with e2e.Chat(token) as chat:
            await chat.open()
            await check(chat, default, False)
            await check(chat, agent, True)
            await check(chat, default, False)
    finally:
        before = (await c.get('agents')).raise_for_status().json()
        (await c.put('agents', json=dict(profiles, revision=before['revision']))).raise_for_status()
        before = (await c.get('settings/policy')).raise_for_status().json()
        (await c.put('settings/policy', json=dict(policy, revision=before['revision']))).raise_for_status()
    print('ok   global deny, agent defaults, exact exceptions, switching and removal', flush=True)


async def main():
    async with httpx.AsyncClient(base_url=BASE + '/api/') as c:
        url = (await c.get('status')).json()['llm_defaults']['base_url']
        require_mock_url(url)
        auth = {'email': 'admin@localhost.invalid', 'password': '00000000', 'device_name': 'instructions'}
        token = setup(BASE, CODE, device='instructions')
        other = (await c.post('auth/login', json=auth)).raise_for_status().json()['token']
        second = {'authorization': 'Bearer ' + other}
        key = 'agents'
        assert (await c.get(key)).status_code == 401
        c.headers['authorization'] = 'Bearer ' + token

        async def profiles(headers=None):
            response = (await c.get(key, headers=headers)).raise_for_status()
            assert response.headers['cache-control'] == 'no-store'
            return response.json()

        await permission_checks(c, token)
        initial = await profiles()
        [default] = initial['agents']
        assert default['id'] == initial['default_id'] and default['name'] == 'Unum'
        assert default['allow_subagent'] and default['description'].strip()
        assert default['enabled'] and not default['instructions'] and not default['agent_edit']
        assert default['inherit_instructions'] is True
        assert initial['global_instructions'] == {'enabled': True, 'content': '', 'agent_edit': False}
        inheriting = default
        default = {**default, 'inherit_instructions': False}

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
            url = BASE.replace('http', 'ws', 1) + f'/ws/direct-browser/{uuid.uuid4()}?token={token}'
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
        # Global text applies only while the agent inherits; the two are never combined.
        async def save_global(**changes):
            current = await profiles()
            body = {**current, 'global_instructions': {**current['global_instructions'], **changes}}
            return (await c.put(key, json=body)).raise_for_status().json()
        await save_global(content='GLOBAL-RULE-551')
        await save(value)
        _, reply = await e2e.chat(token, '@say {{system}}', cid)
        assert 'GLOBAL-RULE-551' not in e2e.answer(reply) and value['instructions'] in e2e.answer(reply)
        await save({**value, 'inherit_instructions': True})
        _, reply = await e2e.chat(token, '@say {{system}}', cid)
        assert e2e.answer(reply).rstrip().endswith('GLOBAL-RULE-551')
        assert value['instructions'] not in e2e.answer(reply)
        # A client that predates the fields keeps them.
        current = await profiles()
        old = {k: v for k, v in current.items() if k != 'global_instructions'}
        old['agents'] = [{k: v for k, v in a.items() if k != 'inherit_instructions'} for a in old['agents']]
        kept = (await c.put(key, json=old)).raise_for_status().json()
        assert kept == {**current, 'revision': current['revision'] + 1}
        await save_global(content='')
        await save({**value, 'enabled': False})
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
                                                  'response': {'type': 'answers', 'answers': [{'selected': [0]}]}}))
                if event['type'] == 'turn_done':
                    break
            assert any(event['type'] == 'request' for event in events)
            assert e2e.answer(events) == 'present'
            assert e2e.answer(await chat.turn('@say CHECK_INSTRUCTIONS')) == 'absent'
            # The agent knows who it is and reads the rest; writes ask by default and
            # apply from the next turn without changing the running one.
            await c.put('settings/policy', json={**(await c.get('settings/policy')).json(), 'mode': 'smart'})
            reviewer = {**default, 'id': str(uuid.uuid4()), 'name': 'Reviewer', 'description': 'Reviews code',
                        'instructions': 'Be strict.', 'agent_edit': True, 'permissions': {'env_exec': 'deny'}}
            await save({**default, 'instructions': 'Be brief.', 'agent_edit': True})
            current = await profiles()
            (await c.put(key, json={**current, 'agents': [*current['agents'], reviewer]})).raise_for_status()
            approvals = []

            def approve(event):
                approvals.append(event['request'])
                return {'type': 'approve'}

            async def read(**args):
                events = await chat.turn(e2e.script(e2e.execute('agent_read', args), '@say {{last}}'), approve)
                return json.loads(e2e.answer(events))

            async def edit(revision, reply='@say ok', **args):
                call = {'name': 'instructions_write', 'arguments': {'revision': revision, **args}}
                return await chat.turn(e2e.script(e2e.call('tool_execute', call), reply), approve)
            system = e2e.answer(await chat.turn('@say {{system}}'))
            assert '## Current agent\nName: Unum\n' in system and 'Instruction source: own' in system
            assert 'Reviewer' not in system
            listing = await read()
            assert [(a['name'], a['current'], a['instruction_source']) for a in listing['agents']] == [
                ('Unum', True, 'own'), ('Reviewer', False, 'own')], listing
            assert 'Be strict.' not in json.dumps(listing)
            own = (await read(agent='Unum'))['instructions']
            assert own['edit_scope'] == 'agent' and own['content'] == 'Be brief.' and not approvals
            change = dict(scope='agent', agent='Unum', old='Be brief.', new='TEST-INSTRUCTION-842')
            events = await edit(own['revision'], '@say CHECK_INSTRUCTIONS', **change)
            assert [r['tool'] for r in approvals] == ['instructions_write'], approvals
            assert 'next user message' in e2e.outputs(events)
            assert e2e.answer(events) == 'absent'
            assert (await profiles())['agents'] == [{**default, 'instructions': 'TEST-INSTRUCTION-842', 'agent_edit': True}, reviewer]
            assert e2e.answer(await chat.turn('@say CHECK_INSTRUCTIONS')) == 'present'
            # A stale revision never overwrites a concurrent edit.
            events = await edit(own['revision'], '@say {{last}}', **change)
            assert 'changed since' in e2e.answer(events), e2e.answer(events)
            # Another agent's text is just as reachable, and the current one stays as it was.
            other = await read(agent='reviewer')
            assert other['permission_limits'] == {'env_exec': 'deny'}
            await edit(other['instructions']['revision'], scope='agent', agent='Reviewer', content='Be lenient.')
            assert [a['instructions'] for a in (await profiles())['agents']] == ['TEST-INSTRUCTION-842', 'Be lenient.']
            # The global text reaches every inheriting agent.
            await save({**inheriting, 'instructions': 'unused', 'agent_edit': True})
            shared = (await read())['global_instructions']
            # An inheriting agent shows only the text it follows; its own is out of reach.
            followed = await read(agent='Unum')
            assert followed['instructions'] == {**shared, 'edit_scope': 'global'}, followed
            assert 'unused' not in json.dumps(followed)
            before = await profiles()
            events = await edit(own['revision'], '@say {{last}}', scope='agent', agent='Unum', content='Wrong text')
            assert 'edit scope global' in e2e.answer(events), e2e.answer(events)
            assert await profiles() == before
            assert not shared['editable']
            events = await edit(shared['revision'], '@say {{last}}', scope='global', content='TEST-INSTRUCTION-842')
            assert 'not allowed agents to edit' in e2e.answer(events), e2e.answer(events)
            await save_global(agent_edit=True)
            await edit(shared['revision'], scope='global', content='TEST-INSTRUCTION-842')
            shared = await profiles()
            assert shared['global_instructions']['content'] == 'TEST-INSTRUCTION-842'
            assert shared['agents'][0] == {**inheriting, 'instructions': 'unused', 'agent_edit': True}
            assert e2e.answer(await chat.turn('@say CHECK_INSTRUCTIONS')) == 'present'
            assert 'Instruction source: global' in e2e.answer(await chat.turn('@say {{system}}'))
            # A block saved for the former read tool still holds.
            policy = (await c.get('settings/policy')).json()
            (await c.put('settings/policy', json={**policy, 'rules': {**policy['rules'], 'instructions_*': 'deny'}})).raise_for_status()
            text = e2e.answer(await chat.turn('@say {{tools}} {{system}}'))
            assert not re.search(r'\b(agent_read|instructions_write)\b', text)
            current = (await c.get('settings/policy')).json()
            (await c.put('settings/policy', json={**current, 'rules': policy['rules'], 'mode': 'auto'})).raise_for_status()
            await save_global(content='', agent_edit=False)
            current = await profiles()
            (await c.put(key, json={**current, 'agents': [value]})).raise_for_status()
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
                # The last sidebar row is below the fold and has no semantics until scrolled to.
                await page.mouse.move(128, 600)
                await page.mouse.wheel(0, 2000)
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
                await visit('/settings/instructions')
                await host.get_by_role('switch', name='Let Unum edit global instructions').wait_for()
                await capture('global-instructions')
                assert await host.get_by_role('button', name='Unum version').count() == 0
                await enable_developer()
                open_tab = host.get_by_role('button', name='Open new tab', exact=True).first
                await open_tab.wait_for()
                await capture('developer')
                # Opening needs an explicitly chosen profile.
                [profile] = (await c.get('browser/profiles')).raise_for_status().json()
                await host.get_by_role('button', name=re.compile('^Profile')).last.click()
                # The sidebar has a row with the same name: wait until the list adds its own.
                assert profile['name'] == 'Browser'
                choices = host.get_by_role('button', name='Browser', exact=True)
                await choices.nth(1).wait_for()
                await page.wait_for_timeout(700)  # A click during the opening animation misses the row.
                await choices.last.click()
                await host.get_by_role('button', name='Profile Browser').wait_for()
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
                provider = (await c.get('settings/providers')).raise_for_status().json()['default_model']['provider']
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
