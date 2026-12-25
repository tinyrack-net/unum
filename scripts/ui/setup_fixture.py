"""Complete first-run setup against an isolated stack with its mock model."""

import httpx


def setup(base, code='DEV-SETUP', password='00000000', device='test', **extra):
    """Connect the server environment's endpoint and return the session token."""
    access = dict(setup_code=code)
    with httpx.Client(base_url=base, timeout=30) as client:
        model = client.get('/api/status').raise_for_status().json()['llm_defaults']['model']
        draft = client.post('/api/llm/connections/check', json=dict(
            setup=access, connection=dict(kind='server'))).raise_for_status().json()['draft_id']
        return client.post('/api/setup', json=dict(
            email='admin@localhost.invalid', password=password, device_name=device, **access, **extra,
            connection=dict(draft_id=draft, name='Server', default_model=model),
        )).raise_for_status().json()['token']
