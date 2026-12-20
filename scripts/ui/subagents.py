# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright", "httpx", "websockets"]
# ///
"""Exercise delegation on a fresh core connected to the scripted mock LLM."""
import asyncio
import json
import pathlib
import re
import sys

import httpx
from playwright.async_api import async_playwright, expect

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
import e2e

BASE, CODE, OUT = sys.argv[1:4]


async def main():
    async with httpx.AsyncClient() as client:
        url = (await client.get(BASE + '/api/status')).json()['llm_defaults']['base_url']
        auth = await client.post(BASE + '/api/setup', json={
            'setup_code': CODE, 'password': '00000000', 'device_name': 'subunum-test',
            "use_server_key": True, "provider": {"name":"Server", "preset":"bifrost", 'base_url': url, 'model': 'mock-model'}, 'create_sandbox': False})
        token = auth.raise_for_status().json()['token']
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
                for enabled in (False, True):
                    async with page.expect_response(lambda r: r.request.method == 'PUT' and r.url.endswith('/envs/sandbox-1/enabled')) as response:
                        await host.get_by_role('switch', name='sandbox-1', exact=True).click()
                    assert (await (await response.value).json())['enabled'] == enabled
                await open_page('/settings/skills')
                await host.get_by_role('switch').first.wait_for()
                await capture('skills')
                await open_page('/settings/subagents')
                toggle = host.get_by_role('switch', name=re.compile(r'^Enable subagents\b'))
                # Clicking the center must toggle, not open the neighboring limits selector.
                await expect(toggle).not_to_have_accessible_name(re.compile('Maximum'))
                for enabled in (False, True):
                    async with page.expect_response(lambda r: r.request.method == 'PATCH' and r.url.endswith('/settings/features')) as response:
                        await expect(toggle).to_be_enabled()
                        await toggle.click()
                    settings = (await (await response.value).json())['subagents']
                    assert settings['enabled'] == enabled and 'agents' not in settings
                    await expect(toggle).to_be_checked(checked=enabled)
                    limits = host.get_by_role('button', name=re.compile('^Maximum concurrent agents'))
                    await expect(limits).to_have_count(1 if enabled else 0)
                    if enabled:
                        switch_box, limit_box = await toggle.bounding_box(), await limits.bounding_box()
                        assert switch_box['y'] + switch_box['height'] <= limit_box['y'] + 1
                await capture('settings')
                tasks = [{'title': 'Check files', 'task': '@say Found files'},
                         {'title': 'Review changes', 'task': '@say Reviewed'}]
                cid, events = await e2e.chat(token, e2e.script(e2e.call('subagent_run', {'tasks': tasks}), '@say Reports ready'),
                                             on_request=lambda _: {'type': 'approve'})
                assert e2e.answer(events) == 'Reports ready'
                await open_page('/c/' + cid)
                await host.get_by_role('banner', name='Subagents · 2/2').first.wait_for()
                await capture('chat')
                for width, height in [(1280, 800), (390, 844)]:
                    await page.set_viewport_size({'width': width, 'height': height})
                    await host.get_by_role('button', name=re.compile('^Check files Completed')).first.click()
                    await expect(host).to_contain_text('Found files')
                    if width == 390:
                        await expect(host.get_by_role('textbox')).to_have_count(0)
                    else:
                        await host.get_by_role('button', name='Full screen').click()
                        await host.get_by_role('button', name='Split view').click()
                    await host.get_by_role('button', name='Back', exact=True).first.click()
                    await expect(host).not_to_contain_text('Found files')
                assert not errors, errors
            except Exception:
                print((await host.aria_snapshot())[:3500], errors)
                raise
            finally:
                await browser.close()


asyncio.run(main())
