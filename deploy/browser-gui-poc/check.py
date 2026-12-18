# /// script
# dependencies = ["playwright", "pillow>=12.1"]
# ///
"""Smoke-test the isolated viewer, immediately after a fresh start."""
from io import BytesIO
from pathlib import Path
import subprocess
import sys
import time

from PIL import Image
from playwright.sync_api import sync_playwright

ROOT = Path(__file__).resolve().parent
OUT = Path(sys.argv[1] if len(sys.argv) > 1 else '/tmp/agent-gui')
OUT.mkdir(parents=True, exist_ok=True)
URL = 'https://127.0.0.1:7090'


def login(page):
    page.goto(URL)
    page.wait_for_url('**/login/')
    password = subprocess.check_output(
        ['docker', 'compose', 'exec', '-T', 'viewer', 'head', '-1', '/run/viewer-password'],
        cwd=ROOT, text=True).strip()
    page.fill('#usernameInput', 'preview')
    page.fill('#passwordInput', password)
    page.click('#loginButton')
    page.wait_for_selector('canvas')
    page.wait_for_function('document.querySelector("canvas").width >= 390')
    page.wait_for_function('document.querySelector("#noVNC_control_bar").getBoundingClientRect().right < 50')


def wait_frame(page, check):
    deadline = time.monotonic() + 6
    while time.monotonic() < deadline:
        frame = Image.open(BytesIO(page.screenshot())).convert('RGB')
        if check(frame):
            return frame
        page.wait_for_timeout(120)
    frame.save(OUT / 'failed.png')
    raise AssertionError('Expected viewer frame not received')


with sync_playwright() as pw:
    browser = pw.chromium.launch()
    page = browser.new_page(ignore_https_errors=True, viewport={'width': 1280, 'height': 800})
    page.set_default_timeout(7000)
    page.goto(URL)
    page.wait_for_url('**/login/')
    assert not page.locator('canvas').count()
    assert not page.evaluate('''() => new Promise(resolve => {
        const ws = new WebSocket('wss://127.0.0.1:7090/websockify', 'binary');
        ws.onopen = () => { ws.close(); resolve(true); };
        ws.onerror = () => resolve(false);
    })''')
    login(page)
    # Only interact with the web viewer. No browser debugging port or host input.
    wait_frame(page, lambda f: max(f.getpixel((856, 410))) < 70)
    page.mouse.click(550, 410)
    page.keyboard.press('Control+a')
    page.keyboard.type('Hello AGENT 7090', delay=40)
    page.mouse.click(880, 414)
    def result_visible(f):
        return sum(1 for r, g, b in f.get_flattened_data()
                   if 215 < r < 236 and g - r > 12 and g > b + 6) > f.width ** 2 / 160

    frame = wait_frame(page, result_visible)
    frame.save(OUT / 'desktop.png')
    page.close()
    mobile = browser.new_page(ignore_https_errors=True, viewport={'width': 390, 'height': 844}, has_touch=True)
    mobile.set_default_timeout(7000)
    login(mobile)
    mobile.wait_for_function('document.querySelector("canvas").getBoundingClientRect().width === 390')
    wait_frame(mobile, result_visible).save(OUT / 'mobile.png')
    mobile.set_viewport_size({'width': 844, 'height': 390})
    mobile.wait_for_function('document.querySelector("canvas").getBoundingClientRect().height === 390')
    wait_frame(mobile, result_visible).save(OUT / 'landscape.png')
    browser.close()
    print('Viewer auth, input, submit and reconnect OK:', OUT)
