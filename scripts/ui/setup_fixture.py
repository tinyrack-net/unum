"""Complete first-run setup against an isolated stack with its mock model."""

import threading
from http.server import BaseHTTPRequestHandler, HTTPServer

import httpx


class _NoModels(BaseHTTPRequestHandler):
    """An endpoint without a model list, for suites that never start an LLM."""

    def do_GET(self):
        self.send_response(404)
        self.send_header('Content-Length', '0')
        self.end_headers()

    def log_message(self, *args):
        pass


def setup_offline(base, code, password='00000000', device='test', model='mock-model'):
    """Connect a model that is listed nowhere and return the session token."""
    with HTTPServer(('127.0.0.1', 0), _NoModels) as server, httpx.Client(base_url=base, timeout=30) as client:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            access = dict(setup_code=code)
            draft = client.post('/api/llm/connections/check', json=dict(setup=access, connection=dict(
                kind='preset', preset='ollama', base_url=f'http://127.0.0.1:{server.server_port}/v1',
            ))).raise_for_status().json()
            assert draft['listing'] == 'unsupported', draft['listing']
            return client.post('/api/setup', json=dict(
                email='admin@localhost.invalid', password=password, device_name=device, **access,
                connection=dict(draft_id=draft['draft_id'], default_model=model),
            )).raise_for_status().json()['token']
        finally:
            server.shutdown()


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
