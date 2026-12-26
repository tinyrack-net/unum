# /// script
# requires-python = ">=3.11"
# dependencies = ["websockets>=15"]
# ///
"""Run a fresh desktop server and local fixtures; no real model, credentials or account."""

import argparse
import base64
import http.client
import http.server
import json
import os
from pathlib import Path
import re
import queue
import secrets
import socket
import subprocess
import sys
import tempfile
import threading
import time
from urllib.parse import urlencode

from websockets.sync.client import connect

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import mock_llm


class Fixture(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        page = b"""<!doctype html><title>Fixture</title><style>
        body{background:#f3f5fb;color:#24345f;font:24px sans-serif;margin:90px}
        input,button{padding:14px;font:inherit;border:1px solid #aaa;border-radius:10px}
        button{background:#274dbc;color:white;border:none}</style>
        <h1>Unum / Embedded CEF</h1><input aria-label="Entry">
        <button onclick="document.title=document.querySelector('output').textContent=document.querySelector('input').value">Apply</button>
        <p>Result: <output></output></p>"""
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.send_header("Content-Length", str(len(page)))
        self.end_headers()
        self.wfile.write(page)


def schedule_fixture(address, token, site):
    # This API belongs only to the fresh, local server created by this test.
    def request(path, body=None):
        conn = http.client.HTTPConnection(address, timeout=12)
        try:
            conn.request(
                "GET" if body is None else "POST",
                "/api/schedules" + path,
                json.dumps(body) if body is not None else None,
                {
                    "Authorization": "Bearer " + token,
                    "Content-Type": "application/json",
                },
            )
            res = conn.getresponse()
            assert res.status == 200, res.status
            return json.loads(res.read())
        finally:
            conn.close()

    params = json.dumps({"url": f"http://127.0.0.1:{site.server_port}/"})
    task = request(
        "",
        dict(
            name="Browser fixture",
            notify="never",
            trigger=dict(
                frequency="weekly",
                weekdays=[1],
                date="2026-01-01",
                time="09:00",
                timezone="UTC",
            ),
            action=dict(
                type="agent",
                prompt="@call browser_open "
                + params
                + "\n@call browser_close {}\n@say {{out:0}}",
            ),
        ),
    )
    request("/" + task, dict(operation="run", revision=1))
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        runs = request("/" + task)
        if runs and runs[0]["state"] not in ("queued", "running"):
            assert (
                runs[0]["state"] == "succeeded"
                and "Title: Fixture" in runs[0]["result"]
            ), runs[0]["state"]
            print("PASS scheduled browser_open (manual dispatch)")
            return
        time.sleep(0.1)
    raise TimeoutError("browser schedule timed out")


def run(exe, data, mock, site, screenshot):
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    env = {
        k: v
        for k, v in os.environ.items()
        if k.upper()
        in (
            "SYSTEMROOT",
            "WINDIR",
            "TEMP",
            "TMP",
            "TMPDIR",
            "PATH",
            "DISPLAY",
            "XAUTHORITY",
            "LANG",
        )
    }
    url = f"http://127.0.0.1:{mock.server_port}/v1"
    env.update(
        HOME=data,
        USERPROFILE=data,
        LLM_BASE_URL=url,
        LLM_MODEL="mock-model",
        LLM_API_KEY="mock-only",
        RUST_LOG="error",
    )
    address = f"127.0.0.1:{port}"
    server = subprocess.Popen(
        [
            exe,
            "--desktop",
            "--listen",
            address,
            "--data-dir",
            data,
            "--browser-backend",
            "embedded",
        ],
        cwd=data,
        env=env,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
    )
    try:
        line = queue.Queue(maxsize=1)
        threading.Thread(
            target=lambda: line.put(server.stdout.readline()), daemon=True
        ).start()
        ready = line.get(timeout=30).decode().strip()
        assert ready.startswith("UNUM_READY ")
        api = http.client.HTTPConnection(address, timeout=15)
        headers = {"Content-Type": "application/json"}
        setup = dict(setup_code=ready.split()[1])
        body = dict(setup=setup, connection=dict(kind="server"))
        api.request("POST", "/api/llm/connections/check", json.dumps(body), headers)
        response = api.getresponse()
        assert response.status == 200, response.status
        draft = json.loads(response.read())["draft_id"]
        api.request(
            "POST",
            "/api/setup",
            json.dumps(
                dict(
                    email='admin@localhost.invalid', setup_code=ready.split()[1],
                    password=secrets.token_urlsafe(24),
                    device_name="test",
                    permission_mode="smart",
                    connection=dict(draft_id=draft, default_model="mock-model"),
                )
            ),
            headers,
        )
        response = api.getresponse()
        assert response.status == 200, response.status
        token = json.loads(response.read())["token"]
        query = urlencode({"token": token})
        api.close()
        with connect(f"ws://{address}/ws?{query}", max_size=8 << 20, proxy=None) as ws:

            def recv():
                while True:
                    e = json.loads(ws.recv(timeout=35))
                    if e["type"] != "conversations_changed":
                        return e

            ws.send(json.dumps(dict(type="open", id=None, project=None)))
            assert recv()["type"] == "opened"

            def tool(name, **params):
                ws.send(
                    json.dumps(
                        dict(
                            type="user_message",
                            text=f"@call {name} {json.dumps(params)}\n@say done",
                        )
                    )
                )
                result = image = None
                while True:
                    e = recv()
                    assert e["type"] not in ("error", "request"), e["type"]
                    if e["type"] == "tool_result":
                        assert e["ok"], name
                        result = e["output"]
                    elif e["type"] == "image":
                        image = base64.b64decode(e["data"])
                    elif e["type"] == "turn_done":
                        assert result, name
                        print("PASS", name, flush=True)
                        return image if name == "browser_screenshot" else result

            def ref(page, name):
                return int(re.search(r'^\[(\d+)\] \S+ "' + name + '"$', page, re.M)[1])

            page = tool("browser_open", url=f"http://127.0.0.1:{site.server_port}/")
            page = tool("browser_type", ref=ref(page, "Entry"), text="Verified")
            page = tool("browser_click", ref=ref(page, "Apply"))
            assert "Title: Verified" in page
            jpeg = tool("browser_screenshot")
            assert jpeg and jpeg.startswith(b"\xff\xd8") and jpeg.endswith(b"\xff\xd9")
            if screenshot:
                with screenshot.open("xb") as f:
                    f.write(jpeg)
            tool("browser_close")
        schedule_fixture(address, token, site)
    finally:
        server.stdin.close()
        assert server.wait(timeout=12) == 0


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("server", type=Path)
    parser.add_argument("--screenshot", type=Path)
    args = parser.parse_args()
    with (
        tempfile.TemporaryDirectory() as tmp,
        mock_llm.Server(("127.0.0.1", 0), mock_llm.Handler) as mock,
        http.server.ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as site,
    ):
        for srv in (mock, site):
            threading.Thread(target=srv.serve_forever, daemon=True).start()
        try:
            run(args.server.resolve(strict=True), tmp, mock, site, args.screenshot)
        finally:
            mock.shutdown()
            site.shutdown()
