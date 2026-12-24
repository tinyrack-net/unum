# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright", "httpx", "websockets"]
# ///
"""Fresh isolated mock stack: instruction lifecycle and session-private inspection."""
import asyncio
import json
import pathlib
import re
import sys
import uuid

import httpx
from playwright.async_api import async_playwright

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
from mock_fixture import require_mock_url
import e2e

BASE, CODE, OUT = sys.argv[1:4]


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
        path = 'diagnostics/prompt'
        assert (await c.get(path)).status_code == 403
        assert (await c.put('diagnostics', headers={'authorization': ''}, json={'enabled': True})).status_code == 401
        await c.put('diagnostics', json={'enabled': True})
        assert (await c.get(path, headers=second)).status_code == 403
        before = (await c.get('conversations')).json()
        assert not before
        result = (await c.get(path)).raise_for_status()
        assert result.headers['cache-control'] == 'no-store'
        baseline = result.json()['text']
        assert baseline
        value = {**default, 'instructions': 'Answer concisely.\n한글 日本語'}
        saved = await save(value)
        assert await profiles(second) == saved
        assert (await c.get(path)).json()['text'] == baseline
        assert value['instructions'] not in baseline
        assert before == (await c.get('conversations')).json()
        cid, reply = await e2e.chat(token, '@say {{system}}')
        assert value['instructions'] in e2e.answer(reply)
        await save({**value, 'enabled': False})
        assert (await profiles())['agents'][0]['instructions'] == value['instructions']
        _, reply = await e2e.chat(token, '@say {{system}}', cid)
        assert e2e.answer(reply) == baseline
        await c.post('auth/logout', headers=second)
        assert (await c.get(path, headers=second)).status_code == 401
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

            try:
                await visit('/settings/agents')
                await host.get_by_role('button', name='New agent').first.wait_for()
                await host.get_by_role('button', name=re.compile(r'^Unum\b')).last.click()
                await page.wait_for_url('**/settings/agents/' + default['id'])
                await host.get_by_role('switch', name='Use custom instructions').wait_for()
                await capture('instructions')
                assert await host.get_by_role('button', name='Unum version').count() == 0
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
                await host.get_by_role('button', name='Copy', exact=True).first.wait_for()
                assert await host.get_by_role('button', name='Refresh preview').count() == 0
                # Simulate loss of the per-login diagnostics grant on server restart.
                (await c.put('diagnostics', json={'enabled': False})).raise_for_status()
                assert (await c.get(path)).status_code == 403
                async with page.expect_response(lambda r: r.url.endswith('/api/' + path) and r.ok) as response:
                    await save(default)
                assert (await response.value).ok
                await capture('preview')
                await host.get_by_role('switch', name='Developer options').click()
                await page.wait_for_url('**/settings')
                assert (await c.get(path)).status_code == 403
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
