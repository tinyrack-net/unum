# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright", "httpx"]
# ///
"""Run against a fresh development stack; no inference calls."""
import asyncio
import sys
from pathlib import Path

import httpx
from playwright.async_api import async_playwright

BASE = sys.argv[1]
OUT = Path(sys.argv[2])


async def main():
    OUT.mkdir(parents=True, exist_ok=True)
    with httpx.Client(base_url=BASE) as client:
        auth = client.post('/api/setup', json=dict(setup_code='DEV-SETUP', password='00000000',
                                                   device_name='file-viewer'))
        if auth.status_code == 409:
            auth = client.post('/api/auth/login', json=dict(password='00000000', device_name='file-viewer'))
        token = auth.raise_for_status().json()['token']
        client.headers['authorization'] = 'Bearer ' + token
        payload = b'Project,Status,Count\nUnum,Active,12\nSample,Done,3'
        client.put('/api/files/report.csv', content=payload).raise_for_status()
        partial = client.get('/api/files/report.csv', headers={'Range': 'bytes=0-6'})
        assert partial.status_code == 206 and partial.content == b'Project'
    async with async_playwright() as pw:
        browser = await pw.chromium.launch()
        for device, width, height in [('desktop', 1280, 800), ('mobile', 390, 844)]:
            page = await browser.new_page(viewport=dict(width=width, height=height), locale='en-US')
            errors = []
            page.on('pageerror', lambda e: errors.append(str(e)))
            await page.add_init_script(f"localStorage.setItem('flutter.core.url', JSON.stringify('{BASE}'));"
                                       f"localStorage.setItem('flutter.core.token', JSON.stringify('{token}'));")
            await page.goto(BASE + '/settings/files')
            await page.wait_for_selector('flt-semantics-placeholder', state='attached')
            await page.evaluate("document.querySelector('flt-semantics-placeholder').click()")
            host = page.locator('flt-semantics-host')
            try:
                await host.get_by_role('group', name='report.csv', exact=True).first.click(timeout=6000)
                await host.get_by_role('button', name='Source', exact=True).first.wait_for(timeout=4000)
                for scheme in ['dark', 'light']:
                    await page.emulate_media(color_scheme=scheme)
                    await page.wait_for_timeout(300)
                    await page.screenshot(path=OUT / f'{device}-{scheme}.png')
                await host.get_by_role('button', name='Source', exact=True).first.click()
                await host.get_by_role('button', name='Preview', exact=True).first.wait_for(timeout=3000)
                async with page.expect_download(timeout=4000) as download:
                    await host.get_by_role('button', name='Download', exact=True).first.click()
                assert (await (await download.value).path()).read_bytes() == payload
                await host.get_by_role('button', name='Close', exact=True).first.click()
                assert not errors, errors
                print(device, 'OK')
            except Exception:
                print(errors, await page.locator('body').aria_snapshot())
                raise
            await page.close()
        await browser.close()


asyncio.run(main())
