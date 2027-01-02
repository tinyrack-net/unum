"""Change-aware front door. All commands run at the worktree root."""

import argparse
import importlib.util
import json
import os
import re
import shutil
import subprocess as sp
import tomllib
from pathlib import Path

from integration_suites import ENVD_SUITES, SUITES, unsupported
from integration_resources import describe
import verify_policy as policy
from verify_host import setup

if __name__ == "__main__":
    setup()

PACKAGES = {
    p.parent.name: tomllib.loads(p.read_text(encoding="utf-8"))["package"]["name"]
    for p in Path("crates").glob("*/Cargo.toml")
}


def changed(base):
    from concurrent.futures import ThreadPoolExecutor

    def tracked():
        # Compare the working tree directly to the merge base, not the index.
        args = ['git', 'diff', '--no-renames', '--name-only', '-z', '--merge-base']
        if base:
            if base.startswith('-'):
                raise SystemExit('Expected a Git revision for --base')
            return sp.check_output([*args, base, '--'])
        try:
            return sp.check_output([*args, 'refs/heads/main', '--'], stderr=sp.PIPE)
        except sp.CalledProcessError as exc:
            # A single-branch checkout may have no main. Never suppress a
            # real diff error (including unrelated or shallow histories).
            if sp.run(['git', 'rev-parse', '-q', '--verify', 'refs/heads/main'],
                      stdout=sp.DEVNULL).returncode != 1:
                raise SystemExit(exc.stderr.decode(errors='replace')) from exc
            return sp.check_output([*args, 'HEAD', '--'])

    with ThreadPoolExecutor(max_workers=1) as pool:
        others = pool.submit(sp.check_output, ['git', 'ls-files', '--others', '--exclude-standard', '-z'])
        paths = tracked() + others.result()
    return sorted(set(paths.decode().split('\0')) - {''})


L10N = Path("app/lib/src/l10n/generated/app_localizations.dart")
PACKAGE_CONFIG = Path("app/.dart_tool/package_config.json")
DIRECTIVE = re.compile(r"^\s*(import|export|part)\s+((?:'|\")[^;]+);", re.MULTILINE)
URI = re.compile(r"(?:'|\")([^'\"]+)(?:'|\")")


def import_graph():
    app = Path("app")
    importers = {}
    for f in [*app.glob("lib/**/*.dart"), *app.glob("test/**/*.dart")]:
        source = f.read_text(encoding='utf-8', errors='replace')
        for kind, clause in DIRECTIVE.findall(source):
            for uri in URI.findall(clause):
                if uri.startswith("package:unum_app/"):
                    target = app / "lib" / uri.removeprefix("package:unum_app/")
                elif ":" in uri:
                    continue
                else:
                    target = Path(os.path.normpath(f.parent / uri))
                importers.setdefault(target, set()).add((f, kind))
    return importers


def widget_users(files, importers=None, *, direct=False):
    """Single-hop imports for iteration; transitive closure for shared code."""
    app = Path('app')
    if importers is None:
        importers = import_graph()
    seen = {Path(f) for f in files}
    stack = list(seen)
    while stack:
        for user, kind in importers.get(stack.pop(), ()):
            if user not in seen:
                seen.add(user)
                if not direct or kind in ('part', 'export'):
                    stack.append(user)
    return sorted(
        f.stem.removesuffix("_test")
        for f in seen
        if f.parent == app / "test" and f.name.endswith("_test.dart") and f.exists()
    )


def _rules(files):
    tasks = set()
    for f in files:
        p = Path(f)
        if p.suffix == ".md":
            continue
        if f == "app/tool/verify_impact.dart":
            tasks.update(["scripts", "dart"])
            continue
        if f == "app/android/.gitignore":
            tasks.add("scripts")
            continue
        if f.startswith(("app/macos/", "app/ios/")):
            continue  # Reported outside the runnable task set by main().
        if f.startswith("app/"):
            tasks.add("dart")
            if f.startswith("app/lib/") and f.endswith(".dart"):
                tasks.add("flutter:control_size_policy")
                tasks.update(["flutter:layout_policy", "flutter:settings_surfaces"])
                if p.name in {"widgets.dart", "reply_fade.dart", "gallery_motion.dart", "streaming_reply.dart"}:
                    tasks.add("flutter:reduced_motion")
                if p.name in {"action_roles.dart", "text_roles.dart"}:
                    tasks.add("flutter:product_roles")
            if f in policy.RENDERER_INPUTS:
                tasks.update(policy.flutter('capture_renderer device_capture static_html'))
                tasks.update(['desktop-linux', 'desktop-windows', 'android', 'renderer'])
                if f.startswith('app/web/'):
                    tasks.add('ui-files')
                    if f == 'app/web/capture_renderer.js':
                        continue
            if f in policy.CAPTURE_HELPERS:
                tasks.update(["flutter:demo", "capture:chat.new"])
                continue
            if f == 'app/test/surface_audit.dart':
                tasks.add('flutter:demo_scenarios')
                continue
            if f.startswith("app/android/"):
                tasks.add("android")
                continue
            if f.startswith("app/windows/"):
                tasks.add("desktop-windows")
                continue
            if f.startswith("app/linux/"):
                tasks.add("desktop-linux")
                continue
            if f.startswith("app/integration_test/"):
                tasks.update(
                    {
                        "android_test": ["android"],
                        "desktop_test": ["desktop-linux", "desktop-windows"],
                        "page_turns": ["android", "desktop-linux", "desktop-windows"],
                        "capsule_native": ["android", "desktop-linux", "desktop-windows"],
                    }.get(p.stem, ["desktop-linux"])
                )
                continue
            if f.startswith("app/test/") and f.endswith("_test.dart") and p.exists():
                if p.parent != Path('app/test'):
                    tasks.add('flutter:all')
                else:
                    tasks.add('flutter:' + p.stem.removesuffix('_test'))
                continue
            if f.startswith("app/lib/src/pages/") or f == "app/lib/src/settings_framework.dart":
                tasks.update(["flutter:settings_architecture", "flutter:ui_contracts"])
            if f.startswith('app/lib/src/protocol/'):
                tasks.update(['rust:unum-proto', 'e2e', 'flutter:graph:' + f])
            if f.startswith('app/lib/src/session/') or p.name == 'session.dart':
                tasks.update(policy.flutter('session_contract session_outage conversation_paging connect_app_session'))
            if tests := policy.domain(f):
                tasks.update(policy.flutter(tests))
                if p.name == 'core_client.dart':
                    tasks.update(['rust:unum-proto', 'e2e', 'flutter:graph:' + f])
                if p.name in ('this_computer.dart', 'wsl_discovery.dart', 'mcp_store.dart'):
                    tasks.add('desktop-windows')
                if p.name in ('this_computer.dart', 'mcp_store.dart'):
                    tasks.add('desktop-linux')
                continue
            if p.name in {"command_lane.dart", "resource_actions.dart", "settings_framework.dart"}:
                tasks.update(["flutter:command_lane", "flutter:resource_actions", "flutter:mcp_command",
                              "flutter:policy_refresh", "flutter:provider_submission", "flutter:settings_architecture"])
            if p.name in {"schedules_page.dart", "schedule_editor.dart"}:
                tasks.update("capture:settings.scheduled-tasks." + mode
                             for mode in ("detail", "edit", "duplicate"))
            if p.name in {"mcp_page.dart", "skills_page.dart"}:
                tasks.update(["flutter:mcp_command", "flutter:resource_actions"])
            if p.name == "settings_page.dart":
                tasks.update(["capture:settings.search", "flutter:settings_first_search"])
            if p.name == "chat_page.dart":
                tasks.add("flutter:chat_first_use")
            if p.name == "mcp_editor.dart":
                tasks.update(["flutter:mcp_first_use", "flutter:mcp_editor", "capture:mcp.create.command"])
            if p.name == "connect_page.dart":
                tasks.add("flutter:first_connection")
            if p.name in ("instructions_page.dart", "global_instructions_page.dart"):
                tasks.update(["capture:agents.edit", "capture:settings.instructions", "flutter:editor_surface",
                              "flutter:agent_profiles", "flutter:global_instructions"])
            if p.name == "skills_page.dart":
                tasks.update(["flutter:asset_documents", "ui-flows"])
            if p.name == "provider_dialog.dart":
                tasks.update(["capture:model.create", "capture:model.edit", "flutter:provider_submission", "ui-flows-phone"])
            if p.name == "schedule_editor.dart":
                tasks.add("flutter:schedule_limits")
            if p.name in {"editor.dart", "mcp_page.dart", "vault_page.dart", "settings_page.dart"}:
                tasks.update(["flutter:mcp_token_submission", "flutter:vault_replace_submission"])
            if p.name in {"settings_framework.dart", "notes_page.dart", "schedules_page.dart"}:
                tasks.update(["flutter:live_notes_capsules_schedules", "flutter:schedule_history_retry"])
            if "/l10n/" in f:
                tasks.update(["l10n", "flutter:localization"])
                continue
            if "/chat/" in f:
                tasks.update(policy.flutter('activity attachments commands file_drop request_card streaming_reply demo_core'))
                if p.stem in {"chat_page", "conversation_transcript", "transcript_scroll", "recent_transcripts"}:
                    tasks.update(["ui-turns", "android", "desktop-linux", "desktop-windows"])
                if p.stem.startswith("request_") or p.stem in {"action_facts", "capsule_approval"}:
                    tasks.update(["flutter:request_forms", "flutter:approval_decision", "flutter:schedule_facts", "flutter:transcript_surface",
                                  "flutter:ui_contracts", "ui-requests", "capture:chat.approval"])
                    tasks.update("capture:chat.request." + kind for kind in
                                 ("questions", "subscriptions", "command", "schedule", "message", "credential", "form", "link", "ledger"))
                if p.stem in {"conversation_transcript", "streaming_reply", "transcript_extent", "transcript_scroll", "chat_layout"}:
                    tasks.update(["flutter:chat_reconnect", "flutter:transcript_scroll", "flutter:transcript_surface",
                                  "capture:chat.waiting", "capture:chat.running"])
                scene = {
                    "attachments": "attachments",
                    "streaming_reply": "streaming",
                    "request_card": "approval",
                    "queue_panel": "queue",
                    "subagent_list": "agents",
                    "conversation_transcript": "tools",
                    "chat_markdown": "markdown",
                    "context_meter": "context",
                }.get(p.stem, "new")
                tasks.add("capture:chat." + scene)
            elif "/files/" in f and p.stem in {"viewer_controls", "viewer_find", "players"}:
                tasks.update(["capture:viewer.gallery", "capture:viewer.code", "flutter:search_surface",
                              "flutter:viewer_layout", "flutter:viewer_find", "flutter:file_viewer_gallery"])
                tasks.add("flutter:graph:" + f)
            elif "/pages/" in f:
                tasks.update(policy.page_tests(f))
                if scene := policy.page_scene(p.stem):
                    tasks.add('capture:' + scene)
            elif f.startswith("app/lib/"):
                tasks.add("flutter:graph:" + f)
                tasks.add("capture:chat.new")
            else:
                tasks.add("flutter:all")
                tasks.add("capture:chat.new")
        elif f.startswith('tools/rebaseline/'):
            tasks.update(['scripts', 'rebaseline', 'external'])
        elif f.startswith("crates/"):
            crate = p.parts[1]
            tasks.add("rust:" + PACKAGES.get(crate, "all"))
            if f in (
                "crates/proto/src/client.rs",
                "crates/core/src/api.rs",
                "crates/core/src/chat.rs",
                "crates/core/src/agent.rs",
            ) or p.stem == "queue" or f.startswith((
                'crates/core/src/api/', 'crates/core/src/chat/', 'crates/core/src/agent/',
            )):
                tasks.add("queue")
            if crate == "proto":
                tasks.update(["dart", "flutter:core_client", "flutter:app_protocol", "e2e"])
            if p.name in ("accounts.rs", "tenants.rs", "suspension.rs", "oidc.rs"):
                tasks.add("accounts")
            if "migration" in f or p.name in ("db.rs", "store.rs"):
                tasks.update(["e2e", "external"])
            if "vault" in f:
                tasks.add("vault")
            if "mcp" in f:
                tasks.update(["ui-mcp", "mcp-refresh"])
            if crate in ("browser-hub", "cdp"):
                tasks.add("browser")
            if crate in ("env-hub", "envd", "runtime") or "/api" in f:
                tasks.add("e2e")
        elif f.startswith("native/") and not p.exists():
            tasks.update(["desktop-linux", "desktop-windows"])
        elif f.startswith("deploy/") or f == ".dockerignore":
            tasks.update(["compose", "e2e"])
        elif f.startswith("scripts/"):
            tasks.add("scripts")
            if f == 'scripts/integration_resources.py':
                tasks.update(['queue', 'mcp-refresh', 'desktop-linux', 'external', 'ui-browser'])
            if f in ("scripts/test_accounts.py", "scripts/mock_oidc.py"):
                tasks.add("accounts")
            if f in ('scripts/external_check.py', 'scripts/external-check.sh', 'scripts/wal_probe.py'):
                tasks.add('external')
            if f in ('scripts/native_integration.py', 'scripts/native_stack.py', 'scripts/native_build.py'):
                tasks.update(['queue', 'vault', 'ui-models', 'ui-mcp'])
            if f in ('scripts/mock_envd.py', 'scripts/ui/env_fixture.py'):
                tasks.add('mock-contract')
                tasks.update(ENVD_SUITES - {'e2e'})
            if f == 'scripts/android_native.py':
                tasks.add('android')
            if f in ('scripts/desktop-build.sh', 'scripts/native_build.py', 'scripts/integration_build.py'):
                tasks.add('desktop-linux')
            if f in ('scripts/windows_native.py', 'scripts/desktop-build.ps1'):
                tasks.add('desktop-windows')
            if f == 'scripts/integration_native.py':
                tasks.update(['android', 'desktop-linux', 'desktop-windows'])
            if f in ('scripts/vault_check.py', 'scripts/vault-check.sh'):
                tasks.add('vault')
            if f in ('scripts/browser_check.py', 'scripts/browser-check.sh'):
                tasks.add('browser')
            if f == "scripts/ui/env_fixture.py":
                tasks.update(ENVD_SUITES)
            if f == 'scripts/ui/status.json':
                tasks.update(['rust:unum-proto', 'flutter:app_protocol'])
            if f in ('scripts/ui/account_fixture.py', 'scripts/ui/status.json'):
                tasks.update(['ui-models', 'ui-motion'])
            if f == "scripts/ui/chat_drop.py":
                tasks.add("ui-drop")
            if f == "scripts/ui/chat_models.py":
                tasks.add("ui-models")
            if f == "scripts/ui/file_viewer.py":
                tasks.add("ui-files")
            if f in ("scripts/module_check.py", "scripts/test.sh") or (
                f.startswith("scripts/integration") and f not in ("scripts/integration_clean.py", "scripts/integration_native.py")
            ):
                tasks.update(["browser", "vault"])
            if f == 'scripts/ui/renderer_gate.py':
                tasks.update(['renderer', 'flutter:capture_renderer'])
            if f == "scripts/ui/capture.py":
                tasks.add("capture:chat.new")
            if f.startswith("scripts/ui/") and "ui-" + p.stem in SUITES:
                tasks.add("ui-" + p.stem)
            if p.stem in ("queue_check", "mock_llm", "e2e"):
                tasks.add("queue")
            if p.stem in ("mock_llm", "e2e"):
                tasks.add("e2e")
        elif f.startswith(".github/"):
            tasks.add("workflows")
        elif f.startswith("Cargo."):
            tasks.update(["rust:all", "e2e"])
        else:
            tasks.add("full")
    return tasks


def coverage(files):
    """Union per-input reasons. A narrower rule must never subtract another file's checks."""
    reasons = {}
    graph_inputs = []

    def add(path, task, why):
        reasons.setdefault(task, set()).add((path, why))

    for path in sorted(set(files)):
        base = _rules([path])

        for task in base:
            if not task.startswith('flutter:graph:'):
                add(path, task, 'domain contract' if policy.domain(path) else 'path rule')
        if path in policy.RENDERER_INPUTS:
            add(path, 'renderer', 'offline browser isolation')
        if policy.audit(path):
            add(path, 'flutter:demo_scenarios', 'shared UI audit')
        elif path.startswith(('app/lib/src/pages/', 'app/lib/src/chat/')) and not policy.domain(path):
            add(path, 'flutter:demo_scenarios', 'final screen audit')
        if policy.screen(path):
            add(path, 'surfaces', 'rendered interaction contract')
        if not path.startswith('app/lib/') or not path.endswith('.dart'):
            continue
        if not Path(path).is_file():
            add(path, 'flutter:all', 'deleted or unknown input')
            continue
        graph_inputs.append((path, 'flutter:graph:' + path in base or path in policy.SHARED_UI))
    # A complete widget run already subsumes every importer. Keep other
    # domains and their reasons even if the broad input sorts last.
    if 'flutter:all' in reasons:
        return {k: v for k, v in reasons.items() if not k.startswith('flutter:') or k == 'flutter:all'}
    if not graph_inputs:
        return reasons
    graph = import_graph()
    for path, transitive in graph_inputs:
        direct = widget_users([path], graph, direct=True)
        for name in direct:
            add(path, 'flutter:' + ('demo_core' if name == 'demo' else name), 'direct import')
        if transitive:
            for name in widget_users([path], graph):
                if name == 'demo_scenarios' and policy.domain(path):
                    continue
                if name not in direct:
                    add(path, 'flutter:' + ('demo_core' if name == 'demo' else name), 'transitive import')
    return reasons


def iteration(reasons):
    # Only defer transitive-only users when every contributing input has
    # a direct test or a reviewed mandatory domain suite. Never downgrade
    # unknown scopes, edited tests, security contracts or native risks.
    focused = {p for entries in reasons.values() for p, why in entries
               if why == 'direct import' or policy.domain(p)}
    return {k: v for k, v in reasons.items() if not (
        k.startswith('capture:') or k == 'surfaces' or
        (k == 'flutter:demo_scenarios' and all(reason != 'path rule' for _, reason in v)) or
        all(why == 'transitive import' and p in focused for p, why in v))}


def select(files):
    return sorted(coverage(files))


def widgets(group):
    names = policy.GROUPS.get(group, group)
    paths = (
        ["test/" + n + "_test.dart" for n in names.split()] if group != "all" else []
    )
    if any(not (Path("app") / p).is_file() for p in paths):
        raise SystemExit("Unknown widget target: " + group)
    return paths


def has_bash():
    # Windows System32 bash.exe starts WSL, not a native syntax checker.
    return os.name != 'nt' and bool(shutil.which('bash'))


def local_plan(tasks):
    """Keep selection exhaustive; apply local policy only to inferred tasks."""
    deferred = sorted(set(tasks) & (SUITES | {"compose", "full"}))
    local = [t for t in tasks if t not in deferred]
    if "scripts" in local:
        deferred.append("test_browser_compose")
        if not has_bash():
            deferred.append("bash-syntax")
    return local, deferred


def commands(tasks, check, *, local=False, transport="container"):
    suites, captures, tests = [], [], []
    if "full" in tasks and not check:
        yield ".", ["scripts/integration.py", "--full"]
        tasks = [
            t
            for t in tasks
            if t.startswith("capture:") or t in ("scripts", "external", "l10n", "surfaces", "accounts", "workflows", "compose", "mock-contract", "rebaseline")
        ]
    if "full" in tasks:
        tasks = sorted((set(tasks) - {"full"}) | {"dart", "scripts", "rust:all", "compose"})
    if "scripts" in tasks:
        yield (
            ".",
            [
                *(["env", "UNUM_LOCAL_DISCOVERY=1"] if local else []),
                "python3",
                "-m",
                "unittest",
                "discover",
                "-s",
                "scripts",
                "-p",
                "test_*.py",
            ],
        )
        yield '.', ['python3', 'scripts/verify.py', 'test', '--plan', 'rust:unum-proto', 'flutter:loading']
        if has_bash():
            scripts = Path('scripts')
            wrappers = [scripts / name for name in ('check', 'test', 'clean', 'capture', 'ui-check', 'test-migrations')]
            for script in sorted([*wrappers, *scripts.rglob('*.sh')]):
                yield '.', ['bash', '-n', script.as_posix()]
    if "compose" in tasks:
        yield (
            ".",
            [
                "env",
                "ENV_FILE=" + os.devnull,
                "docker",
                "compose",
                "--env-file",
                os.devnull,
                "-f",
                "deploy/compose.yaml",
                "config",
                "-q",
            ],
        )
    if "workflows" in tasks:
        if shutil.which("actionlint"):
            yield ".", ["actionlint"]
        else:
            python = (["python3"] if importlib.util.find_spec("yaml") else
                      ["uv", "run", "--no-project", "--with", "pyyaml", "python"])
            yield ".", [*python, "-c", "import yaml,pathlib;[yaml.safe_load(p.read_text(encoding='utf-8')) "
                        "for p in pathlib.Path('.github/workflows').glob('*.yml')]"]
    if "l10n" in tasks:
        locales = [
            {k for k in json.loads(p.read_text(encoding="utf-8")) if not k.startswith("@")}
            for p in Path("app/lib/src/l10n/arb").glob("*.arb")
        ]
        if len(locales) != 3 or not all(x == locales[0] for x in locales):
            raise SystemExit("Locale keys differ")
    flutter = "surfaces" in tasks or any(t.startswith(("flutter:", "capture:")) for t in tasks)
    analyze = 'dart' in tasks or (check and flutter)
    if analyze or flutter or 'l10n' in tasks:
        # Resolve once before formatting; analyze and tests reuse the same
        # locked packages. Focused widget runs retain their quick-mode guard.
        if analyze or not PACKAGE_CONFIG.exists():
            yield 'app', ['flutter', 'pub', 'get', '--enforce-lockfile']
        if 'l10n' in tasks or not L10N.exists():
            yield 'app', ['flutter', 'gen-l10n']
    if analyze:
        yield (
            "app",
            ["dart", "format", "--output=none", "--set-exit-if-changed", "lib", "test", "integration_test"],
        )
        yield ".", ["python3", "scripts/check_queries.py"]
        yield "app", ["flutter", "analyze", "--no-pub"]
        yield ".", ["scripts/ui-check", "--strict"]
    if 'rust:all' in tasks:
        yield '.', ['cargo', 'fmt', '--all', '--check']
    rust = set()
    for t in tasks:
        kind, _, arg = t.partition(":")
        if kind == "rust" and arg in {*PACKAGES.values(), "all"}:
            if arg in rust:
                continue
            rust.add(arg)
            # Workspace formatting subsumes package formatting, but isolated
            # builds still catch feature-unification mistakes.
            if arg == 'all':
                if check:
                    yield '.', ['cargo', 'clippy', '--locked', '--workspace', '--all-targets', '--', '-D', 'warnings']
                else:
                    yield '.', ['cargo', 'test', '--locked', '--workspace']
            else:
                if 'rust:all' not in tasks:
                    yield '.', ['cargo', 'fmt', '-p', arg, '--check']
                yield '.', ['cargo', 'check' if check else 'test', '-p', arg]
        elif kind == "flutter":
            tests.extend(widgets(arg))
        elif kind == "capture" and arg:
            captures.append(arg)
        elif t.split("*")[0] in (SUITES | {"mock-envd"}) and re.fullmatch(r"[\w-]+(?:\*[1-9]\d*)?", t):
            suites.append(t)
        elif t not in ("surfaces", "scripts", "dart", "compose", "l10n", "workflows", "accounts", "renderer", "mock-contract", "rebaseline"):
            raise SystemExit("Unknown target: " + t)
    if check:
        return
    if "accounts" in tasks:
        yield ".", ["cargo", "build", "-p", "unum-core"]
        yield ".", ["uv", "run", "-q", "scripts/test_accounts.py"]
        yield ".", ["uv", "run", "-q", "scripts/mock_oidc.py"]
    if "flutter:all" in tasks:
        tests = []
    if tests or "flutter:all" in tasks:
        no_pub = ["--no-pub"] if analyze else []
        yield "app", ["flutter", "test", *sorted(set(tests)), *no_pub]
    if 'rebaseline' in tasks:
        # Local rehearsals can never select a service or an apply command.
        yield '.', ['uv', 'run', '-q', 'tools/rebaseline/run.py', 'test']
        yield '.', ['uv', 'run', '-q', 'tools/rebaseline/test_objects.py']
    if 'renderer' in tasks:
        yield '.', ['uv', 'run', '-q', 'scripts/ui/renderer_gate.py']
    if captures or "surfaces" in tasks:
        flags = []
        if "surfaces" in tasks:
            flags.append("--surfaces" if captures else "--surfaces-only")
        yield ".", ["scripts/capture", *captures, *flags]
    if 'mock-contract' in tasks:
        yield '.', ['scripts/native_integration.py', 'mock-envd']
    if suites:
        runner = 'scripts/native_integration.py' if transport == 'native' else 'scripts/integration.py'
        yield '.', [runner, *suites]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["check", "test"])
    parser.add_argument("targets", nargs="*")
    parser.add_argument("--plan", action="store_true")
    parser.add_argument("--iterate", action="store_true", help="focused automatic tests, not final coverage")
    parser.add_argument("--why", action="store_true", help="explain each selected and deferred target")
    parser.add_argument('--profile', choices=['native', 'container', 'external', 'release'],
                        help='choose the integration boundary explicitly; never publishes anything')
    parser.add_argument('--observe-impact', action='store_true', help='report Dart impact without changing selection')
    parser.add_argument('--tag', help='focused Flutter tag, requires --quick and named tests')
    parser.add_argument("--base")
    parser.add_argument("--full", action="store_true")
    parser.add_argument("--with-docker", action="store_true",
                        help="include Docker-backed checks in automatic selection")
    parser.add_argument("--serial", action="store_true", help="do not overlap Rust and Flutter")
    parser.add_argument("--quick", action="store_true",
                        help="repeat explicit Flutter/Rust tests; reuse verified Flutter dependencies")
    parser.add_argument("--plain-name", help="match a Flutter test description in quick mode")
    args = parser.parse_intermixed_args()
    if args.observe_impact and (args.targets or args.full or args.profile or not args.plan):
        parser.error('--observe-impact requires --plan with automatic change discovery')
    if args.tag is not None and (not args.quick or args.plain_name or not re.fullmatch('[a-zA-Z0-9_-]+', args.tag)
                     or not any(t.startswith('flutter:') for t in args.targets)):
        parser.error('--tag requires --quick, a Flutter target and one tag, without --plain-name')
    if 'full' in args.targets:
        parser.error('use --full --with-docker, not a positional full target')
    if args.profile:
        if args.mode != 'test' or args.iterate or args.quick or args.with_docker or args.full:
            parser.error('--profile is a standalone test mode')
        if args.profile in ('release', 'external') and args.targets:
            parser.error('release and external profiles take no targets')
        defaults = {'native': ['queue', 'vault', 'mcp-refresh', 'mock-envd'], 'container': ['compose', 'queue', 'browser'],
                    'external': ['external'], 'release': ['full', 'external', 'compose', 'scripts', 'accounts', 'surfaces', 'mock-contract']}
        args.targets = args.targets or defaults[args.profile]
    if args.full and not args.with_docker and not args.plan:
        parser.error('--full includes container and native application checks; confirm with --full --with-docker or use --profile native')
    transport = 'container' if args.full or args.with_docker or args.profile in ('release', 'external', 'container') else 'native'
    if args.targets and args.mode == 'check' and any(t.split('*')[0] in (SUITES | {'mock-envd', 'mock-contract', 'renderer', 'accounts', 'surfaces', 'rebaseline'}) for t in args.targets):
        parser.error('use test rather than check to run integration suites')
    if args.iterate and (args.targets or args.quick or args.full or args.with_docker or args.mode != 'test'):
        parser.error('--iterate only applies to automatic local tests')
    if args.full and args.targets:
        parser.error("--full cannot be combined with named targets; run external separately")
    if args.quick and (args.mode != "test" or not args.targets or args.full or args.with_docker
                       or not all(t.startswith(("flutter:", "rust:")) for t in args.targets)):
        parser.error("--quick requires explicit Flutter or Rust test targets only")
    if args.plain_name is not None and (not args.quick or not args.plain_name.strip()
            or not any(t.startswith("flutter:") for t in args.targets)):
        parser.error("--plain-name requires --quick and a Flutter target")
    files = [] if args.targets or args.full else changed(args.base)
    apple = sorted({f.split('/')[1] for f in files if f.startswith(('app/macos/', 'app/ios/')) and not f.endswith('.md')})
    for platform in apple:
        print('CI only (not run):', platform, 'native checks on Apple runner')
    if args.full and not args.with_docker:
        print('Preview only: --full requires --with-docker to execute')
    if args.observe_impact:
        from verify_impact import observe
        observe(files, args.base)
    reasons = coverage(files)
    scope = iteration(reasons) if args.iterate else reasons
    later = sorted(reasons.keys() - scope.keys())
    tasks = ["full"] if args.full else args.targets or sorted(scope)
    local = transport == 'native'
    # Keep SDK-only and empty plans independent of the stack and HTTP runners.
    suites = {t.partition('*')[0] for t in tasks} & (SUITES | {'mock-envd'})
    if suites or 'mock-contract' in tasks or ('full' in tasks and not local):
        from integration import jobs, selection
        import native_integration as host
    if local and args.targets:
        for target in args.targets:
            name = target.partition('*')[0]
            if name in ('compose', 'full') or (name in suites and name in host.CONTAINER_ONLY):
                parser.error(f'{name} needs --profile {"external" if name == "external" else "container"} or --with-docker')
    automatic = not (args.targets or args.full)
    tasks, deferred = local_plan(tasks) if local and automatic else (tasks, [])
    if local and not automatic and 'scripts' in tasks:
        deferred = ['test_browser_compose'] + ([] if has_bash() else ['bash-syntax'])
    foreign = []
    if args.with_docker and not args.targets and not args.full:
        foreign = [t for t in tasks if t in SUITES and unsupported(t)]
        tasks = [t for t in tasks if t not in foreign]
        for t in foreign:
            print('Unavailable (not run):', t, unsupported(t))
        if foreign and not tasks and not args.plan:
            parser.error('no checks available on this host')
    print("Changed:", *files, "\nSelected:", *tasks, flush=True)
    if args.iterate:
        print('Iteration only. Before review run: python scripts/verify.py test',
              *(['--base', args.base] if args.base else []), flush=True)
        if later:
            print('Final local only (not run):', *later, flush=True)
        if later and not tasks and not args.plan:
            parser.error('no runnable iteration checks; run the final scope')
    if args.why:
        if 'test_browser_compose' in deferred:
            print('Why test_browser_compose: script discovery; requires Compose CLI')
        if 'bash-syntax' in deferred:
            print('Why bash-syntax: POSIX shell unavailable')
        for task, entries in sorted(reasons.items()):
            print('Why', task + ':', '; '.join(f'{why} ({path})' for path, why in sorted(entries)))
        if args.targets or args.full:
            print('Why: explicit scope replaces automatic selection')
    if deferred:
        print("Deferred (not run):", *deferred, flush=True)
        native_targets = sorted(t for t in suites.intersection(deferred) if t in host.NATIVE and not unsupported(t))
        if native_targets:
            print('Native candidates (choose one; no Docker):', *native_targets, flush=True)
        print("Review Docker targets: python scripts/verify.py", args.mode, "--with-docker --plan",
              *(["--base", args.base] if args.base else []), flush=True)
        if "bash-syntax" in deferred:
            print("Shell wrappers need a separate Bash syntax check on a POSIX host.", flush=True)
        if "full" in deferred or not tasks:
            print("Incomplete scope: choose explicit targets or --with-docker.", flush=True)
            if not args.plan:
                raise SystemExit(2)
    if 'mock-envd' in [t.partition('*')[0] for t in tasks] and not local:
        parser.error('mock-envd is an explicitly native protocol contract')
    if args.plan or args.why:
        if 'full' in tasks:
            print('Full container regression includes Flutter, renderer and host-native checks;',
                  'external included.' if 'external' in tasks else 'external is separate.')
        if 'rebaseline' in tasks and args.mode == 'test':
            print('Resources rebaseline: synthetic PostgreSQL 18.7+ with pg_trgm, Moto S3, pinned Git history')
        if 'renderer' in tasks and args.mode == 'test':
            print('Resources renderer: isolated local Chromium; no web build or Docker')
        for suite in sorted(suites.difference(foreign)):
            detail = host.describe(suite) if local and suite in host.NATIVE else 'container: ' + describe(suite)
            print('Resources', suite + ':', detail)
    plan = list(commands(tasks, args.mode == "check", local=local, transport=transport))
    if args.plain_name or args.tag:
        for _, cmd in plan:
            if cmd[:2] == ["flutter", "test"]:
                cmd.append("--tags=" + args.tag if args.tag else "--plain-name=" + args.plain_name)
    for _, cmd in plan:
        if cmd[0] == 'scripts/native_integration.py':
            try:
                names = host.selection(cmd[1:])
                jobs(len(names))
                if host.MOCK.intersection(names):
                    print('Contract only: mock envd, not a real shell or container regression')
            except ValueError as exc:
                if not args.plan:
                    parser.error(str(exc))
                print('Unavailable (not run):', exc)
        if cmd[0] == 'scripts/integration.py':
            try:
                full = cmd[1:] == ['--full']
                names, skipped = selection([] if full else cmd[1:], full)
                jobs(len(names))
                for reason in skipped:
                    if args.plan:
                        print('Unavailable (not run):', reason)
            except ValueError as exc:
                if not args.plan:
                    parser.error(str(exc))
                print('Unavailable (not run):', exc)
    if args.plan or not plan:
        for cwd, cmd in plan:
            print(cwd, *cmd, flush=True)
        return
    import uuid
    from verify_metrics import Metrics
    from verify_runner import execute

    run = Path("out/runs") / uuid.uuid4().hex[:12]
    mode = "iterate" if args.iterate else "quick" if args.quick else args.mode
    metrics = Metrics(run, mode, tasks, [*deferred, *later, *foreign, *apple])
    status = 1
    try:
        status = execute(plan, metrics, quick=args.quick, serial=args.serial)
    finally:
        summary = metrics.finish(status)
        print(run, "wall", summary["wall_seconds"], "s; first result",
              summary["first_result_seconds"], "s; lease wait", summary["wait_seconds"], "s")
    if status:
        raise SystemExit(status)


if __name__ == "__main__":
    main()
