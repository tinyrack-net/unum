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
            'email': 'admin@localhost.invalid', 'setup_code': CODE, 'password': PASSWORD, 'device_name': 'drop-test',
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
        # Actual Chromium clipboard paste; granting write only ensures that
        # attachments don't depend on navigator.clipboard.read permission.
        await page.set_viewport_size({'width': 1280, 'height': 800})
        await page.context.grant_permissions(['clipboard-write'])
        await field.click()
        await page.keyboard.press('Meta+ArrowDown' if sys.platform == 'darwin' else 'Control+End')
        await page.evaluate("""async () => {
            const canvas = document.createElement('canvas');
            canvas.width = 360; canvas.height = 180;
            const ctx = canvas.getContext('2d');
            ctx.fillStyle = '#126e77'; ctx.fillRect(0, 0, 360, 180);
            ctx.fillStyle = '#fff'; ctx.font = 'bold 68px sans-serif';
            ctx.fillText('Unum', 80, 115);
            const png = await new Promise(resolve => canvas.toBlob(resolve));
            await navigator.clipboard.write([new ClipboardItem({
                'image/png': png,
                'text/plain': new Blob(['duplicate-url'], {type:'text/plain'}),
            })]);
        }""")
        async with page.expect_response(lambda r: '/api/attachments?' in r.url) as upload:
            await page.keyboard.press('ControlOrMeta+v')
        assert (await upload.value).ok
        await page.evaluate("""() => {
            const clipboardData = new DataTransfer();
            for (const name of ['paste-a.txt', 'paste-b.txt']) {
                clipboardData.items.add(new File(['content'], name, {type:'text/plain'}));
            }
            document.activeElement.dispatchEvent(new ClipboardEvent('paste', {
                clipboardData, bubbles:true, composed:true, cancelable:true
            }));
        }""")
        await page.evaluate("navigator.clipboard.writeText(' + plain text')")
        await page.keyboard.press('ControlOrMeta+v')
        for _ in range(50):
            snapshot = await host.aria_snapshot()
            if len(uploads) >= 5 and 'plain text' in snapshot:
                break
            await page.wait_for_timeout(100)
        assert len(uploads) == 5 and all(200 <= code < 300 for code in uploads), uploads
        assert 'duplicate-url' not in snapshot and 'plain text' in snapshot, snapshot
        assert 'paste-a.txt' in snapshot and 'paste-b.txt' in snapshot, snapshot
        assert 'screenshot-' in snapshot, snapshot
        for size, w, h in [('desktop', 1280, 800), ('mobile', 390, 844)]:
            await page.set_viewport_size({'width': w, 'height': h})
            for scheme in ['light', 'dark']:
                await page.emulate_media(color_scheme=scheme)
                await page.wait_for_timeout(350)
                await page.screenshot(path=OUT / f'paste-{size}-{scheme}.png')
        await browser.close()


if __name__ == '__main__':
    asyncio.run(main())
