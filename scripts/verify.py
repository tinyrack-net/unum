"""Change-aware front door. All commands run at the worktree root."""

import argparse
import json
import os
import re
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


def select(files):
    tasks = set()
    for f in files:
        p = Path(f)
        if p.suffix == ".md":
            continue
        if f.startswith("app/"):
            tasks.add("dart")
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
            if f.startswith("app/test/") and f.endswith("_test.dart") and p.exists():
                tasks.add("flutter:" + p.stem.removesuffix("_test"))
                continue
            if "/l10n/" in f:
                tasks.update(["l10n", "flutter:localization"])
                continue
            if "/chat/" in f:
                tasks.add("flutter:chat")
                scene = {
                    "attachments": "attachments",
                    "streaming_reply": "streaming",
                    "request_card": "approval",
                    "chat_markdown": "markdown",
                    "context_meter": "context",
                }.get(p.stem, "new")
                tasks.add("capture:chat." + scene)
            elif "/pages/" in f:
                tasks.add("flutter:settings")
                name = p.stem.removesuffix("_page").replace("_", "-")
                scene = {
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
                            "instructions",
                            "skills",
                            "subagents",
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
            else:
                tasks.add("flutter:all")
                if p.name == "core_client.dart":
                    tasks.add("rust:unum-proto")
                    tasks.add("e2e")
                else:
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
        elif f.startswith("deploy/") or f == ".dockerignore":
            tasks.update(["compose", "e2e"])
        elif f.startswith("scripts/"):
            tasks.add("scripts")
            if f == "scripts/ui/capture.py":
                tasks.add("capture:chat.new")
            if "ui-" + p.stem in SUITES:
                tasks.add("ui-" + p.stem)
            if p.stem in ("queue_check", "mock_llm", "e2e"):
                tasks.add("queue")
            if p.stem in ("mock_llm", "e2e"):
                tasks.add("e2e")
        elif f.startswith("Cargo."):
            tasks.update(["rust:all", "e2e"])
        else:
            tasks.add("full")
    if "flutter:all" in tasks:
        tasks = {t for t in tasks if not t.startswith("flutter:") or t == "flutter:all"}
    return sorted(tasks)


def widgets(group):
    names = {
        "chat": "activity attachments commands file_drop request_card streaming_reply demo",
        "settings": "settings_inventory settings_page settings_descriptions settings_surfaces about_page auth_page demo",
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
        ]:
            if Path("scripts", script).exists():
                yield ".", ["bash", "-n", "scripts/" + script]
    if "compose" in tasks:
        yield (
            ".",
            [
                "env",
                "HUB_INITIAL_TOKEN=test",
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
    if "l10n" in tasks:
        locales = [
            {k for k in json.loads(p.read_text()) if not k.startswith("@")}
            for p in Path("app/lib/src/l10n/arb").glob("*.arb")
        ]
        if len(locales) != 3 or not all(x == locales[0] for x in locales):
            raise SystemExit("Locale keys differ")
        yield "app", ["flutter", "gen-l10n"]
    if "dart" in tasks or (check and any(t.startswith("flutter:") for t in tasks)):
        yield (
            "app",
            ["dart", "format", "--output=none", "--set-exit-if-changed", "lib", "test"],
        )
        yield ".", ["python3", "scripts/check_queries.py"]
        yield "app", ["flutter", "analyze"]
        if not check:
            yield (
                "app",
                ["flutter", "pub", "run", "tinyrack_ui:tinyrack_ui_check", "--strict"],
            )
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
        elif t not in ("scripts", "dart", "compose", "l10n"):
            raise SystemExit("Unknown target: " + t)
    if check:
        return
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
