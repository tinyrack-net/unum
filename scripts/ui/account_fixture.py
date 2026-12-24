"""Signed-in account wire shape for offline Playwright routes (no credentials)."""


def account():
    return dict(id='fixture-account', email='fixture@example.invalid', display_name='Fixture',
                role='admin', status='active', has_password=True, has_oidc=False)
