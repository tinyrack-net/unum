# /// script
# requires-python = ">=3.11"
# dependencies = ["websockets>=13", "httpx>=0.27"]
# ///
"""End-to-end test against a fresh (not yet set up) agent-core.

    uv run scripts/e2e.py http://127.0.0.1:7001 <setup-code>

Runs first-run setup, signs in a second device, creates a sandbox, asks the
agent to use it over the chat WebSocket, then cleans the sandbox up.
"""

import asyncio
import json
import sys

import httpx
import websockets

BASE, CODE = sys.argv[1].rstrip("/"), sys.argv[2]
ENV = "e2e-sandbox"
PASSWORD = "e2e-password-123"


def check(cond, msg):
    print(("ok:   " if cond else "FAIL: ") + msg)
    if not cond:
        sys.exit(1)


async def chat(token: str, text: str) -> list[dict]:
    url = BASE.replace("http", "ws", 1) + f"/ws?token={token}"
    events = []
    async with websockets.connect(url, max_size=None) as ws:
        await ws.send(json.dumps({"type": "user_message", "text": text}))
        while True:
            ev = json.loads(await asyncio.wait_for(ws.recv(), 300))
            events.append(ev)
            kind = ev["type"]
            if kind == "tool_call":
                print(f"      tool_call   {ev['name']} {json.dumps(ev['arguments'])[:120]}")
            elif kind == "tool_result":
                print(f"      tool_result ok={ev['ok']} {ev['output'][:120]!r}")
            elif kind == "assistant_message":
                print(f"      assistant   {ev['text'][:300]!r}")
            elif kind == "error":
                print(f"      error       {ev['message'][:300]}")
            if kind == "turn_done":
                return events


async def main():
    c = httpx.Client(timeout=120)
    st = c.get(f"{BASE}/api/status").json()
    check(not st["configured"], "server is not set up yet")
    check(st["llm_defaults"]["has_key"], "server env provides an LLM key")

    r = c.post(f"{BASE}/api/llm/models", json={"setup_code": "WRONG-CODE", "base_url": st["llm_defaults"]["base_url"]})
    check(r.status_code == 403, "wrong setup code is rejected")
    r = c.post(f"{BASE}/api/llm/models", json={"setup_code": CODE, "base_url": st["llm_defaults"]["base_url"]})
    check(r.status_code == 200 and st["llm_defaults"]["model"] in r.json(), f"models listed ({len(r.json())}) and include the default model")

    r = c.post(f"{BASE}/api/setup", json={
        "setup_code": CODE, "password": PASSWORD, "device_name": "e2e web",
        "llm": {"base_url": st["llm_defaults"]["base_url"], "model": st["llm_defaults"]["model"]},
        "create_sandbox": False,
    })
    check(r.status_code == 200, f"setup completed ({r.status_code} {r.text[:200]})")
    token = r.json()["token"]
    check(c.get(f"{BASE}/api/status").json()["configured"], "server reports configured")
    r = c.post(f"{BASE}/api/setup", json={
        "setup_code": CODE, "password": "x" * 10, "device_name": "x",
        "llm": {"base_url": "x", "model": "x"},
    })
    check(r.status_code == 409, "setup cannot run twice")

    check(c.post(f"{BASE}/api/auth/login", json={"password": "nope", "device_name": "phone"}).status_code == 401, "wrong password rejected")
    r = c.post(f"{BASE}/api/auth/login", json={"password": PASSWORD, "device_name": "e2e phone"})
    check(r.status_code == 200, "second device signs in")
    phone = r.json()["token"]
    h = {"authorization": f"Bearer {token}"}
    sessions = c.get(f"{BASE}/api/sessions", headers=h).json()
    check(len(sessions) == 2, "two device sessions listed")
    llm = c.get(f"{BASE}/api/settings/llm", headers=h).json()
    check(llm["key_source"] == "server" and "api_key" not in llm, "LLM settings never return the key")
    check(c.get(f"{BASE}/api/envs").status_code == 401, "API requires a session")

    r = c.post(f"{BASE}/api/envs", headers=h, json={"name": ENV, "provider": "docker"})
    check(r.status_code == 200 and r.json()["env"]["state"] == "connected", "sandbox created through core")
    try:
        events = await chat(token, f"In the environment {ENV}, run `uname -s` and write the output to /workspace/uname.txt. Then tell me the content of that file.")
        calls = [e for e in events if e["type"] == "tool_call"]
        answers = " ".join(e["text"] for e in events if e["type"] == "assistant_message")
        check(any(e["name"] == "env_exec" for e in calls), "agent used env_exec")
        check("Linux" in answers, "agent answered with the command output")
        r = c.post(f"{BASE}/api/envs/{ENV}/repair", headers=h, json={"level": "kill_processes"})
        check(r.status_code == 200, "repair through core works")
    finally:
        c.delete(f"{BASE}/api/envs/{ENV}", headers=h)

    sid = next(s["id"] for s in c.get(f"{BASE}/api/sessions", headers=h).json() if not s["current"])
    check(c.delete(f"{BASE}/api/sessions/{sid}", headers=h).status_code == 204, "revoked the phone session")
    check(c.get(f"{BASE}/api/envs", headers={"authorization": f"Bearer {phone}"}).status_code == 401, "revoked token no longer works")
    print("\nall e2e checks passed")


asyncio.run(main())
