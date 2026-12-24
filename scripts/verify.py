"""Change-aware front door. All commands run at the worktree root."""

import argparse
import json
import os
import re
import shutil
import subprocess as sp
import time
import tomllib
import uuid
from pathlib import Path

PACKAGES = {
    p.parent.name: tomllib.loads(p.read_text())["package"]["name"]
    for p in Path("crates").glob("*/Cargo.toml")
}
SUITES = set(
    re.findall(r"^  \[([\w-]+)\]=", Path("scripts/test.sh").read_text(), re.MULTILINE)
)


def changed(base):
    def git(*args):
        return sp.check_output(["git", *args]).decode().rstrip("\0\n")

    if not base:
        base = (
            "main"
            if sp.run(
                ["git", "rev-parse", "-q", "--verify", "refs/heads/main"],
                stdout=sp.DEVNULL,
                check=False,
            ).returncode
            == 0
            else "HEAD"
        )
    ancestor = git("merge-base", base, "HEAD")
    return sorted(
        set(
            filter(
                None,
                git("diff", "--no-renames", "--name-only", "-z", ancestor).split("\0")
                + git("ls-files", "--others", "--exclude-standard", "-z").split("\0"),
            )
        )
    )


L10N = Path("app/lib/src/l10n/generated/app_localizations.dart")
PACKAGE_CONFIG = Path("app/.dart_tool/package_config.json")
IMPORT = re.compile(r"^\s*(?:import|export|part)\s+'([^']+)'", re.MULTILINE)


def widget_users(files):
    """Widget tests that transitively import any of the changed app files."""
    app = Path("app")
    importers = {}
    for f in [*app.glob("lib/**/*.dart"), *app.glob("test/**/*.dart")]:
        for uri in IMPORT.findall(f.read_text(errors="replace")):
            if uri.startswith("package:unum_app/"):
                target = app / "lib" / uri.removeprefix("package:unum_app/")
            elif ":" in uri:
                continue
            else:
                target = Path(os.path.normpath(f.parent / uri))
            importers.setdefault(target, set()).add(f)
    seen = {Path(f) for f in files}
    stack = list(seen)
    while stack:
        for user in importers.get(stack.pop(), ()):
            if user not in seen:
                seen.add(user)
                stack.append(user)
    return sorted(
        f.stem.removesuffix("_test")
        for f in seen
        if f.parent == app / "test" and f.name.endswith("_test.dart") and f.exists()
    )


def select(files):
    tasks = set()
    for f in files:
        p = Path(f)
        if p.suffix == ".md":
            continue
        if f.startswith(("app/macos/", "app/ios/")):
            continue  # Built and tested by CI on Apple runners only.
        if f.startswith("app/"):
            tasks.add("dart")
            if f.startswith("app/lib/") and f.endswith(".dart"):
                tasks.add("flutter:control_size_policy")
                tasks.update(["flutter:layout_policy", "flutter:settings_surfaces"])
                if p.name in {"widgets.dart", "reply_fade.dart", "gallery_motion.dart", "streaming_reply.dart"}:
                    tasks.add("flutter:reduced_motion")
                if p.name in {"action_roles.dart", "text_roles.dart"}:
                    tasks.add("flutter:product_roles")
            if f.startswith("app/test/capture_"):
                tasks.update(["flutter:demo", "capture:chat.new"])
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
                        "pod_native": ["android", "desktop-linux", "desktop-windows"],
                    }.get(p.stem, ["desktop-linux"])
                )
                continue
            if f.startswith("app/test/") and f.endswith("_test.dart") and p.exists():
                tasks.add("flutter:" + p.stem.removesuffix("_test"))
                continue
            if f.startswith("app/lib/src/pages/") or f == "app/lib/src/settings_framework.dart":
                tasks.update(["flutter:settings_architecture", "flutter:ui_contracts"])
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
            if p.name == "instructions_page.dart":
                tasks.update(["capture:agents.edit", "flutter:editor_surface", "flutter:agent_profiles"])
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
                tasks.add("flutter:chat")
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
                tasks.add("flutter:settings")
                name = p.stem.removesuffix("_page").replace("_", "-")
                scene = {
                    "instructions": "settings.agents",
                    "mcp-editor": "mcp.create",
                    "schedule-editor": "settings.scheduled-tasks.edit",
                    "agent-permissions": "agents.edit",
                    "environments": "env.default",
                    "login": "auth.login",
                    "setup": "auth.setup",
                    "connect": "auth.connect",
                    "schedules": "settings.scheduled-tasks",
                }.get(name)
                if not scene:
                    scene = "settings." + (
                        name
                        if name
                        in [
                            "about",
                            "developer",
                            "agents",
                            "skills",
                            "notes",
                            "capsules",
                            "mcp",
                            "files",
                            "policy",
                            "vault",
                            "this-device",
                        ]
                        else "model"
                    )
                tasks.add("capture:" + scene)
            elif f.startswith("app/lib/"):
                tasks.add("flutter:graph:" + f)
                if p.name == "core_client.dart":
                    tasks.add("rust:unum-proto")
                    tasks.add("e2e")
                else:
                    tasks.add("capture:chat.new")
            else:
                tasks.add("flutter:all")
                tasks.add("capture:chat.new")
        elif f.startswith("crates/"):
            crate = p.parts[1]
            tasks.add("rust:" + PACKAGES.get(crate, "all"))
            if f in (
                "crates/proto/src/client.rs",
                "crates/core/src/api.rs",
                "crates/core/src/chat.rs",
                "crates/core/src/agent.rs",
            ) or p.stem == "queue":
                tasks.add("queue")
            if crate == "proto":
                tasks.update(["dart", "flutter:core_client", "e2e"])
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
        elif f.startswith("native/browser/"):
            tasks.update(["rust:browser-hub", "rust:cdp", "browser"])
        elif f.startswith("deploy/") or f == ".dockerignore":
            tasks.update(["compose", "e2e"])
        elif f.startswith("scripts/"):
            tasks.add("scripts")
            if f in ("scripts/test_accounts.py", "scripts/mock_oidc.py"):
                tasks.add("accounts")
            if f == "scripts/ui/env_fixture.py":
                tasks.update(["e2e", "ui-context", "ui-projects", "ui-requests", "ui-subagents", "ui-tour"])
            if f == "scripts/ui/file_viewer.py":
                tasks.add("ui-files")
            if f in ("scripts/module_check.py", "scripts/test.sh"):
                tasks.update(["browser", "vault"])
            if f == "scripts/ui/capture.py":
                tasks.add("capture:chat.new")
            if "ui-" + p.stem in SUITES:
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
    graph = sorted(t.removeprefix("flutter:graph:") for t in tasks if t.startswith("flutter:graph:"))
    tasks = {t for t in tasks if not t.startswith("flutter:graph:")}
    if graph:
        tasks.update("flutter:" + name for name in widget_users(graph))
    if any(f.startswith(("app/lib/", "app/pubspec.", "scripts/ui/surface_gate.py", "scripts/ui/header_gate.py")) for f in files):
        tasks.add("surfaces")
    if "flutter:all" in tasks:
        tasks = {t for t in tasks if not t.startswith("flutter:") or t == "flutter:all"}
    return sorted(tasks)


def widgets(group):
    names = {
        "chat": "activity attachments commands file_drop request_card streaming_reply demo",
        "settings": "settings_inventory settings_page settings_descriptions settings_surfaces settings_readability note_layout about_page auth_page demo",
    }.get(group, group)
    paths = (
        ["test/" + n + "_test.dart" for n in names.split()] if group != "all" else []
    )
    if any(not (Path("app") / p).is_file() for p in paths):
        raise SystemExit("Unknown widget target: " + group)
    return paths


def commands(tasks, check):
    suites, captures, tests = [], [], []
    if "full" in tasks and not check:
        yield ".", ["scripts/test.sh"]
        tasks = [
            t
            for t in tasks
            if t.startswith("capture:") or t in ("scripts", "external", "l10n")
        ]
    if "full" in tasks:
        tasks = ["dart", "scripts", "rust:all", "compose"]
    if "scripts" in tasks:
        yield (
            ".",
            [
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
        for script in [
            "check",
            "test",
            "test.sh",
            "clean",
            "capture",
            "windows-test.sh",
            "stack.sh",
            "ui/dev.sh",
            "external-check.sh",
            "ui-check",
            "toolchain.sh",
        ]:
            if Path("scripts", script).exists():
                yield ".", ["bash", "-n", "scripts/" + script]
    if "compose" in tasks:
        yield (
            ".",
            [
                "env",
                "ENV_FILE=/dev/null",
                "docker",
                "compose",
                "--env-file",
                "/dev/null",
                "-f",
                "deploy/compose.yaml",
                "config",
                "-q",
            ],
        )
    if "workflows" in tasks:
        yield ".", ["actionlint"] if shutil.which("actionlint") else [
            "python3", "-c",
            "import sys,yaml,pathlib;[yaml.safe_load(p.read_text()) for p in pathlib.Path('.github/workflows').glob('*.yml')]",
        ]
    if "l10n" in tasks:
        locales = [
            {k for k in json.loads(p.read_text()) if not k.startswith("@")}
            for p in Path("app/lib/src/l10n/arb").glob("*.arb")
        ]
        if len(locales) != 3 or not all(x == locales[0] for x in locales):
            raise SystemExit("Locale keys differ")
    flutter = "surfaces" in tasks or any(t.startswith(("flutter:", "capture:")) for t in tasks)
    if "dart" in tasks or flutter or "l10n" in tasks:
        # A fresh worktree has no package config; without it dart format falls
        # back to the default language version and reports every file.
        if not PACKAGE_CONFIG.exists():
            yield "app", ["flutter", "pub", "get", "--enforce-lockfile"]
    if "l10n" in tasks:
        yield "app", ["flutter", "gen-l10n"]
    elif "dart" in tasks or flutter:
        # Nor generated localizations; every Dart step needs them.
        if not L10N.exists():
            yield "app", ["flutter", "gen-l10n"]
    if "dart" in tasks or (check and flutter):
        yield (
            "app",
            ["dart", "format", "--output=none", "--set-exit-if-changed", "lib", "test"],
        )
        yield ".", ["python3", "scripts/check_queries.py"]
        yield "app", ["flutter", "analyze"]
        yield ".", ["scripts/ui-check", "--strict"]
    for t in tasks:
        kind, _, arg = t.partition(":")
        if kind == "rust" and arg in {*PACKAGES.values(), "all"}:
            scope = ["-p", arg] if arg != "all" else ["--workspace"]
            yield (
                ".",
                ["cargo", "fmt", *(scope if arg != "all" else ["--all"]), "--check"],
            )
            yield ".", ["cargo", "check" if check else "test", *scope]
        elif kind == "flutter":
            tests.extend(widgets(arg))
        elif kind == "capture" and arg:
            captures.append(arg)
        elif t.split("*")[0] in SUITES and re.fullmatch(r"[\w-]+(?:\*[1-9]\d*)?", t):
            suites.append(t)
        elif t not in ("surfaces", "scripts", "dart", "compose", "l10n", "workflows", "accounts"):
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
        if "flutter:all" in tasks or "test/local_server_test.dart" in tests:
            yield ".", ["cargo", "build", "-p", "unum-core"]
            os.environ["UNUM_TEST_SERVER"] = str(
                Path("target/debug/unum-server").resolve()
            )
        yield "app", ["flutter", "test", *sorted(set(tests))]
    if captures:
        yield ".", ["scripts/capture", *captures]
    if "surfaces" in tasks:
        if not captures:
            yield "app", ["flutter", "build", "web", "--profile", "--no-web-resources-cdn",
                          "--no-wasm-dry-run", "-t", "test/capture_scene.dart", "-o", "build/capture"]
        yield ".", ["uv", "run", "-q", "scripts/ui/surface_gate.py", "app/build/capture", "out/surfaces"]
        yield ".", ["uv", "run", "-q", "scripts/ui/header_gate.py", "app/build/capture", "out/headers"]
    if suites:
        yield ".", ["scripts/test.sh", *suites]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["check", "test"])
    parser.add_argument("targets", nargs="*")
    parser.add_argument("--plan", action="store_true")
    parser.add_argument("--base")
    parser.add_argument("--full", action="store_true")
    args = parser.parse_intermixed_args()
    files = [] if args.targets or args.full else changed(args.base)
    tasks = ["full"] if args.full else args.targets or select(files)
    print("Changed:", *files, "\nSelected:", *tasks, flush=True)
    run = Path("out/runs") / uuid.uuid4().hex[:12]
    for cwd, cmd in commands(tasks, args.mode == "check"):
        print(cwd, *cmd, flush=True)
        if args.plan:
            continue
        run.mkdir(parents=True, exist_ok=True)
        start = time.monotonic()
        result = sp.run(cmd, cwd=cwd, check=False)
        record = {
            "command": cmd,
            "seconds": round(time.monotonic() - start, 2),
            "status": result.returncode,
        }
        with (run / "timings.jsonl").open("a") as log:
            print(json.dumps(record), file=log)
        print(run, record["seconds"], "s", flush=True)
        if result.returncode:
            raise SystemExit(result.returncode)


if __name__ == "__main__":
    main()
