"""Integration leaves, run from the worktree root with a per-stack environment."""

import integration_native as host
from integration_resources import ENVD_SUITES as ENVD_SUITES


# Insertion order is the full regression order. External storage is opt-in.
# Python entries are uv script paths (relative to scripts/) and argv templates.
_FULL = {
    'ui-subagents': ('ui/subagents.py', '{BASE}', 'DEV-SETUP', '{OUT}'),
    'ui-instructions': ('ui/instructions.py', '{BASE}', 'DEV-SETUP', '{OUT}'),
    'ui-turns': ('ui/turns.py', '{BASE}', 'DEV-SETUP', '{OUT}'),
    'ui-history': ('ui/history.py', '{BASE}', 'DEV-SETUP', '{OUT}'),
    'ui-context': ('ui/context.py', '{BASE}', 'DEV-SETUP', '{OUT}'),
    'ui-drop': ('ui/chat_drop.py', '{BASE}', 'DEV-SETUP', '{OUT}'),
    'ui-files': ('ui/file_viewer.py', '{BASE}', '{OUT}'),
    'ui-models': ('ui/chat_models.py', '{BASE}', '{OUT}/ui-models.out'),
    'ui-flows': ('ui/flows.py', '{BASE}', 'DEV-SETUP', '00000000', 'desktop'),
    'ui-tour': ('ui/tour.py', '{BASE}', 'DEV-SETUP', '{OUT}', '--chat', '--part', 'setup'),
    'ui-tour-settings': ('ui/tour.py', '{BASE}', 'DEV-SETUP', '{OUT}', '--part', 'settings'),
    'ui-tour-settings-extra': ('ui/tour.py', '{BASE}', 'DEV-SETUP', '{OUT}', '--part', 'settings-extra'),
    'e2e': ('e2e.py', '{BASE}', 'DEV-SETUP'),
    'queue': ('queue_check.py', '{BASE}', 'DEV-SETUP'),
    'ui-flows-phone': ('ui/flows.py', '{BASE}', 'DEV-SETUP', '00000000', 'phone'),
    'ui-requests': ('ui/requests.py', '{BASE}', '{OUT}'),
    'ui-mcp': ('ui/mcp.py', '{BASE}', '{OUT}'),
    'ui-browser': ('ui/browser.py', '{BASE}', '{OUT}'),
    'ui-projects': ('ui/projects.py', '{BASE}', '{OUT}'),
    'ui-motion': ('ui/motion.py', '{BASE}', '{OUT}/ui-motion.out'),
    'browser': ('browser_check.py',),
    'vault': ('vault_check.py',),
    'mcp-refresh': ('mcp_refresh_check.py',),
}
EXTERNAL = ('uv', 'run', '-q', 'scripts/external_check.py', '--reserved')
ORDER = [*host.NATIVE, *_FULL]
SUITES = set(ORDER) | {'external'}


def unsupported(name: str) -> str | None:
    if name not in SUITES:
        raise ValueError(f'unknown suite {name}')
    return host.unsupported(name) if name in host.NATIVE else None


def command(name: str, env: dict[str, str]) -> list[str]:
    if reason := unsupported(name):
        raise ValueError(f'{name}: {reason}')
    if name in host.NATIVE:
        return host.command(name, env)
    if name == 'external':
        return list(EXTERNAL)
    script, *args = _FULL[name]
    return ['uv', 'run', '-q', 'scripts/' + script, *(arg.format_map(env) for arg in args)]
