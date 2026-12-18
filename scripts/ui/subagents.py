# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright", "httpx", "websockets"]
# ///
"""Exercise delegation on a fresh core connected to the scripted mock LLM."""
import asyncio
import json
import pathlib
import sys

import httpx
from playwright.async_api import async_playwright

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
import e2e

BASE, CODE, OUT = sys.argv[1:4]


async def main():
    async with httpx.AsyncClient() as client:
        url = (await client.get(BASE + '/api/status')).json()['llm_defaults']['base_url']
        auth = await client.post(BASE + '/api/setup', json={
            'setup_code': CODE, 'password': '00000000', 'device_name': 'subagent-test',
            'llm': {'base_url': url, 'model': 'mock-model'}, 'create_sandbox': False})
        token = auth.raise_for_status().json()['token']
        headers = {'authorization': 'Bearer ' + token}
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
                await open_page('/settings/subagents')
                async with page.expect_response(lambda r: r.request.method == 'PATCH' and r.url.endswith('/settings/features')) as response:
                    await host.get_by_role('switch', name='Enable subagents',exact=True).click()
                assert (await (await response.value).json())['subagents']['enabled']
                await capture('settings')
                await host.get_by_role('button', name='explorer', exact=True).first.click()
                await host.get_by_role('switch', name='Read only', exact=True).wait_for()
                await capture('editor')
                await host.get_by_role('switch', name='files', exact=True).click()
                await page.set_viewport_size({'width': 1280, 'height': 1600})
                async with page.expect_response(lambda r: r.request.method == 'PATCH' and r.url.endswith('/settings/features')) as saved:
                    await host.get_by_role('button', name='Save', exact=True).click()
                agents = (await (await saved.value).json())['subagents']['agents']
                assert any(a['name']=='explorer' and a['read_only'] and a['skills'] for a in agents)
                assert (await client.get(BASE+'/api/settings/features',headers=headers)).json()['subagents']['enabled']
                tasks = [{'agent': 'explorer', 'title': 'Check files', 'task': '@say Found files'},
                         {'agent': 'reviewer', 'title': 'Review changes', 'task': '@say Reviewed'}]
                cid, events = await e2e.chat(token, e2e.script(e2e.call('subagent_run', {'tasks': tasks}), '@say Reports ready'),
                                             on_request=lambda _: {'type': 'approve'})
                assert e2e.answer(events) == 'Reports ready'
                await open_page('/c/' + cid)
                await host.get_by_role('button',name='Subagents · 2 completed').first.click()
                await host.get_by_role('button',name='explorer · Check files').first.click()
                await host.get_by_role('group', name='mock-model · 1 step').first.wait_for()
                await capture('chat')
                assert not errors, errors
            except Exception:
                print((await host.aria_snapshot())[:3500], errors)
                raise
            finally:
                await browser.close()


asyncio.run(main())
