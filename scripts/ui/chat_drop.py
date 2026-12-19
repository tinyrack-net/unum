# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright"]
# ///
"""Run against a fresh stack: uv run scripts/ui/chat_drop.py BASE CODE OUT."""
import asyncio
from playwright.async_api import async_playwright, expect
import sys
from pathlib import Path

BASE, CODE = sys.argv[1:3]
OUT = Path(sys.argv[3])
OUT.mkdir(parents=True, exist_ok=True)
PASSWORD = '00000000'


async def main():
    async with async_playwright() as pw:
        browser = await pw.chromium.launch()
        page = await browser.new_page(locale='ko-KR', viewport={'width': 1280, 'height': 800})
        status = await (await page.request.get(BASE + '/api/status')).json()
        defaults = status['llm_defaults']
        assert defaults['model'] == 'mock-model', 'requires the isolated mock test stack'
        setup = await page.request.post(BASE + '/api/setup', data={
            'setup_code': CODE, 'password': PASSWORD, 'device_name': 'drop-test',
            'use_server_key': True, 'provider': {'name': 'Server', 'preset': 'bifrost',
                'base_url': defaults['base_url'], 'model': defaults['model']}})
        assert setup.ok, setup.status
        token = (await setup.json())['token']
        await page.goto(BASE)
        await page.evaluate('''([url, token]) => {
            localStorage.setItem('flutter.core.url', JSON.stringify(url));
            localStorage.setItem('flutter.core.token', JSON.stringify(token));
        }''', [BASE, token])
        uploads = []
        page.on('response', lambda r: uploads.append(r.status) if '/api/attachments?' in r.url else None)
        await page.reload()
        await page.wait_for_selector('flt-semantics-placeholder', state='attached')
        await page.evaluate("document.querySelector('flt-semantics-placeholder').click()")
        host = page.locator('flt-semantics-host')
        field = host.get_by_role('textbox').last
        await field.click(timeout=5000)
        await page.wait_for_timeout(200)
        await page.keyboard.insert_text('두 파일의 내용을 비교해 줘.')
        label = '여기에 파일을 놓으세요'
        hint = host.get_by_text(label).or_(host.get_by_label(label)).first

        async def drag(kind, x=740, text=False):
            await page.evaluate('''([kind, x, text]) => {
                const dataTransfer = new DataTransfer();
                if (text) dataTransfer.setData('text/plain', 'not a file');
                else for (const name of ['report.csv', 'notes.txt']) {
                    dataTransfer.items.add(new File(['test'], name, {type:'text/plain'}));
                }
                document.elementFromPoint(x, 280).dispatchEvent(new DragEvent(kind, {
                    clientX:x, clientY:280, bubbles:true, composed:true, cancelable:true, dataTransfer
                }));
            }''', [kind, x, text])
            await page.wait_for_timeout(250)

        await drag('dragover', text=True)
        await expect(hint).to_have_count(0)
        await drag('dragenter')
        await drag('dragover')
        await expect(hint).to_have_count(1)
        await drag('dragover', 60)
        await expect(hint).to_have_count(0)
        await drag('dragover')
        await drag('dragleave')
        await expect(hint).to_have_count(0)
        await drag('dragover')
        for scheme in ['light', 'dark']:
            await page.emulate_media(color_scheme=scheme)
            await page.wait_for_timeout(350)
            await page.screenshot(path=OUT / f'drag-{scheme}.png')
        await drag('drop')
        await expect(hint).to_have_count(0)
        for _ in range(30):
            if len(uploads) >= 2:
                break
            await page.wait_for_timeout(100)
        assert len(uploads) == 2 and all(200 <= code < 300 for code in uploads), uploads
        snapshot = await host.aria_snapshot()
        assert 'report.csv' in snapshot and 'notes.txt' in snapshot, snapshot
        assert '두 파일의 내용을 비교해 줘.' in snapshot, snapshot
        for size, w, h in [('desktop', 1280, 800), ('mobile', 390, 844)]:
            await page.set_viewport_size({'width': w, 'height': h})
            for scheme in ['light', 'dark']:
                await page.emulate_media(color_scheme=scheme)
                await page.wait_for_timeout(350)
                await page.screenshot(path=OUT / f'{size}-{scheme}.png')
        await browser.close()


if __name__ == '__main__':
    asyncio.run(main())
