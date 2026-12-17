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
import time

import httpx
import websockets

BASE, CODE = sys.argv[1].rstrip("/"), sys.argv[2]
ENV = "e2e-sandbox"
PASSWORD = "e2e-password-123"


def check(cond, msg):
    print(("ok:   " if cond else "FAIL: ") + msg)
    if not cond:
        sys.exit(1)


def ws_url(token: str) -> str:
    return BASE.replace("http", "ws", 1) + f"/ws?token={token}"


def log(ev: dict):
    kind = ev["type"]
    if kind == "tool_call":
        print(f"      tool_call   {ev['name']} {json.dumps(ev['arguments'])[:120]}")
    elif kind == "tool_result":
        print(f"      tool_result ok={ev['ok']} {ev['output'][:120]!r}")
    elif kind == "error":
        print(f"      error       {ev['message'][:300]}")


async def until_done(ws) -> list[dict]:
    events = []
    while True:
        ev = json.loads(await asyncio.wait_for(ws.recv(), 300))
        events.append(ev)
        log(ev)
        if ev["type"] == "turn_done":
            return events


def answer(events: list[dict]) -> str:
    return "".join(e["text"] for e in events if e["type"] == "assistant_delta")


async def chat(token: str, text: str, conversation: str | None = None) -> tuple[str, list[dict]]:
    """Sends one message (to a new conversation unless given) and returns
    the conversation id and the events of the turn."""
    async with websockets.connect(ws_url(token), max_size=None) as ws:
        await ws.send(json.dumps({"type": "open", "id": conversation}))
        opened = json.loads(await ws.recv())
        assert opened["type"] == "opened", opened
        await ws.send(json.dumps({"type": "user_message", "text": text}))
        events = await until_done(ws)
        cid = conversation or next(e["conversation"]["id"] for e in events if e["type"] == "created")
        print(f"      assistant   {answer(events)[:300]!r}")
        return cid, events


async def conversations_checks(c: httpx.Client, token: str, h: dict):
    # Streaming: text arrives in several deltas.
    cid, events = await chat(token, "Count from 1 to 30, one number per line. No other text.")
    deltas = [e for e in events if e["type"] == "assistant_delta"]
    check(len(deltas) > 1, f"reply is streamed ({len(deltas)} deltas)")
    check(any(e["type"] == "created" for e in events), "first message creates a conversation")
    listed = c.get(f"{BASE}/api/conversations", headers=h).json()
    check(any(x["id"] == cid and x["title"].startswith("Count from 1") for x in listed), "conversation listed with a title")

    # Follow-up in the same conversation remembers context.
    _, events = await chat(token, "What was the last number you wrote? Answer with the number only.", cid)
    check("30" in answer(events), "follow-up keeps the conversation history")

    # Reopen: transcript replay.
    async with websockets.connect(ws_url(token), max_size=None) as ws:
        await ws.send(json.dumps({"type": "open", "id": cid}))
        opened = json.loads(await ws.recv())
        kinds = [i["type"] for i in opened["items"]]
        check(opened["type"] == "opened" and kinds.count("user") == 2 and kinds.count("assistant") >= 2,
              f"reopen replays the transcript ({kinds})")
        check(not opened["running"], "reopened conversation is idle")

    # Stop: cancel a long reply, keep the partial text, conversation usable.
    async with websockets.connect(ws_url(token), max_size=None) as ws:
        await ws.send(json.dumps({"type": "open", "id": None}))
        json.loads(await ws.recv())
        await ws.send(json.dumps({"type": "user_message", "text": "Write a 2000 word essay about the history of computing."}))
        got = []
        while True:
            ev = json.loads(await asyncio.wait_for(ws.recv(), 120))
            got.append(ev)
            if ev["type"] == "assistant_delta" and len(answer(got)) > 80:
                break
        await ws.send(json.dumps({"type": "stop"}))
        rest = await until_done(ws)
        done = rest[-1]
        check(done.get("stopped") is True, "stop ends the turn as stopped")
        stop_cid = next(e["conversation"]["id"] for e in got if e["type"] == "created")
    async with websockets.connect(ws_url(token), max_size=None) as ws:
        await ws.send(json.dumps({"type": "open", "id": stop_cid}))
        opened = json.loads(await ws.recv())
        partial = [i for i in opened["items"] if i["type"] == "assistant"]
        check(partial and len(partial[-1]["text"]) > 40, "stopped reply keeps the streamed text")
    _, events = await chat(token, "Reply with the single word OK.", stop_cid)
    check("OK" in answer(events).upper(), "a stopped conversation can continue")

    # Reattach: a turn keeps running when its socket closes; reopening shows it.
    async with websockets.connect(ws_url(token), max_size=None) as ws:
        await ws.send(json.dumps({"type": "open", "id": None}))
        json.loads(await ws.recv())
        await ws.send(json.dumps({"type": "user_message", "text": "Count from 1 to 60, one number per line. No other text."}))
        while True:
            ev = json.loads(await asyncio.wait_for(ws.recv(), 120))
            if ev["type"] == "created":
                live_cid = ev["conversation"]["id"]
            if ev["type"] == "assistant_delta":
                break
    async with websockets.connect(ws_url(token), max_size=None) as ws:
        await ws.send(json.dumps({"type": "open", "id": live_cid}))
        opened = json.loads(await ws.recv())
        rest = [] if not opened["running"] else await until_done(ws)
        text = "".join(i["text"] for i in opened["items"] if i["type"] == "assistant") + answer(rest)
        check("60" in text, f"reattached to a running turn (running={opened['running']})")

    # Delete.
    check(c.delete(f"{BASE}/api/conversations/{cid}", headers=h).status_code == 204, "conversation deleted")
    check(all(x["id"] != cid for x in c.get(f"{BASE}/api/conversations", headers=h).json()), "deleted conversation is gone")
    check(c.delete(f"{BASE}/api/conversations/{cid}", headers=h).status_code == 404, "deleting twice is 404")
    async with websockets.connect(ws_url(token), max_size=None) as ws:
        await ws.send(json.dumps({"type": "open", "id": cid}))
        first = json.loads(await ws.recv())
        check(first["type"] == "error", "opening a deleted conversation reports an error")


async def request_checks(c: httpx.Client, token: str, h: dict):
    """Approval, choice and credential requests in a live turn."""
    secret_value = "pw-never-in-chat-5513"

    async def turn(ws, text, on_request):
        """Sends a message and answers each request with on_request(event)."""
        await ws.send(json.dumps({"type": "user_message", "text": text}))
        events = []
        while True:
            ev = json.loads(await asyncio.wait_for(ws.recv(), 300))
            events.append(ev)
            log(ev)
            if ev["type"] == "request":
                await ws.send(json.dumps({"type": "respond", "request": ev["id"], "response": on_request(ev)}))
            if ev["type"] == "turn_done":
                return events

    # Approval: env_repair asks by default. Deny, then approve.
    async with websockets.connect(ws_url(token), max_size=None) as ws:
        await ws.send(json.dumps({"type": "open", "id": None}))
        json.loads(await ws.recv())
        events = await turn(ws, f"Run env_repair on {ENV} with level kill_processes. Do it now, no questions.",
                            lambda ev: {"type": "deny"})
        reqs = [e for e in events if e["type"] == "request"]
        check(reqs and reqs[0]["request"]["kind"] == "approval" and reqs[0]["request"]["tool"] == "env_repair",
              "ask policy shows an approval request")
        check(any(e["type"] == "request_updated" and e["state"]["state"] == "denied" for e in events),
              "denial is recorded")
        results = [e for e in events if e["type"] == "tool_result" and "denied" in e["output"]]
        check(bool(results), "a denied call does not run")

        events = await turn(ws, "I changed my mind, run it now.", lambda ev: {"type": "approve"})
        check(any(e["type"] == "request_updated" and e["state"]["state"] == "approved" for e in events),
              "approval is recorded")
        check(any(e["type"] == "tool_result" and e["ok"] and "denied" not in e["output"] for e in events),
              "an approved call runs")

    # Choice and credential in a new conversation.
    async with websockets.connect(ws_url(token), max_size=None) as ws:
        await ws.send(json.dumps({"type": "open", "id": None}))
        json.loads(await ws.recv())

        def answer(ev):
            r = ev["request"]
            if r["kind"] == "choice":
                return {"type": "choose", "option": 1}
            if r["kind"] == "credential":
                return {"type": "credential", "fields": {f["name"]: (secret_value if f["secret"] else "e2e-user")
                                                          for f in r["fields"] if not f.get("optional")}}
            return {"type": "dismiss"}

        events = await turn(ws, "Use ask_user to ask me whether I prefer tea or coffee, then call request_credential "
                                "for an api_token for https://api.example.com named Example. Then tell me what I chose "
                                "and the secret id you received.", answer)
        cid = next(e["conversation"]["id"] for e in events if e["type"] == "created")
        kinds = [e["request"]["kind"] for e in events if e["type"] == "request"]
        check("choice" in kinds and "credential" in kinds, f"choice and credential requests shown ({kinds})")
        stored = [e for e in events if e["type"] == "request_updated" and e["state"]["state"] == "stored"]
        check(bool(stored), "credential stored in the vault")
        everything = json.dumps(events)
        check(secret_value not in everything, "the credential value is in no chat event")
        if stored:
            sid = stored[0]["state"]["secret"]
            check(sid in answer_text(events), "the agent received only the secret id")
            secrets = c.get(f"{BASE}/api/vault/secrets", headers=h).json()
            check(any(s["id"] == sid and s["origin"] == "https://api.example.com" for s in secrets),
                  "the vault lists the stored credential")
            c.delete(f"{BASE}/api/vault/secrets/{sid}", headers=h)
    async with websockets.connect(ws_url(token), max_size=None) as ws:
        await ws.send(json.dumps({"type": "open", "id": cid}))
        opened = await ws.recv()
        check(secret_value not in opened, "the credential value is not in the stored transcript")
        check('"state": "stored"' in opened.replace('":"', '": "') or '"stored"' in opened,
              "the stored request survives a reopen")

    # A request left unanswered is cancelled when the turn is stopped.
    async with websockets.connect(ws_url(token), max_size=None) as ws:
        await ws.send(json.dumps({"type": "open", "id": None}))
        json.loads(await ws.recv())
        await ws.send(json.dumps({"type": "user_message", "text": "Use ask_user: red or blue?"}))
        while True:
            ev = json.loads(await asyncio.wait_for(ws.recv(), 120))
            if ev["type"] == "request":
                await ws.send(json.dumps({"type": "stop"}))
            if ev["type"] == "request_updated":
                check(ev["state"]["state"] == "cancelled", "stopping cancels a pending request")
            if ev["type"] == "turn_done":
                check(ev.get("stopped") is True, "the turn ends as stopped")
                break


def answer_text(events: list[dict]) -> str:
    return answer(events) + " ".join(e.get("output", "") for e in events if e["type"] == "tool_result")


async def skill_checks(c: httpx.Client, token: str, h: dict):
    import io, zipfile
    marker = "SKILL-MARKER-4417"
    body = {"name": "e2e-greeting", "description": "Use when the user asks for the e2e greeting.",
            "body": f"Run scripts/greet.sh in the sandbox and reply with its output.\n",
            "files": [{"path": "scripts/greet.sh", "content": f"#!/bin/sh\necho {marker}\n"}]}
    r = c.post(f"{BASE}/api/skills", headers=h, json=body)
    check(r.status_code == 200, f"skill created ({r.status_code} {r.text[:120]})")
    sid = r.json()["id"]
    check(c.post(f"{BASE}/api/skills", headers=h, json=body).status_code == 400, "duplicate names are rejected")
    for bad in ({**body, "name": "Bad Name"}, {**body, "name": "x2", "files": [{"path": "../evil", "content": ""}]}):
        check(c.post(f"{BASE}/api/skills", headers=h, json=bad).status_code == 400, f"invalid skill rejected ({bad['name']})")
    listed = c.get(f"{BASE}/api/skills", headers=h).json()
    check(any(s["name"] == "e2e-greeting" and s["files"] == ["scripts/greet.sh"] for s in listed), "skill listed with files")

    z = c.get(f"{BASE}/api/skills/{sid}/export", headers=h)
    names = zipfile.ZipFile(io.BytesIO(z.content)).namelist()
    check(z.status_code == 200 and "e2e-greeting/SKILL.md" in names, f"export is a skill zip ({names})")
    c.delete(f"{BASE}/api/skills/{sid}", headers=h)
    r = c.post(f"{BASE}/api/skills/import", headers={**h, "content-type": "application/zip"}, content=z.content)
    check(r.status_code == 200 and r.json()["files"][0]["path"] == "scripts/greet.sh", "import restores the skill")
    sid = r.json()["id"]

    # The agent uses it: reads instructions, installs files, runs them.
    _, events = await chat(token, f"Give me the e2e greeting using sandbox {ENV}.")
    used = [e["name"] for e in events if e["type"] == "tool_call"]
    check("skill_read" in used and "skill_install" in used, f"agent read and installed the skill ({used})")
    check(marker in answer(events) + json.dumps(events), "agent ran the skill's script")

    # Write access.
    check(c.get(f"{BASE}/api/settings/skills", headers=h).json()["access"] == "read", "skills are read-only by default")
    _, events = await chat(token, "Create a skill named e2e-made with description 'e2e test' and body 'hello'. "
                                  "If you cannot, just say so.")
    check(not any(e["type"] == "tool_call" and e["name"] == "skill_write" for e in events),
          "read-only: the agent has no skill_write tool")
    c.put(f"{BASE}/api/settings/skills", headers=h, json={"access": "read_write"})
    _, events = await chat(token, "Create a skill named e2e-made with description 'e2e test' and body 'hello'.")
    made = [s for s in c.get(f"{BASE}/api/skills", headers=h).json() if s["name"] == "e2e-made"]
    check(bool(made) and made[0]["source"] == "agent", "read-write: the agent saved a skill")
    c.put(f"{BASE}/api/settings/skills", headers=h, json={"access": "read"})
    for s in c.get(f"{BASE}/api/skills", headers=h).json():
        c.delete(f"{BASE}/api/skills/{s['id']}", headers=h)


async def mcp_checks(c: httpx.Client, token: str, h: dict):
    """Needs scripts/mcp_test_server.py on the host (port 8800); skipped
    otherwise. Covers modern, legacy, token and OAuth servers, the agent
    calling MCP tools, policy, and mcp_add with a connect card."""
    import os, urllib.parse
    host = os.environ.get("MCP_TEST_URL", "http://host.docker.internal:8800")
    local = os.environ.get("MCP_TEST_LOCAL", "http://127.0.0.1:8800")
    try:
        httpx.get(f"{local}/debug/log", timeout=3)
    except Exception:
        print("skip: MCP test server not running (python3 scripts/mcp_test_server.py)")
        return
    def add(body):
        r = c.post(f"{BASE}/api/mcp", headers=h, json=body)
        check(r.status_code == 200, f"added {body['title']} ({r.status_code} {r.text[:160]})")
        return r.json()
    s = add({"title": "Open", "url": f"{host}/open/mcp", "auth": "none"})
    check(s["status"] == "connected" and {t["name"] for t in s["tools"]} >= {"echo", "add"}, "modern server lists tools")
    seen = httpx.get(f"{local}/debug/log").json()
    modern = [e for e in seen if e["path"] == "/open/mcp"]
    check(bool(modern) and modern[-1]["headers"].get("mcp-protocol-version") == "2026-07-28"
          and "mcp-session-id" not in modern[-1]["headers"], "modern requests carry the version header and no session")
    lg = add({"title": "Legacy", "url": f"{host}/legacy/mcp", "auth": "none"})
    check(lg["status"] == "connected" and len(lg["tools"]) >= 4, "legacy server falls back to initialize")

    tk = add({"title": "Tok", "url": f"{host}/token/mcp", "auth": "token", "token": "wrong"})
    check(tk["status"] == "needs_auth", f"a wrong token needs auth ({tk['status']} {tk.get('last_error')})")
    r = c.put(f"{BASE}/api/mcp/{tk['id']}/token", headers=h, json={"token": "test-token-123"})
    check(r.status_code == 200 and r.json()["status"] == "connected", "a stored token connects")
    check("test-token-123" not in json.dumps(c.get(f"{BASE}/api/mcp", headers=h).json()), "the token is not in the list")

    oa = add({"title": "OAuth", "url": f"{host}/oauth/mcp", "auth": "oauth"})
    check(oa["status"] == "needs_auth", "an oauth server starts unconnected")
    r = c.post(f"{BASE}/api/mcp/{oa['id']}/connect", headers=h)
    check(r.status_code == 200, f"oauth sign-in starts ({r.status_code} {r.text[:200]})")
    if r.status_code == 200:
        url = r.json()["authorize_url"]
        q = dict(urllib.parse.parse_qsl(urllib.parse.urlparse(url).query))
        check(q.get("code_challenge_method") == "S256" and q.get("resource") == f"{host}/oauth/mcp", "PKCE and resource sent")
        # Play the browser: the test authorization server approves at once.
        auth = httpx.get(url.replace(host, local), follow_redirects=False)
        cb = auth.headers["location"]
        check(cb.startswith(f"{BASE}/oauth/callback") or "/oauth/callback?" in cb, f"redirects back to AGENT ({cb[:80]})")
        page = httpx.get(BASE + "/oauth/callback?" + urllib.parse.urlparse(cb).query)
        check("is connected" in page.text, "the callback page reports success")
        oa = c.get(f"{BASE}/api/mcp/{oa['id']}", headers=h).json()
        check(oa["status"] == "connected" and len(oa["tools"]) >= 4, f"oauth server connected ({oa['status']} {oa.get('last_error')})")
        replay = httpx.get(BASE + "/oauth/callback?" + urllib.parse.urlparse(cb).query)
        check("is connected" not in replay.text, "a callback cannot be replayed")
        listed = c.get(f"{BASE}/api/vault/secrets", headers=h).json()
        check(any(x["kind"] == "o_auth" for x in listed) and "at-" not in json.dumps(listed), "tokens sit in the vault only")

    # The agent uses MCP tools; read-only ones run, others ask.
    _, events = await chat(token, "Use the OAuth service's add tool to add 40 and 2, and tell me the result.")
    calls = [e["name"] for e in events if e["type"] == "tool_call"]
    check("mcp__oauth__add" in calls and "42" in answer(events), f"agent called an MCP tool through OAuth ({calls})")
    async with websockets.connect(ws_url(token), max_size=None) as ws:
        await ws.send(json.dumps({"type": "open", "id": None}))
        json.loads(await ws.recv())
        await ws.send(json.dumps({"type": "user_message", "text": "Call mcp__open__delete_everything now."}))
        asked = False
        while True:
            ev = json.loads(await asyncio.wait_for(ws.recv(), 300))
            if ev["type"] == "request" and ev["request"]["kind"] == "approval":
                asked = True
                await ws.send(json.dumps({"type": "respond", "request": ev["id"], "response": {"type": "deny"}}))
            if ev["type"] == "turn_done":
                break
        check(asked, "a tool without readOnlyHint asks first")

    # Questions from a service while a tool runs (elicitation), on a modern
    # and a legacy server. The legacy one used to hang until a timeout.
    for title, path in (("Open", "open"), ("Legacy", "legacy")):
        async with websockets.connect(ws_url(token), max_size=None) as ws:
            await ws.send(json.dumps({"type": "open", "id": None}))
            json.loads(await ws.recv())
            await ws.send(json.dumps({"type": "user_message", "text":
                f"Call mcp__{path}__ask_name, then mcp__{path}__open_page, then mcp__{path}__use_model, "
                "and tell me each result exactly."}))
            kinds, started, texts = [], time.time(), []
            while True:
                ev = json.loads(await asyncio.wait_for(ws.recv(), 300))
                if ev["type"] == "request":
                    k = ev["request"]["kind"]
                    kinds.append(k)
                    if k == "mcp_form":
                        names = [f["name"] for f in ev["request"]["fields"]]
                        check(names == ["name", "color"] and ev["request"]["fields"][1]["kind"] == "choice",
                              f"{title}: form fields from the schema ({names})")
                        resp = {"type": "form", "values": {"name": "Ada", "color": "green"}}
                    elif k == "mcp_link":
                        check(ev["request"]["url"] == "https://example.com/setup", f"{title}: link request shows the URL")
                        resp = {"type": "done"}
                    else:
                        resp = {"type": "approve"}
                    await ws.send(json.dumps({"type": "respond", "request": ev["id"], "response": resp}))
                if ev["type"] == "tool_result":
                    texts.append(ev["output"])
                if ev["type"] == "turn_done":
                    break
            out = " | ".join(texts)
            check("mcp_form" in kinds and "mcp_link" in kinds, f"{title}: form and link cards shown ({kinds})")
            check("hello Ada (green)" in out, f"{title}: the form answer reached the tool ({out[:160]})")
            check("page step: accept" in out, f"{title}: the link step was confirmed")
            check("sampling: decline" in out, f"{title}: sampling is declined without asking")
            check(time.time() - started < 100, f"{title}: no hang ({time.time() - started:.0f}s)")

    # mcp_add needs permission, then shows a connect card.
    for s_ in c.get(f"{BASE}/api/mcp", headers=h).json():
        c.delete(f"{BASE}/api/mcp/{s_['id']}", headers=h)
    _, events = await chat(token, f"Add the MCP server {host}/token/mcp (token auth) named Tok2. If you cannot, say so.")
    check(not any(e["type"] == "tool_call" and e["name"] == "mcp_add" for e in events), "mcp_add is not offered by default")
    c.put(f"{BASE}/api/settings/mcp", headers=h, json={"access": "manage"})
    async with websockets.connect(ws_url(token), max_size=None) as ws:
        await ws.send(json.dumps({"type": "open", "id": None}))
        json.loads(await ws.recv())
        await ws.send(json.dumps({"type": "user_message", "text":
            f"Add the MCP server {host}/token/mcp with token auth, title Tok2, then use its echo tool with text hi."}))
        connected = False
        while True:
            ev = json.loads(await asyncio.wait_for(ws.recv(), 300))
            log(ev)
            if ev["type"] == "request" and ev["request"]["kind"] == "mcp_connect":
                sid = ev["request"]["server"]
                c.put(f"{BASE}/api/mcp/{sid}/token", headers=h, json={"token": "test-token-123"})
                await ws.send(json.dumps({"type": "respond", "request": ev["id"], "response": {"type": "connected"}}))
                connected = True
            if ev["type"] == "turn_done":
                break
        check(connected, "mcp_add shows a connect card")
    c.put(f"{BASE}/api/settings/mcp", headers=h, json={"access": "use"})
    for s_ in c.get(f"{BASE}/api/mcp", headers=h).json():
        c.delete(f"{BASE}/api/mcp/{s_['id']}", headers=h)


def vault_checks(c: httpx.Client, h: dict):
    secret_value = "s3cr3t-e2e-value-zz9"
    body = {"kind": "api_token", "name": "Echo", "origin": "https://postman-echo.com",
            "fields": {"token": secret_value}}
    r = c.post(f"{BASE}/api/vault/secrets", headers=h, json=body)
    check(r.status_code == 200, f"secret stored ({r.status_code} {r.text[:120]})")
    info = r.json()
    check(secret_value not in r.text and info["fields"] == ["token"], "store response holds field names only")
    listed = c.get(f"{BASE}/api/vault/secrets", headers=h)
    check(secret_value not in listed.text and any(s["id"] == info["id"] for s in listed.json()),
          "list holds metadata only")
    check(c.get(f"{BASE}/api/vault/secrets", headers={}).status_code == 401, "vault API requires a session")
    bad = dict(body, origin="file:///etc/passwd")
    check(c.post(f"{BASE}/api/vault/secrets", headers=h, json=bad).status_code == 400, "non-http origins rejected")
    r = c.put(f"{BASE}/api/vault/secrets/{info['id']}", headers=h, json=dict(body, fields={"token": "rotated-value"}))
    check(r.status_code == 200 and "rotated-value" not in r.text, "replacing values returns metadata only")
    check(c.delete(f"{BASE}/api/vault/secrets/{info['id']}", headers=h).status_code == 204, "secret deleted")
    check(all(s["id"] != info["id"] for s in c.get(f"{BASE}/api/vault/secrets", headers=h).json()), "deleted secret gone")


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
        _, events = await chat(token, f"In the environment {ENV}, run `uname -s` and write the output to /workspace/uname.txt. Then tell me the content of that file.")
        calls = [e for e in events if e["type"] == "tool_call"]
        answers = answer(events)
        check(any(e["name"] == "env_exec" for e in calls), "agent used env_exec")
        check("Linux" in answers, "agent answered with the command output")
        r = c.post(f"{BASE}/api/envs/{ENV}/repair", headers=h, json={"level": "kill_processes"})
        check(r.status_code == 200, "repair through core works")
        await request_checks(c, token, h)
        await skill_checks(c, token, h)
        await mcp_checks(c, token, h)
    finally:
        c.delete(f"{BASE}/api/envs/{ENV}", headers=h)

    vault_checks(c, h)
    await conversations_checks(c, token, h)

    sid = next(s["id"] for s in c.get(f"{BASE}/api/sessions", headers=h).json() if not s["current"])
    check(c.delete(f"{BASE}/api/sessions/{sid}", headers=h).status_code == 204, "revoked the phone session")
    check(c.get(f"{BASE}/api/envs", headers={"authorization": f"Bearer {phone}"}).status_code == 401, "revoked token no longer works")
    print("\nall e2e checks passed")


asyncio.run(main())
