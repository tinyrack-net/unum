# /// script
# requires-python = ">=3.11,<3.15"
# dependencies = ["playwright", "pynacl"]
# ///
"""Sealed browser handoff regression. Only synthetic traffic on loopback."""
import argparse
import asyncio
import functools
import json
import threading
import uuid
from pathlib import Path

from nacl.public import Box, PrivateKey, PublicKey
from playwright.async_api import async_playwright, expect

from capture import DEVICES, Handler, ThreadingHTTPServer
from goal import API


async def check(browser, args, url, device, theme):
    width, height = DEVICES[device]
    page = await browser.new_page(viewport=dict(width=width, height=height), color_scheme=theme,
                                  locale='en-US', has_touch=device == 'mobile', service_workers='block')
    page.set_default_timeout(7000)
    await page.add_init_script("""
        localStorage.setItem('flutter.core.url', JSON.stringify(location.origin));
        localStorage.setItem('flutter.core.token', JSON.stringify('fixture'));
    """)
    key = PrivateKey.generate()
    origin = 'https://studio.example'
    opened = asyncio.Queue()
    replies = asyncio.Queue()
    errors = []
    page.on('pageerror', lambda _: errors.append('page error'))
    page.on('console', lambda m: errors.append('console error') if m.type == 'error' else None)

    def socket(ws):
        box = None

        def receive(packet):
            nonlocal box
            if '/ws/browser/' in ws.url:
                if box is None:
                    box = Box(key, PublicKey(packet[:32]))
                    packet = packet[32:]
                    opened.put_nowait((ws, box))
                command = json.loads(box.decrypt(packet))
                if command['type'] != 'resize':
                    replies.put_nowait(command)
                return
            req = json.loads(packet)
            if req['type'] == 'open':
                help_request = dict(kind='browser_help', conversation='release', origin='https://demo.example',
                                    public_key=list(bytes(key.public_key)))
                items = [dict(type='user', text='Review the studio draft.'),
                         dict(type='request', id='help', state=dict(state='pending'), request=help_request)]
                ws.send(json.dumps(dict(type='opened', id=req['id'], request_id=req['request_id'],
                                        items=items, running=True)))
            elif req['type'] == 'ping':
                ws.send('{"type":"pong"}')
        ws.on_message(receive)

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

    async def shot(state):
        await page.mouse.move(1, 1)
        await page.wait_for_timeout(350)  # settle viewer transition
        await page.screenshot(path=args.out / f'{state}-{device}-{theme}.png')

    await page.route('**/*', route_request)
    await page.route_web_socket('**/*', socket)
    host = page.locator('flt-semantics-host')

    def button(label):
        return host.get_by_role('button', name=label, exact=True).last

    try:
        await page.goto(url + '/c/release')
        await page.locator('flt-semantics-placeholder').evaluate('el => el.click()', timeout=20000)
        await button('Open browser').click()
        ws, box = await asyncio.wait_for(opened.get(), 6)

        def emit(seq, dialog, message):
            head = json.dumps(dict(type='dialog', seq=seq, dialog=dialog, message=message)).encode()
            ws.send(bytes(box.encrypt(len(head).to_bytes(4, 'big') + head)))

        for seq, (kind, message, action, accept) in enumerate([
            ('confirm', 'Publish this draft to the team?', 'Cancel', False),
            ('prompt', 'Enter a name for the draft.', 'Send', True),
            ('beforeunload', '', 'Stay', False),
            ('alert', 'Your draft has been saved.', 'Dismiss', False),
        ], 1):
            dialog = dict(kind=kind, id=str(uuid.uuid4()), origin=origin)
            emit(seq, dialog, message)
            if args.before:
                await expect(host).to_contain_text('Connecting to the browser')
                await shot('confirm')
                return
            await expect(button(action)).to_be_in_viewport(ratio=1)
            assert origin in await host.aria_snapshot()
            if kind == 'prompt':
                await host.locator('input').last.click()
                await page.wait_for_timeout(200)  # Flutter attaches the platform input after focus
                await page.keyboard.type('Draft')
                await page.keyboard.press('Enter')
            await shot(kind)
            assert replies.empty()
            await button(action).click()
            reply = await asyncio.wait_for(replies.get(), 5)
            assert reply['type'] == 'dialog' and reply['id'] == dialog['id'] and reply['origin'] == origin
            assert reply['accept'] is accept and reply['text'] == ('Draft' if kind == 'prompt' else None)
        emit(5, None, '')
        await expect(button('Dismiss')).to_be_hidden()
        assert not errors and replies.empty()
        print('PASS', device, theme, flush=True)
    finally:
        await page.close()


async def main(args, url):
    async with async_playwright() as pw:
        browser = await pw.chromium.launch()
        for device in DEVICES:
            for theme in ('light', 'dark'):
                await check(browser, args, url, device, theme)
        await browser.close()


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('out', type=Path)
    parser.add_argument('--before', action='store_true')
    parser.add_argument('--web', type=Path, default=Path('app/build/dialog-after'))
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    with ThreadingHTTPServer(('127.0.0.1', 0), functools.partial(Handler, directory=args.web)) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            asyncio.run(main(args, f'http://127.0.0.1:{server.server_port}'))
        finally:
            server.shutdown()
