# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright", "httpx", "websockets"]
# ///
"""Exercise delegation on a fresh core connected to the scripted mock LLM."""
import asyncio
import env_fixture
import json
import pathlib
import re
import sys

import httpx
from playwright.async_api import async_playwright, expect

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
import e2e
from panel_state import wait_panel_closed
from queue_check import Socket, entry
from setup_fixture import setup

BASE, CODE, OUT = sys.argv[1:4]


async def start_background(peer, token):
    # Long history so scrolling back is meaningful even on a wide screen.
    cid, _ = await e2e.chat(token, '@slow 0 history*900')
    tasks = [{'title': title, 'task': '@slow 1 Checking*90'}
             for title in ('Audit layout', 'Verify colors')]
    await peer.open(cid)
    await peer.snapshot([])
    await peer.send('user_message', text=e2e.script(
        e2e.call('subagent_spawn', {'tasks': tasks}), '@slow 0.8 Reviewing updates*100'))
    # Subagent events can interleave with the parent stream and queue acks.
    async with asyncio.timeout(12):
        while True:
            event = await peer.recv()
            kind = event['type']
            assert kind not in ('turn_done', 'error'), event
            if kind == 'request':
                await peer.send('respond', request=event['id'], response={'type': 'approve'})
            if kind == 'assistant_delta' and 'Reviewing' in event['text']:
                break
        for text in ('Summarize findings', 'Compare revisions', 'Prepare report'):
            item = entry(text)
            await peer.send('queue_add', **item)
            while True:
                event = await peer.recv()
                assert event['type'] not in ('turn_done', 'error', 'queue_error'), event
                if event['type'] == 'queue_ack':
                    assert event['id'] == item['id'] and not event.get('message'), event
                    break
    return cid


def dock_button(host, label):
    # Flutter exposes both the disclosure container and its text button.
    return host.get_by_text(label, exact=True).and_(host.get_by_role('button'))


async def check_background(page, host):
    queue = dock_button(host, 'Queued · 3')
    agents = dock_button(host, 'Subagents · 2 active')
    latest = host.get_by_role('button', name='Scroll to latest')
    tail = host.get_by_role('status', name=re.compile(r'^.+, Running$')).last
    composer = host.get_by_role('textbox').last
    stop = host.get_by_role('button', name='Stop', exact=True).last
    for size, w, h in [('desktop', 1280, 800), ('mobile', 390, 844)]:
        await page.set_viewport_size({'width': w, 'height': h})
        for scheme in ('dark', 'light'):
            await page.emulate_media(color_scheme=scheme)

            async def shot(state):
                await page.mouse.move(1, 1)
                await page.wait_for_timeout(300)  # Flutter theme / disclosure animation
                await page.screenshot(path=pathlib.Path(OUT) / f'background-{state}-{size}-{scheme}.png')

            await queue.wait_for()
            await agents.wait_for()
            await tail.wait_for()
            await page.mouse.move(w * .6, 360)
            await page.mouse.wheel(0, -1200)
            await latest.wait_for()
            await latest.click()
            await latest.wait_for(state='hidden')
            await shot('collapsed')
            await expect(tail).to_be_in_viewport(ratio=1)
            # A streamed word may wrap between the screenshot and the next
            # layout pass. Require clearance once follow-to-tail has settled.
            async with asyncio.timeout(3):
                while True:
                    text = await tail.bounding_box()
                    buttons = [await button.bounding_box() for button in (queue, agents)]
                    if text and all(b and text['y'] + text['height'] <= b['y'] for b in buttons):
                        break
                    await page.evaluate('() => new Promise(requestAnimationFrame)')
            field = await composer.bounding_box()
            left, right = sorted(buttons, key=lambda b: b['x'])
            print(size, scheme, 'last reply, buttons, composer:', text, left, right, field, flush=True)
            assert left['x'] + left['width'] <= right['x'] and right['x'] + right['width'] <= w
            action = await stop.bounding_box()
            assert abs(right['x'] + right['width'] - (action['x'] + action['width'])) <= 48
            assert abs(left['y'] - right['y']) <= 2
            for box in (left, right):
                assert box['x'] + box['width'] / 2 >= field['x'] + field['width'] / 2
                assert box['width'] <= 112
                assert text['y'] + text['height'] <= box['y']
                assert 0 <= field['y'] - (box['y'] + box['height']) <= 100

            for button, panel, labels in (
                (queue, 'queue', ('Summarize findings', 'Compare revisions', 'Prepare report')),
                (agents, 'agents', ('Audit layout Running', 'Verify colors Running')),
            ):
                rows = [host.get_by_role('button', name=re.compile('^' + label)) for label in labels]
                await expect(rows[-1]).to_be_hidden()
                await button.click()
                for row in rows:
                    await expect(row).to_be_in_viewport()
                await shot(panel)
                if size == 'mobile':
                    # The trigger is behind the modal drawer on mobile.
                    await page.keyboard.press('Escape')
                else:
                    await button.click()
                await expect(rows[-1]).to_be_hidden()


async def main():
    async with httpx.AsyncClient() as client:
        token = setup(BASE, CODE, device='subunum-test')
        env_fixture.pair(BASE, token)
        headers = {'authorization': 'Bearer ' + token}
        policy = (await client.get(BASE+'/api/settings/policy', headers=headers)).raise_for_status().json()
        assert policy['mode'] == 'auto'
        async with async_playwright() as pw:
            browser = await pw.chromium.launch()
            page = await browser.new_page()
            errors = []
            page.on('pageerror', lambda error: errors.append(str(error)))
            page.on('console', lambda msg: errors.append(msg.text) if msg.type == 'error' else None)
            page.set_default_timeout(6000)
            await page.add_init_script(f"localStorage.setItem('flutter.core.url', JSON.stringify('{BASE}'));"
                                       f"localStorage.setItem('flutter.core.token', JSON.stringify('{token}'));")
            host = page.locator('flt-semantics-host')

            async def open_page(path):
                await page.goto(BASE + path)
                await page.wait_for_selector('flt-semantics-placeholder', state='attached')
                await page.evaluate("document.querySelector('flt-semantics-placeholder')?.click()")

            async def capture(screen):
                for size, w, h in [('desktop', 1280, 800), ('mobile', 390, 844)]:
                    await page.set_viewport_size({'width': w, 'height': h})
                    for scheme in ('dark', 'light'):
                        await page.emulate_media(color_scheme=scheme)
                        await page.wait_for_timeout(300)
                        await page.screenshot(path=pathlib.Path(OUT) / f'{screen}-{size}-{scheme}.png')

            try:
                await open_page('/settings/environments')
                access = host.get_by_role('switch', name='Allow Unum access', exact=True)
                save = host.get_by_role('button', name='Save', exact=True)
                for enabled in (False, True):
                    await host.get_by_role('button', name='Connected test-linux' if not enabled else 'Connected test-linux Access off', exact=True).click()
                    await expect(access).to_be_checked(checked=not enabled)
                    await access.click()
                    await expect(access).to_be_checked(checked=enabled)
                    async with page.expect_response(lambda r: r.request.method == 'PUT' and r.url.endswith('/envs/test-linux/enabled')) as response:
                        await save.click()
                    assert (await (await response.value).json())['enabled'] == enabled
                    await page.wait_for_url('**/settings/environments')
                await open_page('/settings/skills')
                runtime = host.get_by_role('switch', name=re.compile(r'^runtime .*System · Read only$'))
                await expect(runtime).to_have_attribute('aria-checked', 'true')
                await expect(runtime).to_have_attribute('aria-disabled', 'true')
                await open_page('/settings/policy')
                await host.get_by_role('button', name=re.compile(r'^Skill permissions\b')).click()
                await expect(host.get_by_role('button', name=re.compile(r'^System skills\b'), expanded=False)).to_be_visible()
                await capture('skills')
                profiles = (await client.get(e2e.AGENTS, headers=headers)).raise_for_status().json()
                [default] = profiles['agents']
                assert default['allow_subagent'] and default['description'].strip()
                await open_page('/settings/agents/' + default['id'])
                toggle = host.get_by_role('switch', name='Let other agents assign work to this agent')
                await expect(toggle).to_be_checked()
                for allowed in (False, True):
                    await toggle.click()
                    async with page.expect_response(lambda r: r.request.method == 'PUT' and r.url == e2e.AGENTS) as response:
                        await save.click()
                    result = await response.value
                    assert result.ok
                    assert (await result.json())['agents'] == [{**default, 'allow_subagent': allowed}]
                    await expect(toggle).to_be_checked(checked=allowed)
                    await expect(save).to_be_disabled()
                await capture('settings')
                tasks = [{'title': 'Check files', 'task': '@say Found files'},
                         {'title': 'Review changes', 'task': '@say Reviewed'}]
                cid, events = await e2e.chat(token, e2e.script(e2e.call('subagent_run', {'tasks': tasks}), '@say Reports ready'),
                                             on_request=lambda _: {'type': 'approve'})
                assert e2e.answer(events) == 'Reports ready'
                await open_page('/c/' + cid)
                await host.get_by_role('button', name='Subagents · 2/2').first.click()
                await capture('chat')
                for width, height in [(1280, 800), (390, 844)]:
                    await page.set_viewport_size({'width': width, 'height': height})
                    await host.get_by_role('button', name=re.compile('^Check files, Completed')).first.click()
                    await expect(host).to_contain_text('Found files')
                    if width == 390:
                        await expect(host.get_by_role('textbox')).to_have_count(0)
                    else:
                        await host.get_by_role('button', name='Full screen').click()
                        await host.get_by_role('button', name='Split view').click()
                        await host.get_by_role('button', name='New chat', exact=True).first.click()
                        await page.wait_for_url(lambda u: '/c/' not in u)
                        await expect(host).not_to_contain_text('Found files')
                        await open_page('/c/' + cid)
                        await expect(host).to_contain_text('Found files')
                        await page.screenshot(path=pathlib.Path(OUT) / 'inspector-restored.png')
                    await host.get_by_role('button', name='Back', exact=True).first.click()
                    await expect(host).not_to_contain_text('Found files')
                    if width == 1280:
                        await wait_panel_closed(page, cid)
                        await open_page('/c/' + cid)
                        await host.get_by_role('button', name='Subagents · 2/2').first.click()
                async with Socket(token) as peer:
                    cid = await start_background(peer, token)
                # The seed client has no reader during the browser interactions.
                # Disconnect rather than backpressuring the stream and losing pongs.
                await open_page('/c/' + cid)
                await check_background(page, host)
                await host.get_by_role('button', name='Stop', exact=True).last.click()
                await expect(dock_button(host, 'Queue paused · 3')).to_be_visible()
                await expect(dock_button(host, 'Subagents · 2 active')).to_be_visible()
                assert not errors, errors
            except Exception:
                await page.screenshot(path=pathlib.Path(OUT) / 'failed.png')
                print((await host.aria_snapshot())[-3500:], errors)
                raise
            finally:
                await browser.close()


asyncio.run(main())
