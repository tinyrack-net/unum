# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright"]
# ///
"""Playwright Goal regression against a local profile web build, with fixture-only transport."""
from account_fixture import account as fixture_account
import argparse
import asyncio
import functools
import json
import re
import threading
import time
from pathlib import Path

from playwright.async_api import async_playwright, expect

from capture import DEVICES, Handler, ThreadingHTTPServer

OBJECTIVE = 'Verify the release on desktop and mobile, then summarize the remaining risks.'
CHAT = dict(id='release', title='Release review', created_at=1760000000, updated_at=1760000000)
ITEMS = [dict(type='user', text='Review the release checklist.'),
         dict(type='assistant', text='The build passed. Next, check navigation and keyboard controls on both layouts.')]
PENDING = [dict(id=str(i), text=text, steer=False) for i, text in enumerate(
    ['Compare revisions', 'Summarize findings', 'Prepare report'])]
API = {
    '/api/me': fixture_account(), '/api/status': dict(name='Unum', version='test', configured=True, auth=dict(mode='password'),
                        llm_defaults=dict(base_url='', model='', has_key=False, presets=[])),
    '/api/agents': dict(revision=0, default_id='unum', agents=[dict(
        id='unum', name='Unum', description='General-purpose assistant', instructions='', model=None,
        allow_subagent=True, permissions={}, agent_edit=False, enabled=True)]),
    '/api/conversations/release/summary': CHAT,
    '/api/conversations/page': dict(items=[CHAT]), '/api/schedules/unread': 0,
    '/api/settings/chat': dict(defaultSendMode='steer', steeringMode='all', followUpMode='one-at-a-time'),
    '/api/settings/features': {}, '/api/settings/providers': dict(default_model=dict(provider='demo', model='Demo'), presets=[], providers=[
        dict(id='demo', name='Demo', kind='local', preset='bifrost', base_url='http://mock.invalid/v1', protocol='chat',
             auth='bearer', auth_header='', header_templates={}, extra_body={}, model_overrides={}, model_efforts={},
             automatic_windows={}, key_source='none', header_names=[])]),
}


async def check(browser, url, args, device, theme, *, agent=False):
    width, height = DEVICES[device]
    page = await browser.new_page(viewport=dict(width=width, height=height), color_scheme=theme,
                                  locale='en-US', has_touch=device == 'mobile', service_workers='block')
    page.set_default_timeout(5000)
    errors = []
    page.on('pageerror', lambda e: errors.append(str(e)))
    page.on('console', lambda m: errors.append(m.text) if m.type == 'error' else None)
    await page.add_init_script('''
        localStorage.setItem('flutter.core.url', JSON.stringify(location.origin));
        localStorage.setItem('flutter.core.token', JSON.stringify('fixture'));
    ''')
    commands = asyncio.Queue()
    messages = asyncio.Queue()
    opens = []
    goal = dict(objective=OBJECTIVE, created_at=1760000000, status='active', continuations=2, reason=None)

    def socket(ws):
        def receive(message):
            req = json.loads(message)
            if req['type'] == 'open':
                opens.append(ws)
                ws.send(json.dumps(dict(type='opened', id=req['id'], request_id=req['request_id'],
                                        items=ITEMS, running=False, goal=None if args.before or agent else goal)))
                ws.send(json.dumps(dict(type='queue_changed', revision=1, paused=not agent,
                                        pending=[] if agent else PENDING)))
            elif req['type'] == 'ping':
                ws.send('{"type":"pong"}')
            elif req['type'] == 'execute_command':
                commands.put_nowait((ws, req['command']))
            elif agent and req['type'] == 'user_message':
                messages.put_nowait((ws, req['text']))
            elif req['type'] in ('user_message', 'queue_add'):
                errors.append('Goal sent as ordinary text: ' + message)
        ws.on_message(receive)

    async def respond(name, *, objective=OBJECTIVE, replace=None):
        nonlocal goal
        ws, command = await asyncio.wait_for(commands.get(), 4)
        expected = dict(name=name)
        if name == 'goal':
            expected['objective'] = objective
            if replace is not None:
                expected['replace_goal'] = replace
            goal = dict(objective=objective, created_at=1760000000, status='active', continuations=0, reason=None)
        elif name == 'goal_clear':
            goal = None
        else:
            goal = dict(goal, status='paused' if name == 'goal_pause' else 'active')
        assert command == expected, command
        ws.send(json.dumps(dict(type='goal_changed', goal=goal)))
        if name in ('goal', 'goal_resume'):
            ws.send('{"type":"turn_done"}')
        return ws

    async def route_request(route):
        path = route.request.url.removeprefix(url).split('?')[0]
        if path.startswith('/api/'):
            await route.fulfill(json=API.get(path, []))
        elif path == '/c/release':
            await route.fulfill(path=args.web / 'index.html')
        elif path.startswith('/'):
            await route.continue_()
        else:
            await route.abort()

    await page.route('**/*', route_request)
    await page.route_web_socket('**/*', lambda ws: socket(ws) if '/ws' in ws.url else None)
    host = page.locator('flt-semantics-host')
    queue = host.get_by_role('button', name='Queued · 3' if agent else 'Queue paused · 3').last
    trigger = host.get_by_role('button', name=re.compile(r'^Goal\b', re.I)).last
    field = host.get_by_role('textbox').last

    def action(label):
        return host.get_by_role('button', name=re.compile(f'^{label}( goal)?$', re.I)).last

    async def shot(state):
        await page.mouse.move(1, 1)
        await page.wait_for_timeout(350)  # allow Flutter layer transitions to finish
        await page.screenshot(path=args.out / f'{state}-{device}-{theme}.png')

    async def submit(text):
        await field.click()
        await page.wait_for_timeout(200)  # Flutter web attaches its text input after focus
        await page.keyboard.insert_text(text)
        await page.keyboard.press('Enter')

    async def slash(text):
        await submit('/goal' + text)

    async def close_panel(button):
        if device == 'mobile':
            # The modal drawer removes the dock from the accessibility tree.
            await page.mouse.click(width // 2, 32)
            await expect(button).to_be_visible()
        else:
            await button.click()

    async def inspect_active(state):
        q, f = await queue.bounding_box(), await field.bounding_box()
        print(device, theme, 'queue', q, 'composer', f, flush=True)
        await expect(trigger).to_be_in_viewport(ratio=1)
        g = await trigger.bounding_box()
        print('goal', g, flush=True)
        left, right = sorted([q, g], key=lambda box: box['x'])
        gap = right['x'] - left['x'] - left['width']
        assert 0 <= gap <= 24 and abs(q['y'] - g['y']) <= 2, (q, g)
        assert all(0 <= f['y'] - b['y'] - b['height'] <= 100 for b in (q, g))
        await expect(action('Pause')).to_be_hidden()
        await trigger.click()
        await expect(action('Pause')).to_be_in_viewport(ratio=1)
        await expect(action('Clear')).to_be_in_viewport(ratio=1)
        await expect(host).to_contain_text(OBJECTIVE)
        await expect(action('Pause')).to_be_enabled()
        await expect(action('Clear')).to_be_enabled()
        await shot(state)

    async def agent_created():
        stop = host.get_by_role('button', name='Stop', exact=True)
        prompt = 'Keep checking the release until both layouts are verified.'
        await expect(field).to_be_editable()
        await expect(trigger).to_be_hidden()
        await submit(prompt)
        ws, text = await asyncio.wait_for(messages.get(), 5)
        assert text == prompt, text
        now = int(time.time())
        ws.send(json.dumps(dict(type='activity', activity=dict(
            phase='executing', tool='goal_create', started_at=now, updated_at=now))))
        await expect(stop).to_be_visible()
        # Follow-ups arrive while the original message is still running.
        ws.send(json.dumps(dict(type='queue_changed', revision=2, paused=False, pending=PENDING)))
        await expect(queue).to_be_in_viewport(ratio=1)
        await expect(trigger).to_be_hidden()
        await shot('agent-running')
        await expect(host).not_to_contain_text(OBJECTIVE)
        # Only the server push from goal_create can reveal the pill here.
        ws.send(json.dumps(dict(type='goal_changed', goal=dict(goal, continuations=0))))
        await expect(trigger).to_have_accessible_name('Goal · Active', timeout=2000)
        await expect(trigger).to_be_in_viewport(ratio=1)
        await expect(queue).to_be_in_viewport(ratio=1)
        await expect(stop).to_be_visible()
        await shot('agent-pill')
        await inspect_active('agent-active')
        await close_panel(trigger)
        await expect(stop).to_be_visible()
        assert opens == [ws] and commands.empty() and messages.empty(), 'Unexpected reopen or command'

    try:
        await page.goto(url + '/c/release')
        await page.locator('flt-semantics-placeholder').evaluate('el => el.click()', timeout=20000)
        if agent:
            await agent_created()
            assert not errors, errors
            return
        await expect(queue).to_be_in_viewport(ratio=1)
        await shot('collapsed')
        if not args.before:
            await inspect_active('active')
            await close_panel(trigger)
            await expect(action('Pause')).to_be_hidden()
        await queue.click()
        row = host.get_by_role('group', name=re.compile('^Compare revisions'))
        await expect(row).to_be_in_viewport()
        await shot('queue')
        await close_panel(queue)
        await expect(row).to_be_hidden()
        if not args.before:
            await trigger.click()
            await action('Pause').click()
            ws = await respond('goal_pause')
            await expect(action('Resume')).to_be_disabled()
            await shot('paused')
            # Resuming starts a foreground turn and must wait for the queue to drain.
            ws.send(json.dumps(dict(type='queue_changed', paused=False, pending=[], revision=2)))
            await expect(queue).to_be_hidden()
            await expect(action('Resume')).to_be_enabled()
            await action('Resume').click()
            await respond('goal_resume')
            await expect(action('Pause')).to_be_enabled()
            await action('Clear').click()
            await respond('goal_clear')
            await expect(trigger).to_be_hidden()
            await slash(' ' + OBJECTIVE)
            await respond('goal')
            await expect(trigger).to_have_accessible_name('Goal · Active')
            await slash('')
            await expect(action('Pause')).to_be_visible()
            await close_panel(trigger)
            await expect(action('Pause')).to_be_hidden()
            for command in ('pause', 'resume', 'clear'):
                await slash(' ' + command)
                await respond('goal_' + command)
                if command != 'clear':
                    status = 'Paused' if command == 'pause' else 'Active'
                    await expect(trigger).to_have_accessible_name('Goal · ' + status)
            await expect(trigger).to_be_hidden()
            await slash('')
            await expect(host).to_contain_text('Start a goal with /goal')
            await shot('empty')
            for status, reason in [('blocked', 'Waiting for access to the test device.'),
                                   ('completed', 'Verified both layouts. All checks passed.')]:
                update = dict(id='af25a77c-0e52-4dbb-94a3-a83b9cf54465', objective=OBJECTIVE,
                              created_at=1760000000, status=status,
                              continuations=3, reason=reason)
                ws.send(json.dumps(dict(type='goal_changed', goal=update)))
                label = 'Goal achieved' if status == 'completed' else 'Goal · Blocked'
                if device == 'desktop':
                    await expect(trigger).to_have_accessible_name(label)
                await expect(host).to_contain_text(reason)
                await expect(action('Clear')).to_be_in_viewport(ratio=1)
                if status == 'blocked':
                    await expect(action('Resume')).to_be_enabled()
                else:
                    await expect(action('Resume')).to_be_hidden()
                await shot(status)
                await close_panel(trigger)
                await expect(trigger).to_have_accessible_name(label)
                await shot(status + '-pill')
                await expect(action('Clear')).to_be_hidden()
                next_goal = 'Verify the keyboard shortcuts on both layouts.'
                await slash(' ' + next_goal)
                if status == 'blocked':
                    replace = host.get_by_role('button', name='Replace', exact=True).last
                    await expect(replace).to_be_visible()
                    assert commands.empty()
                    await shot('confirm-replacement')
                    await replace.click()
                await respond('goal', objective=next_goal, replace=update if status == 'blocked' else None)
                await expect(trigger).to_have_accessible_name('Goal · Active')
                await trigger.click()
                await expect(host).to_contain_text(next_goal)
                await action('Clear').click()
                await respond('goal_clear')
                await expect(trigger).to_be_hidden()
                if status == 'blocked':
                    await slash('')
                    await expect(host).to_contain_text('Start a goal with /goal')
            assert commands.empty()
        assert not errors, errors
    except Exception:
        await shot('failed')
        print(errors, await host.aria_snapshot() if await host.count() else 'No semantics')
        raise
    finally:
        await page.close()


async def main(args, url):
    async with async_playwright() as pw:
        browser = await pw.chromium.launch()
        for device in DEVICES:
            for theme in ('light', 'dark'):
                if not args.before:
                    await check(browser, url, args, device, theme, agent=True)
                await check(browser, url, args, device, theme)
        await browser.close()


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('out', type=Path)
    parser.add_argument('--before', action='store_true', help='Capture the original queue-only UI')
    parser.add_argument('--web', type=Path, default=Path('app/build/goal-after'))
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    with ThreadingHTTPServer(('127.0.0.1', 0), functools.partial(Handler, directory=args.web)) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            asyncio.run(main(args, f'http://127.0.0.1:{server.server_port}'))
        finally:
            server.shutdown()
