"""Plan parallel integration prerequisites; each job runs its steps in order."""

import os
import sys
from pathlib import Path

from integration_resources import image_services, requirements
from integration_native import linux_build
from verify_host import native


def _step(*args, cwd='.', **overrides):
    argv, extra = native(args)
    return cwd, argv, {**extra, **overrides}


def prerequisites(names: list[str], full: bool, env: dict) -> dict[str, list[tuple[str, list[str], dict]]]:
    """Return only per-step overrides; the caller supplies env to every process."""
    suites = {name.partition('*')[0] for name in names}
    specs = [requirements(name) for name in suites]
    env_file = env.get('ENV_FILE') or os.devnull
    compose = ['docker', 'compose', '--env-file', env.get('UNUM_COMPOSE_EMPTY', os.devnull), '-f', 'deploy/compose.yaml']
    services = image_services(suites)
    if 'test-envd' in services:
        compose.extend(['-f', 'deploy/compose.envd-test.yaml'])
    if 'test-module' in services:
        compose.extend(['-f', 'deploy/compose.module-test.yaml'])
    compose.append('build')
    if not any(spec.web for spec in specs):
        compose.extend(['--build-arg', 'WEB_STAGE=no-web'])
    compose.extend(services)
    jobs = {'images': [_step(*compose, ENV_FILE=env_file)]}

    desktop = 'desktop-linux' in suites  # Windows adapter builds its own bundle.
    if full:
        jobs['renderer'] = [_step('uv', 'run', '-q', 'scripts/ui/renderer_gate.py')]
        jobs['query-boundary'] = [_step('python3', 'scripts/check_queries.py')]
        jobs['rust'] = [
            _step('cargo', 'fmt', '--all', '--check'),
            _step('cargo', 'clippy', '--workspace', '--all-targets', '--', '-D', 'warnings'),
            _step('cargo', 'test', '--workspace'),
        ]
    if full or any(spec.native_module for spec in specs):
        jobs.setdefault('rust' if full else 'module-check', []).append(
            _step('cargo', 'build', '-p', 'unum-core', '--example', 'module_check'))
    if full or any(spec.native_envd for spec in specs):
        jobs.setdefault('rust' if full else 'envd', []).append(_step('cargo', 'build', '-p', 'envd'))
    if not (full or desktop):
        return jobs

    # Keep all consumers of the Flutter output tree in one job. The desktop
    # bundle needs release envd before CMake runs, not just before suite launch.
    app = jobs['flutter' if full else 'desktop-build'] = [_step('cargo', 'build', '-p', 'unum-core')]
    target = Path(env.get('CARGO_TARGET_DIR') or 'target').resolve()
    suffix = '.exe' if sys.platform == 'win32' else ''
    server = str(target / 'debug' / ('unum-server' + suffix))
    if full:
        if not Path('app/.dart_tool/package_config.json').exists():
            app.append(_step('flutter', 'pub', 'get', '--enforce-lockfile', cwd='app'))
        if not Path('app/lib/src/l10n/generated/app_localizations.dart').exists():
            app.append(_step('flutter', 'gen-l10n', cwd='app'))
        app.extend([
            _step('dart', 'format', '--output=none', '--set-exit-if-changed', 'lib', 'test', cwd='app'),
            _step('flutter', 'analyze', cwd='app'),
            _step('scripts/ui-check', '--strict'),
            _step('flutter', 'test', cwd='app', UNUM_TEST_SERVER=server),
        ])
    release = _step('cargo', 'build', '--release', '-p', 'envd')
    if desktop:
        app.extend([
            release,
            linux_build(_step, target, server),
        ])
    else:
        jobs['rust'].append(release)
    return jobs
