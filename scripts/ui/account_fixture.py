"""Signed-in account wire shape for offline Playwright routes (no credentials)."""
import json
from pathlib import Path


def status():
    return json.loads(Path(__file__).with_name('status.json').read_text(encoding='utf-8'))


def account():
    return dict(id='fixture-account', email='fixture@example.invalid', display_name='Fixture',
                role='admin', status='active', has_password=True, has_oidc=False)
