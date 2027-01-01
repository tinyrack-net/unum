"""First-run Flutter semantics shared by the browser drivers."""

from playwright.async_api import Page, expect


async def finish_setup(page: Page, *, skip_model=False):
    """From the picker or selected model, decline every advertised service."""
    host = page.locator('flt-semantics-host')
    status = await page.evaluate("async () => (await fetch('/api/status')).json()")
    services = status.get('setup_connect_origin') is not None
    if skip_model or services:
        action = 'Set up later' if skip_model else 'Continue'
        await host.get_by_role('button', name=action, exact=True).click()
        if not services:
            return

    if services:
        labels = ['Unum Connect']
        if status.get('setup_mobile_supported'):
            labels.append('Mobile notifications')
        toggles = host.get_by_role('switch')
        await expect(toggles).to_have_count(len(labels))
        for label in labels:
            toggle = host.get_by_role('switch', name=label)
            if await toggle.get_attribute('aria-checked') == 'true':
                await toggle.click()
            await expect(toggle).to_have_attribute('aria-checked', 'false')

    await host.get_by_role('button', name='Finish setup', exact=True).click()


async def setup_server_defaults(page: Page, code: str, password: str):
    """Fill the local bootstrap account and select the server's model."""
    host = page.locator('flt-semantics-host')

    async def fill(index, value):
        await host.get_by_role('textbox').nth(index).click()
        await page.wait_for_timeout(200)
        await page.keyboard.press('ControlOrMeta+a')
        await page.keyboard.type(value)

    advance = host.get_by_role('button', name='Continue', exact=True)
    await fill(0, code)
    await advance.click()
    await expect(host.get_by_role('textbox')).to_have_count(3)
    for index, value in enumerate(('admin@localhost.invalid', password, password)):
        await fill(index, value)
    await advance.click()
    await host.get_by_role('button', name='Server defaults', exact=True).click()
    await finish_setup(page)
