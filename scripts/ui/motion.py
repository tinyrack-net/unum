# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright", "pillow", "av"]
# ///
"""Record every action separately in a phone navigation trace, without a live account."""
from account_fixture import account as fixture_account
import asyncio
from pathlib import Path
import re
import sys
from urllib.parse import urlsplit

import av
from PIL import ImageChops, ImageStat
from playwright.async_api import async_playwright


async def main(base, output):
    out = Path(output)
    out.mkdir(exist_ok=True, parents=True)
    responses = {'/api/me': fixture_account(), '/api/status': dict(name='Unum', version='test', configured=True, auth=dict(mode='password'),
                 llm_defaults=dict(base_url='', model='', has_key=False, presets=[])),
                 '/api/conversations/page': dict(items=[], next_cursor=None),
                 '/api/settings/chat': dict(defaultSendMode='steer', steeringMode='all', followUpMode='one-at-a-time'),
                 '/api/schedules/unread': 0, '/api/settings/features': {},
                 '/api/agents': dict(revision=0, default_id='unum', agents=[dict(
                     id='unum', name='Unum', description='General-purpose assistant', instructions='', model=None,
                     allow_subagent=True, permissions={}, agent_edit=False, enabled=True)]),
                 '/api/settings/providers': {'providers': [], 'presets': []}}

    async def fixture(route):
        await route.fulfill(json=responses.get(urlsplit(route.request.url).path, []))

    async with async_playwright() as p:
        browser = await p.chromium.launch()
        size = dict(width=390, height=844)
        ctx = await browser.new_context(viewport=size, color_scheme='dark', has_touch=True,
                                        record_video_dir=out, record_video_size=size)
        page = await ctx.new_page()
        page.set_default_timeout(5000)
        await page.route('**/api/**', fixture)
        await page.route_web_socket(re.compile('.*'), lambda ws: None)
        await page.add_init_script("localStorage.setItem('flutter.core.url', JSON.stringify(location.origin));"
                                   "localStorage.setItem('flutter.core.token', JSON.stringify('fixture'));")
        await page.goto(base)
        await page.locator('flt-semantics-placeholder').wait_for(state='attached', timeout=15000)
        await page.evaluate("document.querySelector('flt-semantics-placeholder').click()")
        host = page.locator('flt-semantics-host')

        def button(label):
            return host.get_by_role('button', name=label, exact=True).first

        try:
            await button('Open navigation').wait_for()
        except Exception:
            print('Initial fixture UI:', (await host.aria_snapshot())[:900], flush=True)
            raise
        # A small marker in the video attributes frames to actions even when a
        # transition is completely missing. Exclude it from pixel comparisons.
        await page.evaluate('''() => {
          const m = document.createElement('div'); m.id = 'motion-marker';
          m.style.cssText = 'position:fixed;top:0;right:0;width:24px;height:24px;z-index:99999;pointer-events:none';
          document.body.appendChild(m);
        }''')
        steps = [('drawer', 'Open navigation'), ('editor', 'Add project'), ('editor back', 'Back'),
                 ('settings', 'Settings'), ('category', re.compile(r'^Skills\b')),
                 ('header back', 'Back to settings'), ('category again', re.compile(r'^Skills\b')),
                 ('browser back', None), ('leave settings', 'Back')]
        for i, (name, label) in enumerate(steps, 1):
            if label:
                await button(label).wait_for()
            await page.evaluate('v => document.querySelector("#motion-marker").style.background = `rgb(${v},${v},${v})`', i*24)
            await page.wait_for_timeout(100)
            if label:
                await button(label).tap()
            else:
                await page.go_back()
            await page.wait_for_timeout(480)
            await page.screenshot(path=out / f'{i}.png')
        await button('Open navigation').wait_for()
        await page.evaluate('document.querySelector("#motion-marker").style.background = "#fff"')
        await page.wait_for_timeout(120)
        await page.evaluate('document.querySelector("#motion-marker").remove()')
        # Exercise real touches, not a semantics activation. A cancelled drag
        # must leave the URL stack unchanged; Back closes a committed drawer.
        cdp = await ctx.new_cdp_session(page)
        await host.evaluate('el => el.inert = true')
        history = await page.evaluate('history.length')
        for end in (135, 305):
            for x in range(35, end + 1, 10):
                await cdp.send('Input.dispatchTouchEvent', dict(
                    type='touchStart' if x == 35 else 'touchMove', touchPoints=[dict(x=x, y=395)]))
                if x == 135:
                    await page.screenshot(path=out / 'drag.png')
            await page.wait_for_timeout(100)
            await cdp.send('Input.dispatchTouchEvent', dict(type='touchEnd', touchPoints=[]))
            await page.wait_for_timeout(480)
            if end == 135:
                assert await page.evaluate('history.length') == history
                await button('Open navigation').wait_for(state='attached')
        await host.evaluate('el => el.inert = false')
        await button('Add project').wait_for()
        await page.go_back()
        await button('Open navigation').wait_for()
        await page.wait_for_timeout(300)
        for width, device in [(390, 'phone'), (1280, 'desktop')]:
            await page.set_viewport_size(dict(width=width, height=844))
            if device == 'phone':
                await button('Open navigation').tap()
            await button('Add project').click()
            for theme in ['dark', 'light']:
                await page.emulate_media(color_scheme=theme)
                await page.wait_for_timeout(350)
                await page.screenshot(path=out / f'{device}-{theme}.png')
            if device == 'phone':
                await button('Back').tap()
                await button('Settings').wait_for()
                await page.go_back()
                await button('Open navigation').wait_for()
                await page.wait_for_timeout(300)
            else:
                await page.keyboard.press('Escape')
                await button(re.compile(r"^Settings(?: Ctrl\+,)?$")).wait_for()
                await button("Add project").wait_for()
        await ctx.close()
        await browser.close()
    counts = [0]*len(steps)
    previous = None
    last_step = -1
    with av.open(str(await page.video.path())) as video:
        for frame in video.decode(video=0):
            image = frame.to_image().convert('RGB')
            level = image.getpixel((378, 12))
            if last_step == len(steps) - 1 and min(level) > 245:
                break
            index = round(level[0]/24)-1
            if index < last_step or index > last_step + 1:
                continue
            if max(level) - min(level) > 8 or abs(level[0] - (index+1)*24) > 5:
                continue
            last_step = index
            body = image.crop((0, 28, 390, 804))
            if previous and previous[0] == index and 0 <= index < len(steps):
                diff = ImageChops.difference(previous[1], body)
                if sum(ImageStat.Stat(diff).mean) > 1:
                    counts[index] += 1
            previous = index, body
    for (name, _), count in zip(steps, counts):
        print(f'{name}: {count} changing frames')
    assert min(counts) >= 3, 'missing or abrupt transition'


asyncio.run(main(*sys.argv[1:]))
