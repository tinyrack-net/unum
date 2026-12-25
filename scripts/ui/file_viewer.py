# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright", "httpx", "websockets"]
# ///
"""Run against a fresh test stack with the scripted mock provider."""
import base64
import json
import re
import websockets
import asyncio
import sys
from pathlib import Path

import httpx
from playwright.async_api import async_playwright

from mock_fixture import require_mock_url
from panel_state import wait_panel_closed

BASE = sys.argv[1]
OUT = Path(sys.argv[2])


async def main():
    OUT.mkdir(parents=True, exist_ok=True)
    with httpx.Client(base_url=BASE) as client:
        url = client.get('/api/status').json()['llm_defaults']['base_url']
        require_mock_url(url)
        auth = client.post('/api/setup', json=dict(email='admin@localhost.invalid', setup_code='DEV-SETUP', password='00000000',
            device_name='file-viewer', use_server_key=True,
            provider=dict(name='Server', preset='bifrost', base_url=url, model='mock-model')))
        token = auth.raise_for_status().json()['token']
        client.headers['authorization'] = 'Bearer ' + token
        # A cached derivative must never grant access after the draft is gone.
        png = base64.b64decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=')
        draft = client.post('/api/attachments?name=test.png', content=png).raise_for_status().json()
        original = '/api/attachments/' + draft['id']
        thumbnail = original + '/thumbnail'
        preview = client.get(thumbnail).raise_for_status()
        assert preview.headers['content-type'] == 'image/png' and preview.content.startswith(png[:8])
        assert 'no-store' in preview.headers['cache-control']
        assert client.get(thumbnail).raise_for_status().content == preview.content
        assert httpx.get(BASE + thumbnail).status_code == 401
        assert client.get(original).raise_for_status().content == png
        client.delete(original).raise_for_status()
        assert client.get(thumbnail).status_code == 404
        audio = Path('crates/core/src/attachments/samples/tone.mp3').read_bytes()
        sound = client.post('/api/attachments?name=tone.mp3', content=audio).raise_for_status().json()
        wave_path = '/api/attachments/' + sound['id'] + '/thumbnail'
        wave = client.get(wave_path).raise_for_status().content
        assert wave.startswith(png[:8]) and wave[16:24] == bytes.fromhex('00000140000000a0')
        (OUT / 'tone-waveform.png').write_bytes(wave)
        payload = b'Project,Status,Count\nUnum,Active,12\nSample,Done,3'
        file = client.post('/api/attachments?name=report.csv', content=payload).raise_for_status().json()
        early = client.post('/api/attachments?name=earliest.txt', content=b'First page').raise_for_status().json()
        async with websockets.connect(BASE.replace('http', 'ws', 1) + '/ws?token=' + token + '&paged_items=true') as ws:
            await ws.send(json.dumps({'type':'open'}))
            assert json.loads(await ws.recv())['type'] == 'opened'
            # Put the first file outside the initial transcript window.
            for ids in [[early['id']], *([[]] * 26), [file['id'], sound['id']]]:
                await ws.send(json.dumps({'type':'user_message', 'text':'@say Received', 'attachments':ids}))
                while True:
                    event = json.loads(await asyncio.wait_for(ws.recv(), 5))
                    assert event['type'] != 'error', event
                    if event['type'] == 'created':
                        cid = event['conversation']['id']
                    if event['type'] == 'turn_done':
                        break
            await ws.send(json.dumps({'type':'open', 'id':cid}))
            tail = json.loads(await ws.recv())
            assert tail['item_start'] > 0 and early['id'] not in json.dumps(tail['items'])
        gallery_path = f'/api/conversations/{cid}/files'
        assert httpx.get(BASE + gallery_path).status_code == 401
        assert [f['id'] for f in client.get(gallery_path).raise_for_status().json()['items']] == [early['id'], file['id'], sound['id']]
        partial = client.get('/api/attachments/' + file['id'], headers={'Range': 'bytes=0-6'})
        assert partial.status_code == 206 and partial.content == b'Project'
    async with async_playwright() as pw:
        browser = await pw.chromium.launch()
        for device, width, height in [('desktop', 1280, 800), ('mobile', 390, 844)]:
            page = await browser.new_page(viewport=dict(width=width, height=height), locale='en-US')
            errors = []
            page.on('pageerror', lambda e: errors.append(str(e)))
            await page.add_init_script(f"localStorage.setItem('flutter.core.url', JSON.stringify('{BASE}'));"
                                       f"localStorage.setItem('flutter.core.token', JSON.stringify('{token}'));")
            async def visit(path):
                await page.goto(BASE + path)
                await page.wait_for_selector('flt-semantics-placeholder', state='attached')
                await page.evaluate("document.querySelector('flt-semantics-placeholder').click()")
                await page.wait_for_url(BASE + path, timeout=6000)
            await visit('/files')
            host = page.locator('flt-semantics-host')
            try:
                report = host.get_by_label('report.csv', exact=False).or_(host.get_by_text('report.csv', exact=False)).first
                await report.wait_for(timeout=6000)
                for name, choice in [('Filters', 'Received'), ('Unlimited', '1 year')]:
                    if name == 'Unlimited':
                        await visit('/settings/files')
                        # Wait for the settings transition to finish before targeting the select.
                        await host.get_by_role("button", name="Retention period Unlimited").wait_for(timeout=6000)
                        await page.wait_for_timeout(400)
                    await host.get_by_role('button', name=name, exact=False).last.click(timeout=3000)
                    option = host.get_by_text(choice, exact=True).or_(host.get_by_label(choice, exact=True)).first
                    await option.wait_for(timeout=3000)
                    # Keep the hover tooltip off the trigger: otherwise Escape
                    # dismisses that tooltip instead of the open popover.
                    await page.mouse.move(1, 1)
                    for scheme in ['dark', 'light']:
                        await page.emulate_media(color_scheme=scheme)
                        await page.wait_for_timeout(350)
                        await page.screenshot(path=OUT / f'{device}-{name}-{scheme}.png')
                    if device == 'mobile':
                        await page.go_back()
                    else:
                        await page.keyboard.press('Escape')
                    await option.wait_for(state='hidden', timeout=3000)
                    if name == 'Unlimited':
                        await visit('/files')
                        await report.wait_for(timeout=6000)
                    assert page.url == BASE + '/files', page.url
                async with page.expect_response(lambda r: r.url.endswith(wave_path) and r.status == 200, timeout=10000):
                    await page.reload()
                    await page.wait_for_selector('flt-semantics-placeholder', state='attached')
                    await page.evaluate("document.querySelector('flt-semantics-placeholder').click()")
                await report.wait_for(timeout=4000)
                await page.wait_for_timeout(400)
                await page.screenshot(path=OUT / f'{device}-gallery.png')
                await report.click(timeout=4000)
                tools = host.get_by_role('group', name='File tools')
                # Flutter may merge the live readout into the toolbar's accessible name.
                def gallery_position(total):
                    named = host.get_by_role('group', name=re.compile(rf'^File tools\s+2 \/ {total}(?:\s|$)'))
                    return named.or_(tools.get_by_text(f'2 / {total}', exact=True)).first

                await tools.wait_for(timeout=4000)
                for scheme in ['dark', 'light']:
                    await page.emulate_media(color_scheme=scheme)
                    await page.wait_for_timeout(300)
                    await page.screenshot(path=OUT / f'{device}-{scheme}.png')
                # Narrow tool rails fold secondary commands into the overflow menu.
                source = host.get_by_role('button', name='Source', exact=True)
                if not await source.count():
                    await tools.get_by_role('button', name='More', exact=True).click(timeout=3000)
                    source = host.get_by_role('checkbox', name='Source', exact=True)
                    await source.wait_for(timeout=3000)
                    await page.wait_for_timeout(350)
                before = await tools.bounding_box()
                await source.first.click(timeout=3000)
                await host.locator('[aria-label*="report.csv"]').get_by_role('table').wait_for(state='hidden', timeout=3000)
                # The rail stays where it was when the body switches to source.
                assert await tools.bounding_box() == before
                # In a narrow desktop split the header also has an overflow menu.
                download_button = host.get_by_role('button', name='Download', exact=True)
                if not await download_button.count():
                    viewer = host.locator('[aria-label*="report.csv"]').filter(has=page.get_by_role('button', name='Close', exact=True))
                    await viewer.get_by_role('button', name='More', exact=True).first.click(timeout=3000)
                async with page.expect_download(timeout=4000) as download:
                    await host.get_by_role('button', name='Download', exact=True).first.click()
                assert (await (await download.value).path()).read_bytes() == payload
                await host.get_by_role('button', name='Close', exact=True).first.click()
                await report.wait_for(timeout=4000)
                async def attach_preview():
                    await tools.wait_for(timeout=6000)
                    box = await tools.bounding_box()
                    await page.mouse.click(box['x'] + box['width'] / 2, box['y'] - 140, button='right')
                    action = host.get_by_text('Attach to message', exact=True).or_(host.get_by_label('Attach to message', exact=True)).first
                    await action.wait_for(timeout=3000)
                    for scheme in ['dark', 'light']:
                        await page.emulate_media(color_scheme=scheme)
                        await page.wait_for_timeout(350)
                        await page.screenshot(path=OUT / f'{device}-attach-{scheme}.png')
                    await action.click(timeout=3000)
                    await page.wait_for_timeout(450)
                    await page.screenshot(path=OUT / f'{device}-attached.png')
                if device == 'mobile':
                    await visit('/c/' + cid)
                    # The chat opens at its tail. A newer file can fill a phone
                    # screen, so scroll back to this one like a reader would.
                    await report.wait_for(timeout=5000)
                    await page.mouse.move(width / 2, height / 2)
                    for _ in range(20):
                        box = await report.bounding_box()
                        if box and box['y'] >= 80:
                            break
                        await page.mouse.wheel(0, -120)
                        await page.wait_for_timeout(150)
                    await report.click(timeout=5000)
                    await attach_preview()
                    await tools.wait_for(state='hidden', timeout=4000)
                if device == 'desktop':
                    await visit('/c/' + cid)
                    # A transient metadata failure must not strand the viewer on
                    # the current chat page. No scrolling or transcript paging.
                    await page.route('**' + gallery_path + '*', lambda route: route.fulfill(status=503, json={}), times=1)
                    await report.wait_for(state='visible', timeout=5000)
                    await report.click(no_wait_after=True, timeout=5000)
                    await gallery_position(3).wait_for(timeout=6500)
                    await tools.get_by_role('button', name='Previous file').click(timeout=3000)
                    await host.get_by_role('banner', name='earliest.txt').wait_for(timeout=4000)
                    await host.get_by_text('First page', exact=False).or_(host.get_by_label('First page', exact=False)).first.wait_for(timeout=5000)
                    await page.screenshot(path=OUT / 'first-page-file.png')
                    await attach_preview()
                    await tools.get_by_role('button', name='Next file').click(timeout=3000)
                    await host.get_by_role('banner', name='report.csv').wait_for(timeout=4000)
                    await tools.wait_for(timeout=4000)
                    await host.get_by_role('button', name='New chat', exact=True).first.click()
                    await page.wait_for_url(lambda u: '/c/' not in u, timeout=4000)
                    await tools.wait_for(state='hidden', timeout=4000)
                    await visit(page.url[len(BASE):])
                    await host.get_by_role('textbox').last.wait_for(timeout=5000)
                    assert await tools.count() == 0
                    await page.screenshot(path=OUT / 'new-chat.png')
                    await visit('/c/' + cid)
                    await tools.wait_for(timeout=5000)
                    await report.wait_for(timeout=4000)
                    await gallery_position(3).wait_for(timeout=5000)
                    await page.screenshot(path=OUT / 'restored-gallery.png')
                    # Add a file to the original conversation from a second client.
                    async with httpx.AsyncClient(base_url=BASE, headers={'authorization': 'Bearer ' + token}) as other:
                        note = (await other.post('/api/attachments?name=latest.txt', content=b'Latest')).raise_for_status().json()
                    async with websockets.connect(BASE.replace('http', 'ws', 1) + '/ws?token=' + token) as peer:
                        await peer.send(json.dumps({'type':'open', 'id':cid}))
                        assert json.loads(await peer.recv())['type'] == 'opened'
                        await peer.send(json.dumps({'type':'user_message', 'text':'@say Added', 'attachments':[note['id']]}))
                        await gallery_position(4).wait_for(timeout=6000)
                    await report.wait_for(timeout=4000)
                    await page.screenshot(path=OUT / 'live-gallery.png')
                    await host.get_by_role('button', name='Close', exact=True).first.click()
                    await tools.wait_for(state='hidden', timeout=4000)
                    await wait_panel_closed(page, cid)
                    await visit('/c/' + cid)
                    await report.wait_for(timeout=4000)
                    assert await tools.count() == 0
                assert not errors, errors
                print(device, 'OK')
            except Exception:
                print(errors, await page.locator('body').aria_snapshot())
                raise
            await page.close()
        await browser.close()


asyncio.run(main())
