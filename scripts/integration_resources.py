"""Suite requirements shared by preview, image preparation, stacks and teardown."""

from dataclasses import dataclass


@dataclass(frozen=True)
class Resources:
    web: bool = False
    mock_llm: bool = False
    mcp_ttl: int | None = None
    test_site: bool = False
    browser: bool = False  # Server CDP, independent of host Playwright.
    envd: bool = False
    module: bool = False
    external: bool = False
    native_module: bool = False
    native_envd: bool = False


STATIC = {'ui-models', 'ui-motion'}

WEB_CHAT = Resources(web=True, mock_llm=True)
WEB_ENV = Resources(web=True, mock_llm=True, envd=True)
CHAT = Resources(mock_llm=True)
WEB = Resources(web=True)

# Declare every leaf explicitly: a new suite must choose its own fixtures.
SUITE_RESOURCES = {
    'android': CHAT,
    'desktop-windows': CHAT,
    'desktop-linux': CHAT,
    'queue': CHAT,
    'vault': Resources(native_module=True),
    'mcp-refresh': Resources(mcp_ttl=2),
    'browser': Resources(browser=True, module=True, test_site=True),
    'e2e': Resources(mock_llm=True, mcp_ttl=3600, test_site=True, browser=True, envd=True,
                     native_envd=True),
    # external_check owns the mock process and storage lifecycle.
    'external': Resources(external=True, mock_llm=True),
    'ui-subagents': WEB_ENV,
    'ui-instructions': WEB_CHAT,
    'ui-turns': WEB_CHAT,
    'ui-history': WEB_CHAT,
    'ui-context': WEB_ENV,
    'ui-drop': WEB,  # Uses setup defaults but never sends the draft.
    'ui-files': WEB_CHAT,
    'ui-models': WEB,
    'ui-flows': WEB_CHAT,
    'ui-flows-phone': WEB,  # Skips provider setup.
    'ui-tour': WEB_ENV,
    'ui-tour-settings': WEB_CHAT,
    'ui-tour-settings-extra': WEB_CHAT,  # Wide Settings opens model discovery first.
    'ui-requests': WEB_ENV,
    'ui-mcp': Resources(web=True, mock_llm=True, mcp_ttl=3600),
    'ui-browser': Resources(web=True, mock_llm=True, browser=True, test_site=True),
    'ui-projects': WEB_ENV,
    'ui-motion': WEB,
}

ENVD_SUITES = {name for name, spec in SUITE_RESOURCES.items() if spec.envd}


def requirements(name: str) -> Resources:
    try:
        return SUITE_RESOURCES[name.partition('*')[0]]
    except KeyError:
        raise ValueError(f'unknown suite {name}') from None


def image_services(names) -> dict[str, str]:
    """Compose build targets and corresponding run-local image suffixes."""
    specs = [requirements(name) for name in names]
    services = {'core': 'server'}
    if any(s.browser for s in specs):
        services['browser'] = 'browser'
    if any(s.envd for s in specs):
        services['test-envd'] = 'test-envd'
    if any(s.module for s in specs):
        services['test-module'] = 'test-module'
    return services


def describe(name: str) -> str:
    spec = requirements(name)
    parts = ['core + web (Playwright)' if spec.web else 'core (API only)']
    for enabled, label in ((spec.browser, 'browser (Chromium/CDP)'), (spec.envd, 'test-envd'),
                           (spec.module, 'test-module'), (spec.mock_llm, 'mock_llm'),
                           (spec.mcp_ttl, 'MCP'), (spec.test_site, 'test_site'),
                           (spec.native_module, 'native module_check'), (spec.native_envd, 'native envd'),
                           (spec.external, 'PostgreSQL + Moto S3')):
        if enabled:
            parts.append(label)
    return ', '.join(parts)
