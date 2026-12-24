# /// script
# requires-python = ">=3.11,<3.15"
# dependencies = ["playwright", "pillow"]
# ///
"""Capture actual Unum layouts with the in-process scenario backend."""

import argparse
import asyncio
import fcntl
import functools
import hashlib
import json
import os
import re
import shutil
import subprocess as sp
import threading
import time
import uuid
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

APP = Path("app").resolve()
WEB = APP / "build/capture"
DEVICES = {"desktop": (1280, 800), "mobile": (390, 844)}


def fingerprint():
    h = hashlib.sha256()
    for item in (
        "lib",
        "web",
        "assets",
        "pubspec.yaml",
        "pubspec.lock",
        "test/capture_scene.dart",
        "l10n.yaml",
        ".dart_tool/package_config.json",
    ):
        p = APP / item
        for file in sorted(p.rglob("*")) if p.is_dir() else [p]:
            if file.is_file():
                h.update(str(file).encode())
                h.update(file.read_bytes())
    h.update(sp.check_output(["flutter", "--version", "--machine"]))
    return h.hexdigest()


def build(force):
    stamp = WEB / ".inputs"
    if (
        not force
        and all((WEB / name).is_file() for name in ("main.dart.js", "pod_host.js", "assets/FontManifest.json"))
        and stamp.exists()
        and stamp.read_text() == fingerprint()
    ):
        return "hit"
    stamp.unlink(missing_ok=True)
    sp.run(
        [
            "flutter",
            "build",
            "web",
            "--profile",
            "--no-web-resources-cdn",
            "--no-wasm-dry-run",
            "-t",
            "test/capture_scene.dart",
            "-o",
            str(WEB),
        ],
        cwd=APP,
        check=True,
    )
    stamp.write_text(fingerprint())
    return "miss"


class Handler(SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass


async def render(browser, url, spec, clock_ms=None):
    page = await browser.new_page(
        viewport={k: spec[k] for k in ["width", "height"]},
        color_scheme=spec["theme"],
        locale="en-US",
        has_touch=spec["width"] < 600,
        service_workers="block",
    )
    errors = []
    page.on("pageerror", lambda e: errors.append(str(e)))
    page.on("console", lambda m: errors.append(m.text) if m.type == "error" else None)

    async def reject(route):
        # Debug web asks Google for the SDK fallback; serve it locally.
        if route.request.url.startswith("https://fonts.gstatic.com/s/roboto/"):
            font = (
                Path(shutil.which("flutter")).resolve().parent
                / "cache/artifacts/material_fonts/Roboto-Regular.ttf"
            )
            await route.fulfill(
                path=font,
                content_type="font/ttf",
                headers={"Access-Control-Allow-Origin": "*"},
            )
            return
        errors.append("Unexpected network request: " + route.request.url)
        await route.abort()

    # The Flutter debug compiler serves thousands of modules and a local
    # debugging socket. Do not intercept these on the Playwright round trip.
    await page.route(re.compile(r"^(?!" + re.escape(url) + r"/(?!api/))"), reject)
    ws_origin = url.replace("http://", "ws://")
    await page.route_web_socket(
        re.compile(r"^(?!" + re.escape(ws_origin) + r"/(?!api/))"),
        lambda ws: errors.append("Unexpected socket: " + ws.url),
    )
    await page.add_init_script(
        "addEventListener('flutter-first-frame',()=>window.ready=true)"
    )
    try:
        if clock_ms is not None:
            # Python Playwright expects epoch seconds, not JavaScript milliseconds.
            await page.clock.set_fixed_time(clock_ms / 1000)
        await page.goto(url + "/?scene=" + spec["scene"], timeout=30000)
        await page.wait_for_function("window.ready", timeout=30000)
        await page.wait_for_timeout(400)  # demo route transitions
        await page.screenshot(path=spec["file"])
    finally:
        await page.close()
        if errors:
            raise RuntimeError(errors[:4])


def sheet(rows, path):
    from PIL import Image

    canvas = Image.new(
        "RGB",
        (
            max(sum(i.width for i in row) for row in rows),
            sum(max(i.height for i in row) for row in rows),
        ),
        "#888888",
    )
    y = 0
    for row in rows:
        x = 0
        for img in row:
            canvas.paste(img, (x, y))
            x += img.width
        y += max(i.height for i in row)
    canvas.save(path)


def validate_baseline(before, specs, clock_ms):
    path = before / "manifest.json"
    try:
        baseline = json.loads(path.read_text())
    except (OSError, ValueError) as exc:
        raise SystemExit(f"Cannot read baseline {path}: {exc}") from exc
    # Older profile manifests only recorded the build cache result.
    legacy_mode = "web" if baseline.get("cache") in ("hit", "miss") else None
    if baseline.get("mode", legacy_mode) != "web":
        raise SystemExit("Baseline mode mismatch: expected profile web")
    if clock_ms and baseline.get("clock_unit") != "ms":
        raise SystemExit("Legacy fixed-clock baseline: recapture with millisecond semantics")
    if baseline.get("clock_ms") != clock_ms:
        raise SystemExit("Baseline clock mismatch: use the same --clock-ms")
    screens = {item["file"]: item for item in baseline["screens"]}
    for spec in specs:
        name = Path(spec["file"]).name
        old = screens.get(name, {})
        if any(old.get(k) != spec[k] for k in ("scene", "width", "height", "theme")):
            raise SystemExit(f"Missing or incompatible baseline screen: {name}")
        if not (before / name).is_file():
            raise SystemExit(f"Missing baseline image: {name}")


def capture(args, browser_url=None):
    start = time.monotonic()
    out = Path("out/captures") / (
        time.strftime("%Y%m%d-%H%M%S-") + uuid.uuid4().hex[:8]
    )
    out.mkdir(parents=True)
    print(out, flush=True)
    specs = []
    for scene in args.scenes:
        for theme in args.theme:
            for device in args.device:
                w, h = DEVICES[device]
                file = out / f"{scene}-{device}-{theme}.png"
                specs.append(
                    {
                        "scene": scene,
                        "theme": theme,
                        "width": w,
                        "height": h,
                        "file": str(file.resolve()),
                    }
                )
    if args.check_pixels:
        validate_baseline(args.before, specs, args.clock_ms)
    if args.widget:
        cache = "widget"
        sp.run(
            ["flutter", "test", "test/capture_widget.dart"],
            cwd=APP,
            check=True,
            env={**os.environ, "CAPTURE_SPECS": json.dumps(specs)},
        )
    elif browser_url:
        cache = "resident"
        asyncio.run(shoot(browser_url, specs, args.clock_ms))
    else:
        cache = build(args.rebuild)
        with ThreadingHTTPServer(
            ("127.0.0.1", 0), functools.partial(Handler, directory=WEB)
        ) as server:
            threading.Thread(target=server.serve_forever, daemon=True).start()
            try:
                url = f"http://127.0.0.1:{server.server_port}"
                asyncio.run(shoot(url, specs, args.clock_ms))
            finally:
                server.shutdown()
    write_results(args, specs, out, cache, start)


def write_results(args, specs, out, cache, start):
    from PIL import Image, ImageChops

    blank = []
    rows = []
    for spec in specs:
        file = Path(spec["file"])
        spec["file"] = file.name
        img = Image.open(file).convert("RGB")
        if not img.getbbox() or img.getcolors(1):
            if not args.check_pixels:
                raise RuntimeError("Blank capture: " + file.name)
            blank.append(file.name)
        if len(rows) == 0 or len(rows[-1]) == len(args.device):
            rows.append([])
        rows[-1].append(img)
        if args.before:
            old = Image.open(args.before / file.name).convert("RGB")
            if old.size != img.size or (
                args.check_pixels and img.size != (spec["width"], spec["height"])
            ):
                raise ValueError("Viewport mismatch")
            diff = ImageChops.difference(old, img)
            spec["changed_bounds"] = diff.getbbox()
            sheet([[old, img, diff]], out / ("compare-" + file.name))
    sheet(rows, out / "overview.png")
    manifest = {
        "cache": cache,
        "mode": "widget" if args.widget else "watch" if args.watch else "web",
        "clock_ms": args.clock_ms,
        "clock_unit": "ms",
        "check_pixels": args.check_pixels,
        "seconds": round(time.monotonic() - start, 2),
        "screens": specs,
    }
    (out / "manifest.json").write_text(json.dumps(manifest, indent=2))
    print(out / "overview.png", cache, manifest["seconds"], "s", flush=True)
    if args.check_pixels:
        changed = [s["file"] for s in specs if s["changed_bounds"] is not None]
        if changed:
            raise SystemExit("RGB pixel mismatch: " + ", ".join(changed))
        if blank:
            raise RuntimeError("Blank capture: " + ", ".join(blank))


async def shoot(url, specs, clock_ms=None):
    from playwright.async_api import async_playwright

    async with async_playwright() as pw:
        browser = await pw.chromium.launch()
        try:
            for i in range(0, len(specs), 4):
                await asyncio.gather(
                    *(render(browser, url, s, clock_ms) for s in specs[i : i + 4])
                )
        finally:
            await browser.close()


def watch(args):
    # Flutter daemon protocol. One foreground process owns the compiler;
    # never discover or signal processes by name or a stale pid file.
    import queue

    events = queue.Queue()
    with sp.Popen(
        [
            "flutter",
            "run",
            "--machine",
            "-d",
            "web-server",
            "--web-hostname=127.0.0.1",
            "--no-web-resources-cdn",
            "-t",
            "test/capture_scene.dart",
        ],
        cwd=APP,
        text=True,
        stdin=sp.PIPE,
        stdout=sp.PIPE,
        stderr=sp.STDOUT,
    ) as proc:

        def pump():
            for line in proc.stdout:
                try:
                    message = json.loads(line)
                except ValueError:
                    print(line.rstrip(), flush=True)
                    continue
                if isinstance(message, list):
                    for event in message:
                        events.put(event)
            events.put(None)

        threading.Thread(target=pump, daemon=True).start()

        def until(key, value):
            while True:
                event = events.get(timeout=150)
                if event is None:
                    raise RuntimeError("Flutter stopped")
                if event.get(key) == value:
                    return event

        try:
            app = until("event", "app.start")["params"]["appId"]
            url = until("event", "app.webLaunchUrl")["params"]["url"]
            until("event", "app.started")
            iteration = 0
            while True:
                capture(args, url)
                try:
                    command = input("Enter: restart + capture; q: quit > ")
                except EOFError:
                    break
                if command == "q":
                    break
                iteration += 1
                request = {
                    "id": iteration,
                    "method": "app.restart",
                    "params": {"appId": app, "fullRestart": True},
                }
                print(json.dumps([request]), file=proc.stdin, flush=True)
                reply = until("id", iteration)
                if reply.get("error") or reply.get("result", {}).get("code") != 0:
                    raise RuntimeError(reply)
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except sp.TimeoutExpired:
                proc.kill()


def parse_args(argv=None):
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("scenes", nargs="+")
    p.add_argument("--device", default="desktop,mobile")
    p.add_argument("--theme", default="light,dark")
    p.add_argument("--before", type=Path)
    p.add_argument("--check-pixels", action="store_true",
                   help="Fail on any RGB difference from --before (profile web only)")
    p.add_argument("--clock-ms", type=int,
                   help="Fix browser time in Unix milliseconds (profile web only)")
    p.add_argument("--widget", action="store_true")
    p.add_argument("--rebuild", action="store_true")
    p.add_argument(
        "--watch",
        action="store_true",
        help="Keep Flutter running; Enter to restart and capture again",
    )
    args = p.parse_args(argv)
    if args.watch and (args.widget or args.rebuild):
        p.error("--watch is a separate web mode")
    if (args.watch or args.widget) and (args.check_pixels or args.clock_ms is not None):
        p.error("--check-pixels and --clock-ms are unsupported with --watch or --widget")
    if args.check_pixels and not args.before:
        p.error("--check-pixels requires --before")
    for name, choices in [("device", DEVICES), ("theme", {"light", "dark"})]:
        values = getattr(args, name).split(",")
        if set(values) - set(choices):
            p.error("Invalid " + name)
        setattr(args, name, list(dict.fromkeys(values)))
    if not all(re.fullmatch("[a-z][a-z0-9.-]*", s) for s in args.scenes):
        p.error("Use scenario IDs, e.g. chat.new")
    args.scenes = list(dict.fromkeys(args.scenes))
    return args


def main():
    # Avoid invalidating native build hooks with uv’s transient environment.
    os.environ["PATH"] = os.environ.get("UNUM_CAPTURE_PATH", os.environ["PATH"])
    args = parse_args()
    (APP / "build").mkdir(exist_ok=True)
    with (APP / "build/capture.lock").open("w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if args.watch:
            watch(args)
        else:
            capture(args)


if __name__ == "__main__":
    main()
