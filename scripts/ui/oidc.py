# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright", "cryptography"]
# ///
"""Exercise the server-rendered approval form against the local mock provider."""
import asyncio
import hashlib
from pathlib import Path
import secrets
import socket
import sys
import tempfile
import threading

from cryptography.hazmat.primitives.asymmetric import rsa
from playwright.async_api import async_playwright

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import mock_oidc as mock


async def exercise():
    out = Path('out/oidc')
    out.mkdir(parents=True, exist_ok=True)
    async with async_playwright() as pw:
        browser = await pw.chromium.launch()
        for locale, approve, decline in [('ko-KR', '로그인 승인', '거절'),
                                         ('en-US', 'Approve sign-in', 'Decline'),
                                         ('ja-JP', 'ログインを許可', '拒否')]:
            page = await browser.new_page(locale=locale)
            page.set_default_timeout(4000)
            for accept in (True, False):
                verifier = secrets.token_hex(32)
                device = 'Work laptop <test> & 개인 기기'
                start = mock.call('auth/oidc/start', dict(native=True, device_name=device,
                    challenge=hashlib.sha256(verifier.encode()).hexdigest()))
                req = dict(transaction_id=start['transaction_id'], verifier=verifier)
                response = await page.goto(start['authorization_url'])
                assert response.ok and response.headers['cache-control'] == 'no-store'
                assert "frame-ancestors 'none'" in response.headers['content-security-policy']
                assert await page.locator('bdi').inner_text() == device
                assert await page.locator('.code').inner_text() == start['confirmation']
                assert mock.call('auth/oidc/exchange', req)['status'] == 'pending'
                approval = await page.locator('input[name=approval]').input_value()
                if accept:
                    for size, w, h in [('desktop', 1280, 800), ('mobile', 390, 844)]:
                        await page.set_viewport_size({'width': w, 'height': h})
                        for scheme in ('dark', 'light'):
                            await page.emulate_media(color_scheme=scheme)
                            assert await page.evaluate('document.documentElement.scrollWidth <= innerWidth')
                            await page.screenshot(path=out / f'{locale}-{size}-{scheme}.png')
                action = 'approve' if accept else 'decline'
                await page.get_by_role('button', name=approve if accept else decline, exact=True).click()
                await page.wait_for_url(mock.origin + '/api/auth/oidc/' + action)
                assert await page.locator('form').count() == 0
                await page.screenshot(path=out / f'{locale}-{action}.png')
                replay = await page.request.post(mock.origin + '/api/auth/oidc/approve', form={'approval': approval})
                assert replay.status == 403 and 'text/html' in replay.headers['content-type']
                if accept:
                    assert mock.call('auth/oidc/exchange', req)['status'] == 'setup'
                mock.call('auth/oidc/exchange', req, 403)
            await page.close()
        await browser.close()


if __name__ == '__main__':
    mock.key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    mock.codes, mock.overrides = {}, {}
    server = mock.ThreadingHTTPServer(('127.0.0.1', 0), mock.Provider)
    mock.issuer = f'http://127.0.0.1:{server.server_port}'
    threading.Thread(target=server.serve_forever, daemon=True).start()
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        mock.origin = f'http://127.0.0.1:{sock.getsockname()[1]}'
    with tempfile.TemporaryDirectory() as mock.tmp:
        mock.secret = mock.tmp + '/secret'
        Path(mock.secret).write_text('mock')
        proc = mock.run('oidc')
        try:
            asyncio.run(exercise())
            print('OIDC approval, decline, replay and localized layouts passed')
        finally:
            proc.terminate()
            proc.wait()
            server.shutdown()
