"""Guard provider setup against anything but the suite's mock LLM."""
import os
import re


def require_mock_url(url):
    native = os.environ.get('UNUM_TEST_TRANSPORT') == 'native'
    host = '127.0.0.1' if native else 'host.docker.internal'
    port = os.environ.get('MOCK_LLM_PORT', '')
    if (not re.fullmatch(r'[1-9][0-9]{0,4}', port) or int(port) > 65535
            or url != f'http://{host}:{port}/v1'):
        raise RuntimeError('requires the isolated mock LLM fixture')
    return url
