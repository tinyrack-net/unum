# /// script
# requires-python = ">=3.11"
# dependencies = ["websockets>=13", "httpx>=0.27", "pynacl", "pyotp"]
# ///
"""End-to-end test against a fresh (not yet set up) stack, driven by the
scripted mock LLM (scripts/mock_llm.py). Run it through scripts/test.sh,
which starts the stack and the fixtures.

    uv run scripts/e2e.py <base-url> <setup-code>

Env: MCP_TEST_URL / MCP_TEST_LOCAL (scripts/mcp_test_server.py as the stack
and as this script reach it), TEST_SITE_URL / TEST_SITE_LOCAL
(scripts/browser_test_site.py).

Chat messages are scripts: `@call tool {args}` lines make the mock model
call tools, `@say text` is its answer ({{last}} is the latest tool output).
So the checks are about AGENT (tools, policy, requests, vault, transcript),
not about what a model chooses to do. After setup, independent sections run
concurrently; every failure is listed and the exit code is their number.
"""

import asyncio
import io
import json
import os
import sys
import time
import urllib.parse
import zipfile

import httpx
import websockets

BASE, CODE = sys.argv[1].rstrip("/"), sys.argv[2]
ENV = "e2e-sandbox"
PASSWORD = "e2e-password-123"
MCP_URL = os.environ.get("MCP_TEST_URL", "http://host.docker.internal:8800")
MCP_LOCAL = os.environ.get("MCP_TEST_LOCAL", "http://127.0.0.1:8800")
SITE = os.environ.get("TEST_SITE_URL", "http://host.docker.internal:8810")
SITE_LOCAL = os.environ.get("TEST_SITE_LOCAL", "http://127.0.0.1:8810")
fails: list[str] = []


def check(cond, msg):
    print(("ok:   " if cond else "FAIL: ") + msg, flush=True)
    if not cond:
        fails.append(msg)
    return bool(cond)


def ws_url(token: str) -> str:
    return BASE.replace("http", "ws", 1) + f"/ws?token={token}"


def answer(events: list[dict]) -> str:
    return "".join(e["text"] for e in events if e["type"] == "assistant_delta")


def outputs(events: list[dict]) -> str:
    return " | ".join(e["output"] for e in events if e["type"] == "tool_result")


def calls(events: list[dict]) -> list[str]:
    return [e["name"] for e in events if e["type"] == "tool_call"]


def script(*steps: str) -> str:
    return "\n".join(steps)


def call(tool: str, args: dict | None = None) -> str:
    return f"@call {tool} {json.dumps(args or {})}"


class Chat:
    """One chat socket. `turn` sends a message and answers requests with
    `on_request(event) -> response` until the turn ends."""

    def __init__(self, token: str):
        self.token = token

    async def __aenter__(self):
        self.ws = await websockets.connect(ws_url(self.token), max_size=None)
        return self

    async def __aexit__(self, *a):
        await self.ws.close()

    async def open(self, cid: str | None = None, project: str | None = None) -> dict:
        await self.ws.send(json.dumps({"type": "open", "id": cid, "project": project}))
        return json.loads(await self.ws.recv())

    async def recv(self, timeout=60) -> dict:
        return json.loads(await asyncio.wait_for(self.ws.recv(), timeout))

    async def turn(self, text: str, on_request=None, timeout=60, selection=None) -> list[dict]:
        message = {"type": "user_message", "text": text}
        if selection is not None:
            message["selection"] = selection
        await self.ws.send(json.dumps(message))
        events = []
        while True:
            ev = await self.recv(timeout)
            events.append(ev)
            if ev["type"] == "request":
                resp = on_request(ev) if on_request else {"type": "dismiss"}
                await self.ws.send(json.dumps({"type": "respond", "request": ev["id"], "response": resp}))
            if ev["type"] == "turn_done":
                return events


async def chat(token: str, text: str, cid: str | None = None, on_request=None,
               project: str | None = None) -> tuple[str, list[dict]]:
    async with Chat(token) as c:
        opened = await c.open(cid, project)
        assert opened["type"] == "opened", opened
        events = await c.turn(text, on_request)
        cid = cid or next(e["conversation"]["id"] for e in events if e["type"] == "created")
        return cid, events


async def provider_checks(c, token, h, llm):
    root = f"{BASE}/api/settings/providers"
    check((await c.get(root)).status_code == 401, "provider list requires authentication")
    config = (await c.get(root, headers=h)).json()
    initial = config["default_id"]
    check(config["providers"][0]["id"] == initial and len(config["providers"]) == 1,
          "old setup becomes the first connection")
    base = llm["base_url"].removesuffix("/v1")
    data = {"name": "Test Go", "preset": "opencode-go", "model": "mock-other",
            "base_url": base + "/go", "api_key": "mock-go-key", "headers": {"X-Test-Client": "mock-go-header"}}
    for headers in ({"X-A": "one", "x-a": "two"}, {"Host": "other"}, {"Authorization": "other"}):
        check((await c.post(root, headers=h, json={**data, "headers": headers})).status_code == 400,
              "invalid provider headers rejected")
    r = await c.post(root, headers=h, json=data)
    check(r.status_code == 200 and "mock-go-key" not in r.text and "mock-go-header" not in r.text,
          "provider creation never echoes credentials")
    pid = r.json()["providers"][-1]["id"]
    check((await c.get(f"{root}/{pid}/models", headers=h)).json() == ["mock-model", "mock-other"],
          "Go model lookup uses Vault key, custom header and session")
    update = {"name": "Renamed", "preset": "opencode-go", "model": "mock-other",
              "base_url": base + "/go", "keep_credentials": True}
    check((await c.put(f"{root}/{pid}", headers=h, json={**update, "base_url": base + "/local"})).status_code == 400,
          "retaining credentials requires the original endpoint")
    check((await c.put(f"{root}/{pid}", headers=h, json=update)).status_code == 200,
          "editing provider metadata preserves sealed credentials")
    await c.post(f"{root}/{pid}/default", headers=h)
    try:
        check((await c.delete(f"{root}/{pid}", headers=h)).status_code == 409, "cannot delete default")
        await c.put(f"{BASE}/api/settings/llm", headers=h, json={"base_url": llm["base_url"], "model": llm["model"]})
        saved = await c.get(root, headers=h)
        check(saved.json()["default_id"] == pid and "mock-go-key" not in saved.text and "mock-go-header" not in saved.text,
              "legacy settings save preserves selected connection and secrets stay hidden")
        _, ev = await chat(token, "@say 한글 streamed")
        check("한글 streamed" in answer(ev), "Go streams through Vault with required headers and selected model")
    finally:
        await c.post(f"{root}/{initial}/default", headers=h)
    for vendor in ("openai-responses", "anthropic", "gemini"):
        draft = {"name": vendor, "preset": vendor, "base_url": f"{base}/{vendor}",
                 "api_key": "fixture", "model": "native"}
        listed = await c.post(f"{BASE}/api/llm/models", headers=h, json={"provider": draft})
        check(listed.json() == ["native"], f"{vendor} preview uses native authentication")
        added = await c.post(root, headers=h, json=draft)
        native_id = added.json()["providers"][-1]["id"]
        listed = await c.get(f"{root}/{native_id}/models", headers=h)
        check(listed.json() == ["native"], f"{vendor} model discovery through Vault")
        async with Chat(token) as ch:
            await ch.open()
            events = await ch.turn("test native tools", selection={"mode":"pinned", "provider":native_id, "model":"native"})
            check(answer(events) == "native 완료" and any(e["type"] == "tool_call" for e in events),
                  f"{vendor} streamed function call and tool result")
            replay = await ch.open(created(events))
            check("PRIVATE_" not in json.dumps([events, replay]), f"{vendor} hides private continuation data")
            switched = await ch.turn("@say switched", selection={"mode":"default"})
            check(answer(switched) == "switched", f"{vendor} can switch back to chat completions")
        await c.delete(f"{root}/{native_id}", headers=h)
    pin = {"mode": "pinned", "provider": pid, "model": "mock-other"}
    async with Chat(token) as ch:
        await ch.open()
        first = await ch.turn("@say pinned", selection=pin)
        cid = created(first)
        check("pinned" in answer(first), "pinned chat can use a non-default connection")
    async with Chat(token) as ch:
        await ch.open(cid)
        await ch.turn("@say continued")
        await ch.turn("@say override", selection={**pin, "provider": initial})
        await ch.turn("@say reset", selection={"mode": "default"})
        routes = [i["route"] for i in (await ch.open(cid))["items"] if i["type"] == "user"]
        check([(r["provider"], r["model"], r["pinned"]) for r in routes] == [
            (pid, "mock-other", True), (pid, "mock-other", True),
            (initial, "mock-other", True), (initial, llm["model"], False)],
            "reopen retains the pinned route, model override and reset apply only to later messages")
        await ch.turn("@say last", selection=pin)
    local = {"name": "Local", "preset": "custom", "model": "mock-model", "base_url": base + "/local"}
    check((await c.put(f"{root}/{pid}", headers=h, json=local)).status_code == 200, "replace connection")
    check((await c.get(f"{root}/{pid}/models", headers=h)).status_code == 200, "local connection receives no previous credentials")
    check(len((await c.delete(f"{root}/{pid}", headers=h)).json()["providers"]) == 1, "remove connection")
    async with Chat(token) as ch:
        await ch.open(cid)
        await ch.ws.send(json.dumps({"type":"user_message", "text":"@say should not send"}))
        check((await ch.recv(3))["type"] == "error", "deleted provider never silently falls back")
        check("recovered" in answer(await ch.turn("@say recovered", selection={"mode":"default"})),
              "explicit reset recovers a chat with a deleted provider")


def created(events: list[dict]) -> str:
    return next(e["conversation"]["id"] for e in events if e["type"] == "created")


# ---------------------------------------------------------------------------


async def environment_checks(c: httpx.AsyncClient, token: str, h: dict):
    _, ev = await chat(token, script(
        "run uname",
        call("env_exec", {"env": ENV, "cmd": "uname -s > /workspace/uname.txt"}),
        call("env_read_file", {"env": ENV, "path": "/workspace/uname.txt"}),
        "@say content: {{last}}"), on_request=lambda e: {"type": "approve"})
    check(calls(ev) == ["env_exec", "env_read_file"], f"tools ran in the sandbox ({calls(ev)})")
    check("Linux" in answer(ev), f"the file holds the command output ({answer(ev)[:80]!r})")
    r = await c.post(f"{BASE}/api/envs/{ENV}/repair", headers=h, json={"level": "kill_processes"})
    check(r.status_code == 200, "repair through core works")


async def project_checks(c: httpx.AsyncClient, token: str, h: dict):
    """A project is a folder in an environment: its conversations work only
    there, start in the folder and read its AGENTS.md and skills."""
    root = "/workspace/proj-e2e"
    setup = (f"mkdir -p {root}/sub/deep {root}/.agents/skills/greet {root}/.claude/skills/other && "
             f"printf 'Always answer like a pirate. ROOT-RULE-11\\n' > {root}/AGENTS.md && "
             f"printf 'Tabs only here. SUB-RULE-22\\n' > {root}/sub/AGENTS.md && "
             f"printf 'deep\\n' > {root}/sub/deep/file.txt && "
             f"printf -- '---\\nname: greet\\ndescription: Greets in the project way\\n---\\nSay ahoy.\\n' > {root}/.agents/skills/greet/SKILL.md && "
             f"printf -- '---\\nname: other\\ndescription: Claude style skill\\n---\\nx\\n' > {root}/.claude/skills/other/SKILL.md")
    _, ev = await chat(token, script(call("env_exec", {"env": ENV, "cmd": setup}), "@say {{last}}"), on_request=lambda e: {"type": "approve"})
    check("exit code 0" in answer(ev), f"project folder prepared ({answer(ev)[:80]!r})")

    bad = await c.post(f"{BASE}/api/projects", headers=h, json={"name": "Nope", "env": ENV, "path": "/workspace/missing"})
    check(bad.status_code == 400, "a missing folder cannot be a project")
    bad = await c.post(f"{BASE}/api/projects", headers=h, json={"name": "Rel", "env": ENV, "path": "proj"})
    check(bad.status_code == 400, "a relative path is refused")
    r = await c.post(f"{BASE}/api/projects", headers=h, json={"name": "Pirates", "env": ENV, "path": root + "/"})
    check(r.status_code == 200, f"project created ({r.status_code} {r.text[:120]})")
    proj = r.json()
    check(proj["path"] == root, "the path is normalized")
    dup = await c.post(f"{BASE}/api/projects", headers=h, json={"name": "Again", "env": ENV, "path": root})
    check(dup.status_code == 400 and "already" in dup.text, "a folder is one project")
    check(any(p["id"] == proj["id"] for p in (await c.get(f"{BASE}/api/projects", headers=h)).json()), "projects listed")

    cid, ev = await chat(token, "@say {{system}}", project=proj["id"])
    sys_prompt = answer(ev)
    check("ROOT-RULE-11" in sys_prompt, "the project's AGENTS.md is in the system prompt")
    check("greet: Greets in the project way" in sys_prompt and "other: Claude style skill" in sys_prompt,
          "skills from .agents/skills and .claude/skills are listed")
    check("SUB-RULE-22" not in sys_prompt, "nested AGENTS.md is not loaded up front")
    conv = next(x for x in (await c.get(f"{BASE}/api/conversations", headers=h)).json() if x["id"] == cid)
    check(conv["project"] == proj["id"], "the conversation belongs to the project")

    _, ev = await chat(token, script(call("env_exec", {"cmd": "pwd"}), call("env_read_file", {"path": "sub/deep/file.txt"}),
                                     "@say {{out:0}} || {{out:1}}"), cid)
    out = answer(ev)
    check(root in out.split("||")[0], f"commands run in the project folder by default ({out[:100]!r})")
    check("deep" in out.split("||")[1] and "SUB-RULE-22" in out.split("||")[1],
          "reading below a folder with AGENTS.md shows that file")
    _, ev = await chat(token, script(call("env_exec", {"env": "other-env", "cmd": "pwd"}), call("env_list"),
                                     "@say {{out:0}} || {{out:1}}"), cid)
    out = answer(ev)
    check("works only in environment" in out.split("||")[0], "another environment is refused")
    check(out.count('"name"') == 1 and ENV in out.split("||")[1], "env_list shows only the project environment")

    _, ev = await chat(token, "@say {{system}}")
    check("ROOT-RULE-11" not in answer(ev), "a global conversation has no project instructions")
    check(not any(x.get("project") for x in (await c.get(f"{BASE}/api/conversations", headers=h)).json()
                  if x["id"] == created(ev)), "a global conversation has no project")

    # AGENTS.md is read every turn: a change applies to the next message.
    await chat(token, script(call("env_exec", {"env": ENV, "cmd": f"echo NEW-RULE-33 >> {root}/AGENTS.md"}), "@say ok"), on_request=lambda e: {"type": "approve"})
    _, ev = await chat(token, "@say {{system}}", cid)
    check("NEW-RULE-33" in answer(ev), "edited instructions apply to the next message")

    r = await c.put(f"{BASE}/api/projects/{proj['id']}", headers=h, json={"name": "Buccaneers"})
    check(r.status_code == 200 and r.json()["name"] == "Buccaneers", "project renamed")
    check((await c.delete(f"{BASE}/api/projects/{proj['id']}", headers=h)).status_code == 204, "project deleted")
    check(all(x["id"] != cid for x in (await c.get(f"{BASE}/api/conversations", headers=h)).json()),
          "its conversations are deleted with it")
    _, ev = await chat(token, script(call("env_exec", {"env": ENV, "cmd": f"test -f {root}/AGENTS.md && echo kept"}),
                                     "@say {{last}}"), on_request=lambda e: {"type": "approve"})
    check("kept" in answer(ev), "the folder's files are kept")


async def request_checks(c: httpx.AsyncClient, token: str, h: dict):
    """Approval, choice and credential requests in a live turn."""
    secret_value = "pw-never-in-chat-5513"
    async with Chat(token) as ch:
        await ch.open()
        repair = call("env_repair", {"env": ENV, "level": "kill_processes"})
        ev = await ch.turn(script(repair, "@say {{last}}"), lambda e: {"type": "deny"})
        reqs = [e for e in ev if e["type"] == "request"]
        check(reqs and reqs[0]["request"]["kind"] == "approval" and reqs[0]["request"]["tool"] == "env_repair",
              "ask policy shows an approval request")
        check(any(e["type"] == "request_updated" and e["state"]["state"] == "denied" for e in ev), "denial is recorded")
        check("denied" in outputs(ev), "a denied call does not run")
        ev = await ch.turn(script(repair, "@say {{last}}"), lambda e: {"type": "approve"})
        check(any(e["type"] == "request_updated" and e["state"]["state"] == "approved" for e in ev),
              "approval is recorded")
        check(any(e["type"] == "tool_result" and e["ok"] and "denied" not in e["output"] for e in ev),
              "an approved call runs")

    def answer_req(ev):
        r = ev["request"]
        if r["kind"] == "choice":
            return {"type": "choose", "option": 1}
        if r["kind"] == "credential":
            return {"type": "credential", "fields": {f["name"]: (secret_value if f["secret"] else "e2e-user")
                                                      for f in r["fields"] if not f.get("optional")}}
        return {"type": "dismiss"}

    cid, ev = await chat(token, script(
        call("ask_user", {"question": "Tea or coffee?", "options": ["Tea", "Coffee"]}),
        call("request_credential", {"name": "Example", "origin": "https://api.example.com",
                                    "purpose": "e2e", "kind": "api_token"}),
        "@say {{out:0}} / {{out:1}}"), on_request=answer_req)
    kinds = [e["request"]["kind"] for e in ev if e["type"] == "request"]
    check(kinds == ["choice", "credential"], f"choice and credential requests shown ({kinds})")
    check("The user chose: Coffee" in answer(ev), "the choice reaches the agent")
    stored = [e for e in ev if e["type"] == "request_updated" and e["state"]["state"] == "stored"]
    check(bool(stored), "credential stored in the vault")
    check(secret_value not in json.dumps(ev), "the credential value is in no chat event")
    if stored:
        sid = stored[0]["state"]["secret"]
        check(sid in answer(ev), "the agent received only the secret id")
        secrets = (await c.get(f"{BASE}/api/vault/secrets", headers=h)).json()
        check(any(s["id"] == sid and s["origin"] == "https://api.example.com" for s in secrets),
              "the vault lists the stored credential")
        await c.delete(f"{BASE}/api/vault/secrets/{sid}", headers=h)
    async with Chat(token) as ch:
        opened = json.dumps(await ch.open(cid))
        check(secret_value not in opened, "the credential value is not in the stored transcript")
        check('"stored"' in opened, "the stored request survives a reopen")

    # A request left unanswered is cancelled when the turn is stopped.
    async with Chat(token) as ch:
        await ch.open()
        await ch.ws.send(json.dumps({"type": "user_message", "text":
                                     call("ask_user", {"question": "Red or blue?", "options": ["Red", "Blue"]})}))
        while True:
            e = await ch.recv()
            if e["type"] == "request":
                await ch.ws.send(json.dumps({"type": "stop"}))
            if e["type"] == "request_updated":
                check(e["state"]["state"] == "cancelled", "stopping cancels a pending request")
            if e["type"] == "turn_done":
                check(e.get("stopped") is True, "the turn ends as stopped")
                break

    # Policy: deny removes a tool, ask asks for it.
    pol = (await c.get(f"{BASE}/api/settings/policy", headers=h)).json()
    saved = await c.put(f"{BASE}/api/settings/policy", headers=h,
                json={**pol, "rules": {**pol["rules"], "env_list": "deny"}})
    _, ev = await chat(token, "@say {{tools}}")
    check("env_list" not in answer(ev).split(","), "a denied tool is not offered")
    _, ev = await chat(token, script(call("env_list"), "@say {{last}}"))
    check("does not allow" in outputs(ev), "a denied tool called anyway is refused")
    check((await c.put(f"{BASE}/api/settings/policy", headers=h, json=pol)).status_code == 400,
          "stale permission writes cannot overwrite newer choices")
    restored = await c.put(f"{BASE}/api/settings/policy", headers=h, json={**pol, "revision": saved.json()["revision"]})
    check(restored.status_code == 200, "restore policy with current revision")


async def permission_checks(c: httpx.AsyncClient, token: str, h: dict):
    url = f"{BASE}/api/settings/policy"
    p = (await c.get(url, headers=h)).json()
    check(p['mode'] == 'smart' and p['rules'] == {}, 'new accounts start in Smart with no exceptions')

    async def save(mode, rules):
        current = (await c.get(url, headers=h)).json()
        r = await c.put(url, headers=h, json={**current, 'mode': mode, 'rules': rules})
        r.raise_for_status()

    def requests(ev):
        return [x['request'] for x in ev if x['type'] == 'request']

    # Run policy mutations only after the concurrent browser checks have finished.
    await save('smart', {'browser_click': 'ask'})
    catalog_url=f'{BASE}/api/apps/catalog'
    _,denied=await chat(token,script(call('runtime_run',{'app':'catalog'}),'@say done'),on_request=lambda e:{'type':'approve' if e['request']['tool']=='runtime_run' else 'deny'})
    history=(await c.get(catalog_url,headers=h)).json()['runs']
    check('not approved' in outputs(denied) and not history[0]['ok'] and not history[0]['steps'][-1]['ok'], 'denied step shown in failed run')
    check([r['tool'] for r in requests(denied)] == ['runtime_run', 'browser_click'],
          'explicit click approval overrides Smart')
    check((await c.delete(f"{BASE}/api/apps/catalog",headers=h)).is_success,'remove browser preset')

    write = script(call('env_write_file', {'env': ENV, 'path': '/workspace/permission-check', 'content': 'ok'}), '@say {{last}}')
    await save('ask', {})
    _, ev = await chat(token, write)
    check(len(requests(ev)) == 1 and not requests(ev)[0]['remember_chat'], 'Ask checks writes with no blanket approval')
    await save('auto', {})
    _, ev = await chat(token, write)
    check(not requests(ev) and 'denied' not in answer(ev), 'Auto runs workspace changes')
    live = script(call('runtime_run', {'write': ['auto.txt'], 'code': "await files.writeText('auto.txt', 'auto-ok'); return 42"}), '@say done')
    _, ev = await chat(token, live)
    check(not requests(ev) and '"result":42' in outputs(ev),
          f'Auto runs scripts with allowed file grants without prompting ({len(requests(ev))} requests, {outputs(ev)[:150]})')
    _, ev = await chat(token, script(call('files_read', {'name': 'auto.txt'}), '@say done'))
    check(not requests(ev) and 'auto-ok' in outputs(ev),
          f'Auto reads shared files without prompting ({len(requests(ev))} requests, {outputs(ev)[:150]})')
    await save('auto', {'files_write': 'ask'})
    _, ev = await chat(token, live)
    check([r['tool'] for r in requests(ev)] == ['runtime_run'], 'explicit Ask on a grant overrides Auto')
    await save('auto', {'runtime_run': 'ask', 'files_write': 'deny'})
    _, ev = await chat(token, live)
    check(not requests(ev) and 'policy denies files_write' in outputs(ev), 'denied grant blocks execution before asking')
    await c.delete(f'{BASE}/api/files/auto.txt', headers=h)
    await save('auto', {'env_write_file': 'deny'})
    _, ev = await chat(token, write)
    check('does not allow' in outputs(ev), 'deny overrides Auto')
    await save('smart', {'env_list': 'ask'})
    listing = script(call('env_list'), '@say {{last}}')
    cid, ev = await chat(token, listing, on_request=lambda e: {'type':'approve_chat'})
    check(requests(ev)[0]['remember_chat'] and ENV in answer(ev), 'read approved for one chat')
    _, ev = await chat(token, listing, cid)
    check(not requests(ev), 'chat approval lasts across messages')
    _, ev = await chat(token, listing)
    check(len(requests(ev)) == 1, 'another chat has no approval')
    await save('smart', {'env_list': 'ask'})
    _, ev = await chat(token, listing, cid)
    check(len(requests(ev)) == 1, 'editing permissions revokes chat approvals')
    servers = (await c.get(f'{BASE}/api/mcp', headers=h)).json()
    server = next(s for s in servers if s['name'] == 'open')
    prefix = f"service:{server['id']}:"
    await save('smart', {prefix+'*':'ask'})
    echo = script(call('mcp__open__echo', {'text':'granted'}), '@say {{last}}')
    _, ev = await chat(token, echo, on_request=lambda e: {'type':'approve_service'})
    check(requests(ev)[0]['remember_service'] and 'echo: granted' in answer(ev), 'read approval can be scoped to a service')
    _, ev = await chat(token, echo)
    check(not requests(ev) and 'echo: granted' in answer(ev), 'service approval persists across chats')
    _, ev = await chat(token, script(call('mcp__open__delete_everything'), '@say {{last}}'))
    check(len(requests(ev)) == 1 and not requests(ev)[0]['remember_service'], 'approval does not cover other or destructive actions')
    await save('smart', {})


async def runtime_checks(c: httpx.AsyncClient, token: str, h: dict):
    skills = (await c.get(f"{BASE}/api/skills", headers=h)).json()
    system = {s["name"]: s["id"] for s in skills if s["source"] == "system"}
    check(len(system) == 6 and "browser-development" in system, "six built-in skills")
    url = f"{BASE}/api/skills/{system['runtime']}"
    check((await c.delete(url, headers=h)).is_error, "system skill cannot be deleted")
    check((await c.put(url + "/enabled", headers=h, json={"enabled": False})).is_error,
          "system skill cannot be disabled")
    check((await c.post(f"{BASE}/api/skills", headers=h, json={"name": "runtime", "description": "x",
           "body": "x", "enabled": True, "files": []})).status_code == 400, "system name reserved")
    file = f"{BASE}/api/files/sample.txt"
    check((await c.put(file, headers=h, content=b"original")).is_success, "upload shared file")
    check((await c.get(file)).status_code == 401, "shared file requires auth")
    async def invoke(tool, args):
        _, events = await chat(token, script(call(tool, args), "@say done"), on_request=lambda e: {"type": "approve"})
        return outputs(events)
    scope = "https://fixture.invalid/catalog/"
    crawl = {"name":"catalog", "browser":{"url":scope, "interact":True},
        "code":"const p=await browser.open('https://fixture.invalid/catalog/'); await p.waitForSelector('#blocked'); await p.click('button'); return await p.extractAll('article',{name:{selector:'a',text:true},price:{selector:'span',text:true},url:{selector:'a',attribute:'href'}});",
        "tests":"test('catalog',()=>assert(result[0].price==='15'))"}
    check('installed' in await invoke('app_save',crawl),'install browser preset')
    check('cannot change installed grants' in await invoke('runtime_run',{'app':'catalog','browser':{}}),'cannot widen installed browser scope')
    check('missing browser grant' in await invoke('runtime_run',{'code':crawl['code']}),'forbid undeclared browser')
    check('outside approved browser scope' in await invoke('runtime_run',{'code':crawl['code'],'browser':{'url':scope+'other'}}),'reject path escape before opening browser')
    check('Missing or mismatched' in await invoke('dry_run',{'app':'catalog'}),'dry run cannot open live page')
    approvals=[]
    def allow_browser(e):
        approvals.append(e['request']['tool'])
        return {'type':'approve'}
    _,events=await chat(token,script(call('runtime_run',{'app':'catalog','record_browser':True}), '@say done'),on_request=allow_browser)
    live=outputs(events)
    check('Apple' in live and '/catalog/a' in live and '"price":"15"' in live and 'not-a-real-password' not in live, 'isolated Chromium extraction, blocked POST and path: '+live[:160])
    check(approvals==['runtime_run'], 'approved browser grant covers ordinary clicks: '+str(approvals))
    if '"replay"' in live:
        tape=json.loads(live)['replay']
        check('"ok":true' in await invoke('dry_run',{'app':'catalog','replay':tape}), 'replay saved crawler without browser')
        check('mismatched' in await invoke('dry_run',{'app':'catalog','replay':tape[::-1]}),'reject out-of-order replay')
    catalog_url=f'{BASE}/api/apps/catalog'
    history=(await c.get(catalog_url,headers=h)).json()['runs']
    check(len(history)==1 and history[0]['ok'] and history[0]['steps'][-1]['op']=='extract' and 'Apple' not in json.dumps(history), 'browser history is metadata only, dry runs not persisted')
    check((await c.post(catalog_url+'/reset',headers=h)).is_success and not (await c.get(catalog_url,headers=h)).json()['runs'], 'reset clears browser history')
    help_req={'browser':crawl['browser'],'code':"const p=await browser.open('https://fixture.invalid/catalog/');await p.requestHelp({reason:'Pick a product',resume:'Check selection'});return 'must not resume'"}
    _,handoff=await chat(token,script(call('runtime_run',help_req),'@say done'),on_request=lambda e: {'type':'approve' if e['request']['kind']=='approval' else 'dismiss'})
    check(any(e['type']=='request' and e['request']['kind']=='browser_help' and e['request']['origin']=='https://fixture.invalid' for e in handoff) and 'handoff cancelled' in outputs(handoff),'cancel isolated handoff without continuing script')
    tabs={'browser':{'url':scope,'origins':['https://other.invalid'],'cdn':['https://assets.invalid']},
          'code':"const p=await browser.open('https://fixture.invalid/catalog/');const q=await browser.newPage('https://other.invalid/');await p.waitForSelector('#assets');const r=[browser.pages().length,await q.getByText('Another page').text(),await p.getByRole('button',{name:'Refresh'}).text()];await q.close();return [...r,browser.pages().length];"}
    tab_result=await invoke('runtime_run',tabs)
    check('[2,"Another page","Refresh",1]' in tab_result,'independent tabs, approved CDN, role and text locators: '+tab_result[:120])
    check('outside approved browser scope' in await invoke('runtime_run',dict(tabs,code="await browser.open('https://assets.invalid/')")), 'asset permission does not grant navigation')
    # Browser-hub owns the disposable cookie jar and OTP key; neither crosses the RPC boundary.
    from nacl.public import PublicKey, SealedBox
    login=(await c.post(f'{BASE}/api/vault/secrets',headers=h,json={'kind':'login','name':'Catalog test','origin':'https://fixture.invalid','fields':{'username':'fixture-user','password':'fixture-password'}})).raise_for_status().json()
    grants={'url':scope,'interact':True,'login':{'account':login['id'],'url':scope+'login','username':'user','password':'password','verification':scope+'verify','code':'code'},'post':[scope+'submit',scope+'upload']}
    auth={'browser':grants,'read':['sample.txt'],'write':['report.txt'],'code':
        "const url='https://fixture.invalid/catalog/'; const p=await browser.open(url); await p.login(); await p.goto(url+'account'); "
        "const title=await p.getByRole('heading',{name:'Orders'}).text(); await p.submit(url+'submit',{color:'blue'}); "
        "await p.upload(url+'upload','sample.txt','document'); await p.download(url+'file','report.txt'); return title;"}
    prompts=[]
    def delegate(event):
        r=event['request']; prompts.append(r.get('tool',r['kind']))
        if r['kind']=='verification':
            return {'type':'verification','sealed_code':list(SealedBox(PublicKey(bytes(r['public_key']))).encrypt(b'654321'))}
        return {'type':'approve'}
    _,events=await chat(token,script(call('runtime_run',auth),'@say done'),on_request=delegate)
    check('Orders' in outputs(events) and not any(v in json.dumps(events) for v in ['fixture-password','fixture-session','fixture-challenge','654321']), 'delegated login, OTP and masked result: '+outputs(events)[:90])
    check(prompts==['runtime_run','browser_open','browser_login','verification','browser_open','browser_submit','browser_upload','browser_download'],'individual transmission approvals: '+str(prompts))
    check((await c.get(f'{BASE}/api/files/report.txt',headers=h)).content==b'downloaded','browser file round trip')
    check('cannot record' in await invoke('runtime_run',dict(auth,record_browser=True)), 'no recordings with delegated account')
    await c.delete(f"{BASE}/api/vault/secrets/{login['id']}",headers=h)
    check('not available' in await invoke('runtime_run',auth),'revoked account cannot be reused')
    app = {"name": "count", "read": ["sample.txt"], "write": ["sample.txt"],
           "code": "const n:number=(await storage.get('n')??0)+1; await storage.set('n',n); "
                   "await files.writeText('sample.txt', (await files.readText('sample.txt'))+n); return n;",
           "tests": "test('count',()=>assert(result===1))"}
    check("installed" in await invoke("app_save", app), "save app with tests")
    dry = await invoke("dry_run", {"app":"count", "inputs":{"sample.txt":"mock"}})
    check('"ok":true' in dry and 'mock1' in dry, f"preview output and tests: {dry[:350]}")
    check((await c.get(file, headers=h)).text == "original", "dry run cannot commit files")
    check('"result":1' in await invoke("runtime_run", {"app":"count"}), "dry run cannot commit app state")
    check('"result":2' in await invoke("runtime_run", {"app":"count"}), "live app persists its state")
    check((await c.get(file, headers=h)).text == "original12", "live run commits approved files")
    check("unapproved output" in await invoke("runtime_run", {"code":"await files.writeText('sample.txt','bad')"}),
          "host rejects writes without a grant")
    check("Missing GET" in await invoke("dry_run", {"code":"await fetch('https://example.org/')"}),
          "dry run never falls back to live fetch")
    check('"result":111' in await invoke("runtime_run", {"read":["sample.txt"], "code":"return (await files.read('sample.txt'))[0]"}), "live binary range read")
    check("outside approved" in await invoke("runtime_run", {"fetch":[{"url":"https://example.org/v1/"}], "code":"await fetch('https://example.org/private')"}), "reject out-of-scope URL before network")
    def deny_send(event):
        return {"type":"approve" if event["request"]["tool"]=="runtime_run" else "deny"}
    for method, reads in [("POST", []), ("GET", ["sample.txt"])]:
        req={"read":reads,"fetch":[{"url":"https://example.org/v1/"}],"code":f"await fetch('https://example.org/v1/query',{{method:'{method}'}})"}
        _,events=await chat(token,script(call("runtime_run",req),"@say done"),on_request=deny_send)
        check([e["request"]["tool"] for e in events if e["type"]=="request"]==["runtime_run","fetch"] and "not approved" in outputs(events),"separate approval before "+method)
    app_url=f"{BASE}/api/apps/count"
    info=(await c.get(app_url,headers=h)).json()
    check(info["stored_keys"]==1 and "storage" not in info and info["script"]["tests"]==app["tests"],"app inspection excludes state")
    check((await c.post(app_url+"/reset",headers=h)).is_success and (await c.get(app_url,headers=h)).json()["stored_keys"]==0,"reset app data")
    check((await c.delete(app_url,headers=h)).is_success and "count" not in (await c.get(BASE+"/api/apps",headers=h)).json(),"uninstall mini-app")
    payload=bytes(range(256))*35000
    check((await c.put(file,headers=h,content=payload)).is_success and (await c.get(file,headers=h)).content==payload,"binary multipart file round trip")
    await c.delete(file, headers=h)


async def skill_checks(c: httpx.AsyncClient, token: str, h: dict):
    marker = "SKILL-MARKER-4417"
    body = {"name": "e2e-greeting", "description": "Use when the user asks for the e2e greeting.",
            "body": "Run scripts/greet.sh in the sandbox and reply with its output.\n",
            "files": [{"path": "scripts/greet.sh", "content": f"#!/bin/sh\necho {marker}\n"}]}
    r = await c.post(f"{BASE}/api/skills", headers=h, json=body)
    check(r.status_code == 200, f"skill created ({r.status_code} {r.text[:120]})")
    sid = r.json()["id"]
    check((await c.post(f"{BASE}/api/skills", headers=h, json=body)).status_code == 400, "duplicate names are rejected")
    for bad in ({**body, "name": "Bad Name"}, {**body, "name": "x2", "files": [{"path": "../evil", "content": ""}]}):
        check((await c.post(f"{BASE}/api/skills", headers=h, json=bad)).status_code == 400,
              f"invalid skill rejected ({bad['name']})")
    listed = (await c.get(f"{BASE}/api/skills", headers=h)).json()
    check(any(s["name"] == "e2e-greeting" and s["files"] == ["scripts/greet.sh"] for s in listed), "skill listed with files")
    z = await c.get(f"{BASE}/api/skills/{sid}/export", headers=h)
    names = zipfile.ZipFile(io.BytesIO(z.content)).namelist()
    check(z.status_code == 200 and "e2e-greeting/SKILL.md" in names, f"export is a skill zip ({names})")
    await c.delete(f"{BASE}/api/skills/{sid}", headers=h)
    r = await c.post(f"{BASE}/api/skills/import", headers={**h, "content-type": "application/zip"}, content=z.content)
    check(r.status_code == 200 and r.json()["files"][0]["path"] == "scripts/greet.sh", "import restores the skill")

    _, ev = await chat(token, "@say {{system}}")
    check("e2e-greeting" in answer(ev), "the system prompt lists the skill")
    _, ev = await chat(token, script(
        call("skill_read", {"name": "e2e-greeting"}),
        call("skill_install", {"name": "e2e-greeting", "env": ENV}),
        call("env_exec", {"env": ENV, "cmd": "sh /workspace/.skills/e2e-greeting/scripts/greet.sh"}),
        "@say {{out:0}}\n{{last}}"), on_request=lambda e: {"type": "approve"})
    check("scripts/greet.sh" in answer(ev), "skill_read returns the instructions and files")
    check(marker in answer(ev), "the installed script runs in the sandbox")

    check((await c.get(f"{BASE}/api/settings/skills", headers=h)).json()["access"] == "read_write",
          "skill writing is available by default")
    await c.put(f"{BASE}/api/settings/skills", headers=h, json={"access": "read"})
    _, ev = await chat(token, "@say {{tools}}")
    check("skill_write" not in answer(ev), "read-only: no skill_write tool")
    await c.put(f"{BASE}/api/settings/skills", headers=h, json={"access": "read_write"})
    _, ev = await chat(token, script(
        call("skill_write", {"name": "e2e-made", "description": "e2e test", "body": "hello"}), "@say {{last}}"))
    made = [s for s in (await c.get(f"{BASE}/api/skills", headers=h)).json() if s["name"] == "e2e-made"]
    check(bool(made) and made[0]["source"] == "agent", "read-write: the agent saved a skill")
    await c.put(f"{BASE}/api/settings/skills", headers=h, json={"access": "read"})
    for s in (await c.get(f"{BASE}/api/skills", headers=h)).json():
        await c.delete(f"{BASE}/api/skills/{s['id']}", headers=h)


async def mcp_checks(c: httpx.AsyncClient, token: str, h: dict):
    async def add(body):
        r = await c.post(f"{BASE}/api/mcp", headers=h, json=body)
        check(r.status_code == 200, f"added {body['title']} ({r.status_code} {r.text[:160]})")
        return r.json()

    s = await add({"title": "Open", "url": f"{MCP_URL}/open/mcp", "auth": "none"})
    check(s["status"] == "connected" and {t["name"] for t in s["tools"]} >= {"echo", "add"}, "modern server lists tools")
    seen = httpx.get(f"{MCP_LOCAL}/debug/log").json()
    modern = [e for e in seen if e["path"] == "/open/mcp"]
    check(bool(modern) and modern[-1]["headers"].get("mcp-protocol-version") == "2026-07-28"
          and "mcp-session-id" not in modern[-1]["headers"], "modern requests carry the version header and no session")
    lg = await add({"title": "Legacy", "url": f"{MCP_URL}/legacy/mcp", "auth": "none"})
    check(lg["status"] == "connected" and len(lg["tools"]) >= 4, "legacy server falls back to initialize")

    tk = await add({"title": "Tok", "url": f"{MCP_URL}/token/mcp", "auth": "token", "token": "wrong"})
    check(tk["status"] == "needs_auth", f"a wrong token needs auth ({tk['status']} {tk.get('last_error')})")
    r = await c.put(f"{BASE}/api/mcp/{tk['id']}/token", headers=h, json={"token": "test-token-123"})
    check(r.status_code == 200 and r.json()["status"] == "connected", "a stored token connects")
    check("test-token-123" not in (await c.get(f"{BASE}/api/mcp", headers=h)).text, "the token is not in the list")

    oa = await add({"title": "OAuth", "url": f"{MCP_URL}/oauth/mcp", "auth": "oauth"})
    check(oa["status"] == "needs_auth", "an oauth server starts unconnected")
    r = await c.post(f"{BASE}/api/mcp/{oa['id']}/connect", headers=h)
    if check(r.status_code == 200, f"oauth sign-in starts ({r.status_code} {r.text[:200]})"):
        url = r.json()["authorize_url"]
        q = dict(urllib.parse.parse_qsl(urllib.parse.urlparse(url).query))
        check(q.get("code_challenge_method") == "S256" and q.get("resource") == f"{MCP_URL}/oauth/mcp",
              "PKCE and resource sent")
        auth = httpx.get(url.replace(MCP_URL, MCP_LOCAL), follow_redirects=False)
        cb = auth.headers["location"]
        check("/oauth/callback?" in cb, f"redirects back to AGENT ({cb[:80]})")
        page = await c.get(BASE + "/oauth/callback?" + urllib.parse.urlparse(cb).query)
        check("is connected" in page.text, "the callback page reports success")
        oa = (await c.get(f"{BASE}/api/mcp/{oa['id']}", headers=h)).json()
        check(oa["status"] == "connected" and len(oa["tools"]) >= 4, f"oauth server connected ({oa['status']})")
        replay = await c.get(BASE + "/oauth/callback?" + urllib.parse.urlparse(cb).query)
        check("is connected" not in replay.text, "a callback cannot be replayed")
        listed = (await c.get(f"{BASE}/api/vault/secrets", headers=h)).json()
        check(any(x["kind"] == "o_auth" for x in listed) and "at-" not in json.dumps(listed),
              "tokens sit in the vault only")
        _, ev = await chat(token, script(call("mcp__oauth__add", {"a": 40, "b": 2}), "@say {{last}}"))
        check(answer(ev).strip() == "42", f"an MCP tool runs through OAuth ({answer(ev)[:80]!r})")

    _, ev = await chat(token, script(call("mcp__open__delete_everything"), "@say {{last}}"),
                       on_request=lambda e: {"type": "deny"})
    check(any(e["type"] == "request" and e["request"]["kind"] == "approval" for e in ev),
          "a tool without readOnlyHint asks first")
    _, ev = await chat(token, script(call("mcp__open__echo", {"text": "ro"}), "@say {{last}}"))
    check(not any(e["type"] == "request" for e in ev) and "echo: ro" in answer(ev), "a read-only tool runs on its own")

    # Questions from a service while a tool runs (elicitation), modern and
    # legacy. The legacy one used to hang until a timeout.
    def answer_form(e):
        k = e["request"]["kind"]
        if k == "mcp_form":
            names = [f["name"] for f in e["request"]["fields"]]
            check(names == ["name", "color"] and e["request"]["fields"][1]["kind"] == "choice",
                  f"form fields from the schema ({names})")
            return {"type": "form", "values": {"name": "Ada", "color": "green"}}
        if k == "mcp_link":
            check(e["request"]["url"] == "https://example.com/setup", "link request shows the URL")
            return {"type": "done"}
        return {"type": "approve"}

    async def elicit(path: str):
        started = time.time()
        _, ev = await chat(token, script(call(f"mcp__{path}__ask_name"), call(f"mcp__{path}__open_page"),
                                         call(f"mcp__{path}__use_model"), "@say done"), on_request=answer_form)
        kinds = [e["request"]["kind"] for e in ev if e["type"] == "request"]
        out = outputs(ev)
        check(kinds == ["mcp_form", "mcp_link"], f"{path}: form and link cards ({kinds})")
        check("hello Ada (green)" in out, f"{path}: the form answer reached the tool ({out[:120]})")
        check("page step: accept" in out, f"{path}: the link step was confirmed")
        check("sampling: decline" in out, f"{path}: sampling is declined without asking")
        check(time.time() - started < 15, f"{path}: no hang ({time.time() - started:.1f}s)")

    await asyncio.gather(elicit("open"), elicit("legacy"))

    # mcp_add needs permission, then shows a connect card.
    _, ev = await chat(token, "@say {{tools}}")
    check("mcp_add" in answer(ev), "service management is available by default")
    await c.put(f"{BASE}/api/settings/mcp", headers=h, json={"access": "use"})
    _, ev = await chat(token, "@say {{tools}}")
    check("mcp_add" not in answer(ev), "explicit use-only access hides service management")
    await c.put(f"{BASE}/api/settings/mcp", headers=h, json={"access": "manage"})

    def connect(e):
        if e["request"]["kind"] == "mcp_connect":
            sid = e["request"]["server"]
            httpx.put(f"{BASE}/api/mcp/{sid}/token", headers=h, json={"token": "test-token-123"})
            return {"type": "connected"}
        return {"type": "dismiss"}

    _, ev = await chat(token, script(
        call("mcp_add", {"title": "Tok2", "url": f"{MCP_URL}/token/mcp", "auth": "token", "purpose": "e2e"}),
        "@say {{last}}"), on_request=connect)
    check(any(e["type"] == "request" and e["request"]["kind"] == "mcp_connect" for e in ev),
          "mcp_add shows a connect card")
    _, ev = await chat(token, script(call("mcp__tok2__whoami"), "@say {{last}}"))
    check("auth=" in answer(ev), f"the added server's tools are offered next turn ({answer(ev)[:60]!r})")
    await c.put(f"{BASE}/api/settings/mcp", headers=h, json={"access": "use"})


async def browser_checks(c: httpx.AsyncClient, token: str, h: dict):
    """The agent browses, the sign-in card stores a login, browser-hub fills
    it from the vault. The code is supplied only to the waiting browser."""
    import pyotp
    from nacl.public import PublicKey, SealedBox
    codes = []
    password, seed = "s3cret-Pa55", "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"
    origin = SITE

    def sign_in(e):
        r = e["request"]
        if r["kind"] == "credential":
            check(r["origin"] == origin, f"the card asks for the page's origin ({r['origin']})")
            check([f["name"] for f in r["fields"]] == ["username", "password"], "no seed requested")
            return {"type": "credential", "fields": {"username": "ada", "password": password}}
        if r["kind"] == "verification":
            check(r["origin"] == origin and r["purpose"], "verification is explained and origin-bound")
            codes.append(pyotp.TOTP(seed).now())
            box = SealedBox(PublicKey(bytes(r["public_key"])))
            return {"type": "verification", "sealed_code": list(box.encrypt(codes[-1].encode()))}
        return {"type": "dismiss"}

    cid, ev = await chat(token, script(
        call("browser_open", {"url": f"{SITE}/account"}),
        call("browser_login", {"name": "Test site"}),
        call("browser_screenshot"),
        "@say {{out:1}}"), on_request=sign_in)
    check(calls(ev) == ["browser_open", "browser_login", "browser_screenshot"], f"browser tools ran ({calls(ev)})")
    check("sign-in form" in outputs(ev).split(" | ")[0], "the first view points at the sign-in form")
    check("Signed in as ada" in answer(ev), "signed in through the 3-step form")
    check("3 step(s): username, then password, then otp" in answer(ev), f"steps reported ({answer(ev)[:120]!r})")
    check(any(e["type"] == "image" for e in ev), "the screenshot is shown in the chat")
    check(len(codes) == 1 and password not in json.dumps(ev) and codes[0] not in json.dumps(ev), "no password or code in any chat event")

    _, ev = await chat(token, script(call("browser_open", {"url": f"{SITE}/echo"}),
                                     call("browser_type", {"ref": 2, "text": "x"}), "@say {{last}}"), on_request=lambda e: {"type": "approve"})
    check(not any(e['type'] == 'request' and e['request'].get('tool') == 'browser_type' for e in ev),
          'Smart does not prompt for browser typing')
    check("password field" in answer(ev), "typing into a password field is refused")

    before = httpx.get(f"{SITE_LOCAL}/stats").json()["logins"]
    _, ev = await chat(token, script(call("browser_open", {"url": f"{SITE}/account"}), "@say {{last}}"))
    check("Signed in as ada" in answer(ev) and not any(e["type"] == "request" for e in ev),
          "a new conversation's browser is already signed in")
    check(httpx.get(f"{SITE_LOCAL}/stats").json()["logins"] == before, "no new sign-in was needed")
    async with Chat(token) as ch:
        opened = json.dumps(await ch.open(cid))
        check(password not in opened and all(code not in opened for code in codes), "no secret in the stored transcript")
    prompts = []

    def choose_phone(e):
        r = e["request"]
        prompts.append(r["kind"])
        if r["kind"] == "choice" and "Phone prompt" in r["options"]:
            return {"type": "choose", "option": r["options"].index("Phone prompt")}
        if r["kind"] == "choice" and r["options"] == ["Check sign-in"]:
            return {"type": "choose", "option": 0}
        return {"type": "dismiss"}

    _, phone = await chat(token, script(call("browser_open", {"url": f"{SITE}/choose"}),
                                      call("browser_login", {"purpose": "Read account details"}),
                                      "@say {{last}}"), on_request=choose_phone)
    check(prompts == ["choice", "choice"] and "Waiting for approval" in answer(phone),
          "saved login offers phone approval, rechecks the page, and never asks for a code")
    kinds = sorted(s["kind"] for s in (await c.get(f"{BASE}/api/vault/secrets", headers=h)).json())
    check("login" in kinds and "browser_state" in kinds, f"the vault holds the sign-in and the saved state ({kinds})")

    help_script = script(call("browser_open", {"url": f"{SITE}/help"}),
                         call("browser_request_help", {"reason": "Finish this step.", "resume": "Check status."}),
                         "@say {{last}}")
    cid, events = await chat(token, help_script)
    pending = next(e for e in events if e["type"] == "request" and e["request"]["kind"] == "browser_help")
    check(pending["request"]["origin"] == SITE and events[-1].get("stopped") is True,
          "dismissing direct control cancels the browser without returning page data")
    url = f"{BASE}/api/conversations/{cid}/viewer/{pending['id']}"
    packet = {"public_key": [1]*32, "ciphertext": ""}
    check((await c.post(url, json=packet)).status_code == 401 and
          (await c.post(url, headers=h, json=packet)).status_code == 404,
          "viewer requires a signed-in device and a live request")


async def device_checks(c: httpx.AsyncClient, token: str, h: dict):
    """A device offers a capability over its own socket; the agent sees it
    only while the device is online and the tool is on."""
    r = await c.post(f"{BASE}/api/auth/login", json={"password": PASSWORD, "device_name": "Test Phone"})
    phone = r.json()["token"]
    url = BASE.replace("http", "ws", 1) + f"/devices/ws?token={phone}"
    loc = {"name": "location", "description": "Current location of the device",
           "parameters": {"type": "object", "properties": {"accuracy": {"type": "string"}}}}
    _, ev = await chat(token, "@say {{tools}}")
    check("device_location" not in answer(ev), "no device tool while no device is online")
    async with websockets.connect(url) as dev:
        await dev.send(json.dumps({"type": "hello", "platform": "android", "app_version": "e2e", "tools": [loc]}))
        await asyncio.sleep(0.2)
        online = (await c.get(f"{BASE}/api/devices", headers=h)).json()
        check([(d["name"], d["tools"]) for d in online] == [("Test Phone", ["location"])],
              f"device listed ({[(d['name'], d['tools']) for d in online]})")

        async def serve():
            msg = json.loads(await dev.recv())
            check(msg["type"] == "call" and msg["tool"] == "location" and msg["arguments"] == {"accuracy": "high"},
                  f"the device gets the call without the device argument ({msg})")
            await dev.send(json.dumps({"type": "result", "id": msg["id"], "ok": True,
                                       "output": '{"lat": 37.5665, "lon": 126.978}'}))

        server = asyncio.create_task(serve())
        _, ev = await chat(token, script(
            "@say {{system}}") )
        check("Test Phone (android): location" in answer(ev), "the system prompt lists the device")
        _, ev = await chat(token, script(
            call("device_location", {"device": "Test Phone", "accuracy": "high"}), "@say {{last}}"))
        await server
        check("37.5665" in answer(ev) and not any(e["type"] == "request" for e in ev),
              f"the agent got the location ({answer(ev)[:80]!r})")

        # The user turns it off on the device.
        await dev.send(json.dumps({"type": "tools", "tools": []}))
        await asyncio.sleep(0.2)
        _, ev = await chat(token, "@say {{tools}}")
        check("device_location" not in answer(ev), "a capability turned off disappears")
        _, ev = await chat(token, script(call("device_location", {"device": "Test Phone"}), "@say {{last}}"))
        check("turned it off" in answer(ev) or "unknown" in answer(ev).lower() or "not" in answer(ev),
              f"calling it anyway fails ({answer(ev)[:80]!r})")
        await dev.send(json.dumps({"type": "tools", "tools": [loc]}))
        await asyncio.sleep(0.2)

        # Revoking the session drops the device connection.
        sid = next(s["id"] for s in (await c.get(f"{BASE}/api/sessions", headers=h)).json()
                   if s["name"] == "Test Phone")
        await c.delete(f"{BASE}/api/sessions/{sid}", headers=h)
        try:
            await asyncio.wait_for(dev.recv(), 5)
            closed = False
        except websockets.ConnectionClosed:
            closed = True
        check(closed, "revoking the session closes the device socket")
    await asyncio.sleep(0.2)
    check((await c.get(f"{BASE}/api/devices", headers=h)).json() == [], "an offline device is gone")
    _, ev = await chat(token, "@say {{tools}}")
    check("device_location" not in answer(ev), "an offline device's tools are gone")
    try:
        async with websockets.connect(url) as dev:
            rejected = False
    except websockets.InvalidStatus as e:
        rejected = e.response.status_code == 401
    check(rejected, "a revoked token cannot connect a device")


async def node_checks(c: httpx.AsyncClient, token: str, h: dict):
    """A "My Computer" environment: envd (built for this host) dials the
    server address through core's relay, as the desktop app does."""
    import pathlib, subprocess, tempfile
    envd = pathlib.Path(os.environ.get("ENVD_BIN", "target/debug/envd"))
    if not envd.exists():
        check(False, f"envd binary missing ({envd})")
        return
    r = await c.post(f"{BASE}/api/envs", headers=h, json={"name": "e2e-pc", "provider": "node"})
    pairing = r.json().get("pairing_token")
    check(r.status_code == 200 and pairing, "a node environment gives a pairing token")
    root = tempfile.mkdtemp(prefix="agent-e2e-")
    pathlib.Path(root, "note.txt").write_text("node-marker-77\n")
    proc = subprocess.Popen([str(envd), "--hub-url", BASE.replace("http", "ws", 1), "--name", "e2e-pc",
                             "--token", pairing, "--mode", "read-only", "--root", root],
                            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    try:
        state = None
        for _ in range(40):
            envs = (await c.get(f"{BASE}/api/envs", headers=h)).json()
            state = next((e for e in envs if e["name"] == "e2e-pc"), {}).get("state")
            if state == "connected":
                break
            await asyncio.sleep(0.25)
        check(state == "connected", f"envd connects through the server address ({state})")
        _, ev = await chat(token, script(call("env_read_file", {"env": "e2e-pc", "path": f"{root}/note.txt"}),
                                         call("env_exec", {"env": "e2e-pc", "cmd": "echo hi"}),
                                         "@say {{out:0}} | {{out:1}}"), on_request=lambda e: {"type": "approve"})
        check("node-marker-77" in answer(ev), "the agent reads a file on the computer")
        check("read" in answer(ev).split("|")[1].lower() or "not allowed" in answer(ev).lower()
              or "error" in answer(ev).lower(), f"read-only refuses exec ({answer(ev)[-80:]!r})")
    finally:
        proc.terminate()
        proc.wait(5)
        await c.delete(f"{BASE}/api/envs/e2e-pc", headers=h)
    try:
        async with websockets.connect(BASE.replace("http", "ws", 1) + "/envd/connect?name=e2e-pc",
                                      additional_headers={"authorization": "Bearer wrong"}):
            refused = False
    except websockets.InvalidStatus as e:
        refused = e.response.status_code in (401, 404)
    check(refused, "the relay refuses a wrong environment token")


async def vault_checks(c: httpx.AsyncClient, h: dict):
    secret_value = "s3cr3t-e2e-value-zz9"
    body = {"kind": "api_token", "name": "Echo", "origin": "https://postman-echo.com", "fields": {"token": secret_value}}
    r = await c.post(f"{BASE}/api/vault/secrets", headers=h, json=body)
    check(r.status_code == 200, f"secret stored ({r.status_code} {r.text[:120]})")
    info = r.json()
    check(secret_value not in r.text and info["fields"] == ["token"], "store response holds field names only")
    listed = await c.get(f"{BASE}/api/vault/secrets", headers=h)
    check(secret_value not in listed.text and any(s["id"] == info["id"] for s in listed.json()), "list holds metadata only")
    check((await c.get(f"{BASE}/api/vault/secrets")).status_code == 401, "vault API requires a session")
    bad = dict(body, origin="file:///etc/passwd")
    check((await c.post(f"{BASE}/api/vault/secrets", headers=h, json=bad)).status_code == 400, "non-http origins rejected")
    r = await c.put(f"{BASE}/api/vault/secrets/{info['id']}", headers=h, json=dict(body, fields={"token": "rotated-value"}))
    check(r.status_code == 200 and "rotated-value" not in r.text, "replacing values returns metadata only")
    check((await c.delete(f"{BASE}/api/vault/secrets/{info['id']}", headers=h)).status_code == 204, "secret deleted")


async def conversation_checks(c: httpx.AsyncClient, token: str, h: dict):
    cid, ev = await chat(token, "Count to 30\n@count 1 30")
    deltas = [e for e in ev if e["type"] == "assistant_delta"]
    check(len(deltas) >= 30, f"reply is streamed ({len(deltas)} deltas)")
    listed = (await c.get(f"{BASE}/api/conversations", headers=h)).json()
    check(any(x["id"] == cid and x["title"] == "Count to 30" for x in listed), "conversation listed with a title")
    _, ev = await chat(token, "@say last: {{prev}}", cid)
    check(answer(ev).rstrip().endswith("30"), "follow-up keeps the conversation history")
    async with Chat(token) as ch:
        opened = await ch.open(cid)
        kinds = [i["type"] for i in opened["items"]]
        check(kinds == ["user", "assistant", "user", "assistant"], f"reopen replays the transcript ({kinds})")
        check(not opened["running"], "reopened conversation is idle")

    async with Chat(token) as ch:
        await ch.open()
        await ch.ws.send(json.dumps({"type": "user_message", "text": '@progress app_list {} @say done'}))
        events = []
        while True:
            event = await ch.recv(timeout=5)
            events.append(event)
            if event.get("activity", {}).get("phase") == "generating":
                async with Chat(token) as observer:
                    live = await observer.open(created(events))
                    check(live["activity"] == event["activity"] and not any(i["type"] == "tool" for i in live["items"]),
                          "generation is visible on another device before tool execution")
            if event["type"] == "request":
                await ch.ws.send(json.dumps({"type": "respond", "request": event["id"], "response": {"type": "approve"}}))
            if event["type"] == "turn_done":
                break
    phases = [e["activity"]["phase"] for e in events if e["type"] == "activity"]
    check(phases == ["preparing", "reasoning", "generating", "executing", "reviewing", "responding"],
          f"tool generation is distinct from execution ({phases})")
    generating = next(e["activity"] for e in events if e.get("activity", {}).get("phase") == "generating")
    check(generating["tool"] == "app_list" and "arguments" not in generating, "only the tool name is previewed")
    async with Chat(token) as ch:
        replay = await ch.open(created(events))
        check(replay["activity"] is None and "PRIVATE_TRACE" not in json.dumps([events, replay]),
              "idle on reopen; private reasoning never reaches the client")
        check([i["text"] for i in replay["items"] if i["type"] == "summary"] == ["Check the workspace first."],
              "public summary deltas replay as one summary")

    # Stop keeps the streamed text; the conversation continues.
    async with Chat(token) as ch:
        await ch.open()
        await ch.ws.send(json.dumps({"type": "user_message", "text": "@slow 0.05 " + "word " * 400}))
        got = []
        while len(answer(got)) < 80:
            got.append(await ch.recv())
        await ch.ws.send(json.dumps({"type": "stop"}))
        while (e := await ch.recv())["type"] != "turn_done":
            pass
        check(e.get("stopped") is True, "stop ends the turn as stopped")
        stop_cid = created(got)
    async with Chat(token) as ch:
        partial = [i for i in (await ch.open(stop_cid))["items"] if i["type"] == "assistant"]
        check(partial and 40 < len(partial[-1]["text"]) < 1000, "stopped reply keeps the streamed text")
    _, ev = await chat(token, "@say OK", stop_cid)
    check(answer(ev) == "OK", "a stopped conversation can continue")

    # Reattach: a turn keeps running when its socket closes.
    async with Chat(token) as ch:
        await ch.open()
        await ch.ws.send(json.dumps({"type": "user_message", "text": "@count 1 60 0.02"}))
        while (e := await ch.recv())["type"] != "assistant_delta":
            if e["type"] == "created":
                live = e["conversation"]["id"]
    async with Chat(token) as ch:
        opened = await ch.open(live)
        check(opened["activity"]["phase"] == "responding", "live phase survives reattachment")
        rest = []
        if opened["running"]:
            while (e := await ch.recv())["type"] != "turn_done":
                rest.append(e)
        text = "".join(i["text"] for i in opened["items"] if i["type"] == "assistant") + answer(rest)
        check(opened["running"] and text.rstrip().endswith("60"), f"reattached to a running turn (running={opened['running']})")

    # LLM errors surface as an error event.
    _, ev = await chat(token, "@fail 500 mock outage")
    # The created conversation title contains the user's script, not the upstream error.
    errors = [e["message"] for e in ev if e["type"] == "error"]
    check(any("500" in msg for msg in errors) and all("mock outage" not in msg for msg in errors),
          "LLM status is shown without exposing the upstream body")

    check((await c.delete(f"{BASE}/api/conversations/{cid}", headers=h)).status_code == 204, "conversation deleted")
    check(all(x["id"] != cid for x in (await c.get(f"{BASE}/api/conversations", headers=h)).json()),
          "deleted conversation is gone")
    check((await c.delete(f"{BASE}/api/conversations/{cid}", headers=h)).status_code == 404, "deleting twice is 404")
    async with Chat(token) as ch:
        check((await ch.open(cid))["type"] == "error", "opening a deleted conversation reports an error")


async def subagent_checks(c, token, h):
    url = BASE + '/api/settings/features'
    saved = (await c.get(url, headers=h)).raise_for_status().json()
    async def configure(**settings):
        return (await c.patch(url, headers=h, json={'subagents': settings})).raise_for_status().json()
    def delegate(*tasks):
        return call('subagent_run', {'tasks': [
            {'agent': 'explorer', 'title': f'job-{i}', 'task': task} for i, task in enumerate(tasks)]})
    def approve(_):
        return {'type': 'approve'}
    try:
        check(not saved['subagents']['enabled'], 'subagents opt in')
        await configure(enabled=True, max_concurrent=2, max_runs_per_turn=2)
        legacy = (await c.put(url, headers=h, json={'notes': saved['notes']})).raise_for_status().json()
        check(legacy['subagents']['enabled'], 'legacy note save preserves delegation')
        _, ev = await chat(token, script(delegate('@say first', '@say second'), delegate('@say over'), '@say done'), on_request=approve)
        tools = [e for e in ev if e['type'] == 'tool_result']
        check(len(tools) == 2 and tools[0]['ok'] and not tools[1]['ok'] and 'over' not in outputs(ev), 'shared per-turn delegation budget')
        check('first' in outputs(ev) and 'second' in outputs(ev) and answer(ev) == 'done', 'reports only, no child deltas in parent')
        _, ev = await chat(token, script(delegate('@fail 400 failed', '@say other report'), '@say done'), on_request=approve)
        results = json.loads(outputs(ev))['results']
        check([r['status'] for r in results] == ['failed', 'completed'] and results[1]['summary'] == 'other report', 'one child failure does not discard sibling reports')
        skill = (await c.post(BASE+'/api/skills', headers=h, json={'name':'delegate-note','description':'Delegation test','body':'allowed-marker','files':[]})).raise_for_status().json()
        server = (await c.post(BASE+'/api/mcp', headers=h, json={'title':'Delegated','url':MCP_URL+'/open/mcp','auth':'none'})).raise_for_status().json()
        try:
            agents = [dict(a,skills=[skill['id']],mcp_servers=[server['id']]) if a['name']=='explorer' else a for a in saved['subagents']['agents']]
            await configure(agents=agents)
            tasks = [script(call('skill_read', {'name':'delegate-note'}),'@say ok'),script(call('mcp__delegated__echo',{'text':'test-allowed'}),'@say ok')]
            _, ev = await chat(token, script(delegate(*tasks), '@say done'), on_request=approve)
            runs = [e['run'] for e in ev if e['type']=='subagent' and e['run']['status']=='completed']
            logs = str([r['activity'][0]['output'] for r in runs])
            check(len(runs)==2 and 'allowed-marker' in logs and 'test-allowed' in logs, 'selected skill and read-only service available to child')
            check(all(r['usage']['input']>0 and r['usage']['output']>0 and r['usage']['estimated'] for r in runs), 'usage estimated when mock omits counts')
            _, ev = await chat(token,script(delegate(script(call('mcp__delegated__delete_everything'),'@say ok'),script(call('skill_read',{'name':'other'}),'@say ok')),'@say done'),on_request=approve)
            runs = [e['run'] for e in ev if e['type']=='subagent' and e['run']['status']=='completed']
            check(len(runs)==2 and all(not r['activity'][0]['ok'] for r in runs), 'disallowed skill and mutating MCP tool blocked')
        finally:
            await configure(agents=saved['subagents']['agents'])
            await c.delete(BASE+'/api/mcp/'+server['id'],headers=h)
            await c.delete(BASE+'/api/skills/'+skill['id'],headers=h)
        await configure(max_steps=1)
        _, ev = await chat(token, script(delegate(call('notes_search')), '@say done'), on_request=approve)
        check('limit_reached' in outputs(ev), 'child stops at step cap')
        await configure(max_steps=20)
        cid, ev = await chat(token, script(delegate(script(call('subagent_run'), '@say safe'), script(call('env_exec'), '@say safe')), '@say done'), on_request=approve)
        runs = [e['run'] for e in ev if e['type'] == 'subagent' and e['run']['status'] == 'completed']
        check(len(runs) == 2 and all(not r['activity'][0]['ok'] for r in runs) and calls(ev) == ['subagent_run'], 'direct recursion and read-only shell call blocked')
        async with Chat(token) as ch:
            opened = await ch.open(cid)
            check(len([i for i in opened['items'] if i['type'] == 'subagent']) == 2, 'reopen restores one record per child')
        async with Chat(token) as ch:
            await ch.open()
            text = script(delegate('@slow 1 waiting for parent stop'), '@say should not run')
            await ch.ws.send(json.dumps({'type':'user_message','text':text}))
            stopping = stopped = False
            while True:
                ev = await ch.recv(4)
                if ev['type'] == 'request':
                    await ch.ws.send(json.dumps({'type':'respond','request':ev['id'],'response':approve(ev)}))
                if ev['type'] == 'subagent':
                    if ev['run']['status'] == 'running' and not stopping:
                        stopping = True
                        await ch.ws.send(json.dumps({'type':'stop'}))
                    if ev['run']['status'] == 'cancelled':
                        stopped = True
                if ev['type'] == 'turn_done':
                    check(stopped and ev['stopped'], 'parent stop cancels its children')
                    break
        async with Chat(token) as ch:
            await ch.open()
            text = script(delegate('@slow 1 waiting for cancellation', '@slow 1 also waiting for cancellation'), '@say done')
            await ch.ws.send(json.dumps({'type':'user_message', 'text':text}))
            active, cancelled, requested = set(), set(), False
            while True:
                ev = await ch.recv(4)
                if ev['type'] == 'request':
                    await ch.ws.send(json.dumps({'type':'respond','request':ev['id'],'response':approve(ev)}))
                elif ev['type'] == 'subagent':
                    run = ev['run']
                    if run['status'] == 'running':
                        active.add(run['id'])
                        if len(active) == 2 and not requested:
                            requested = True
                            check((await c.post(BASE+'/api/subagents/'+run['id']+'/stop',headers=h)).json(), 'stop one parallel child')
                    elif run['status'] == 'cancelled':
                        cancelled.add(run['id'])
                        if len(cancelled)==1:
                            await configure(enabled=False)
                elif ev['type'] == 'turn_done':
                    break
            check(len(cancelled)==2, 'disabling feature cancels remaining work')
    finally:
        await configure(**saved['subagents'])


async def schedule_checks(c, token, h):
    url = BASE + '/api/schedules'
    trigger = dict(frequency='weekly', weekdays=[1, 3], date='2026-01-01', time='09:00', timezone='Asia/Seoul')
    definition = dict(name='Morning report', action=dict(type='agent', prompt='@say report-ready'),
                      trigger=trigger, notify='always')
    check((await c.get(url)).status_code == 401, 'schedules require sign in')
    times = (await c.post(url + '/preview', headers=h, json=trigger)).json()
    check(len(times) == 3 and times[0] < times[1], 'next three runs')
    _, events = await chat(token, script(call('schedule_create', {'definition': definition}), '@say done'),
                           on_request=lambda e: {'type': 'approve'})
    check(any(e['type'] == 'request' and e['request']['tool'] == 'schedule_create' for e in events),
          'chat confirms task creation')
    task = (await c.get(url, headers=h)).json()['tasks'][0]
    item = url + '/' + task['id']
    async def change(op, revision=1, **data):
        return await c.post(item, headers=h, json=dict(operation=op, revision=revision, **data))
    async def result(revision):
        for _ in range(60):
            runs = (await c.get(item, headers=h)).json()
            if runs and runs[0]['revision'] == revision and runs[0]['state'] not in ('queued', 'running'):
                return runs[0]
            await asyncio.sleep(.1)
        raise AssertionError('scheduled run did not finish')
    check((await change('run')).is_success, 'manual dispatch')
    run = await result(1)
    check(run['state'] == 'succeeded' and run['result'] == 'report-ready', 'agent returns scheduled result')
    check(all(x['id'] != run['conversation'] for x in (await c.get(BASE + '/api/conversations', headers=h)).json()),
          'scheduled conversation hidden until follow-up')
    check((await c.get(url, headers=h)).json()['tasks'][0]['next_at'] == task['next_at'], 'manual runs keep schedule')
    check((await change('pause')).is_success and not (await change('resume')).is_success, 'stale edit rejected')
    definition['action']['prompt'] = '@call ask_user {"question":"Proceed?","options":["yes","no"]}'
    check((await change('edit', 2, definition=definition)).is_success, 'update paused schedule')
    await change('run', 3)
    check((await result(3))['state'] == 'needs_attention', 'unattended request never waits for approval')
    definition['action'] = dict(type='reminder', message='Remember')
    await change('edit', 3, definition=definition)
    await change('run', 4)
    check((await result(4))['result'] == 'Remember', 'reminder without a model')
    policy_url = BASE + '/api/settings/policy'
    policy = (await c.get(policy_url, headers=h)).json()
    async def install(value):
        app = dict(name='scheduled-test', code=f'return {value};', tests='', args={}, read=[], write=[], fetch=[])
        _, events = await chat(token, script(call('app_save', app), '@say done'), on_request=lambda _: {'type':'approve'})
        check('installed' in outputs(events), 'install scheduled app')
    await install(42)
    definition['action'] = dict(type='app', name='scheduled-test', args={})
    await change('edit', 4, definition=definition)
    saved = await c.put(policy_url, headers=h, json={**policy, 'rules':{**policy['rules'], 'runtime_run':'auto'}})
    saved.raise_for_status()
    try:
        await change('run', 5)
        app_run = await result(5)
        check(app_run['state'] == 'succeeded' and '42' in app_run['result'], 'scheduled app returns result')
        await install(43)
        await change('run', 5)
        for _ in range(60):
            runs = (await c.get(item, headers=h)).json()
            if runs[0]['id'] != app_run['id'] and runs[0]['state'] not in ('running', 'queued'):
                break
            await asyncio.sleep(.1)
        check('App changed' in runs[0]['result'], 'app replacement requires review')
    finally:
        (await c.put(policy_url, headers=h, json={**policy, 'revision':saved.json()['revision']})).raise_for_status()
        await c.delete(BASE + '/api/apps/scheduled-test', headers=h)
    check((await change('delete', 5)).is_success, 'delete schedule')


async def note_checks(c, token, h):
    settings = BASE + '/api/settings/features'
    async def access(level):
        (await c.put(settings, headers=h, json={'notes':level})).raise_for_status()
    async def prompt():
        return answer((await chat(token, '@say {{tools}} {{system}}'))[1])
    url = BASE + '/api/notes'
    text = await prompt()
    check(all(name in text for name in ('notes_search', 'notes_read', 'notes_write', 'Persistent notes')),
          'notes and instructions available by default')
    _, events = await chat(token, script(call('notes_write', {'title':'배포하기','content':'marker-345 %_'}), '@say {{last}}'))
    check('revision' in outputs(events), 'agent can create a note')
    rows = (await c.post(url+'/search', headers=h, json={'query':'배포 %_'})).raise_for_status().json()['results']
    check(len(rows)==1, 'literal partial match, multiple terms and Korean')
    note = rows[0]['id']
    await access('read')
    text = await prompt()
    check('notes_search' in text and 'notes_read' in text and 'notes_write' not in text and 'Save durable' not in text and 'marker-345' not in text and '배포하기' not in text, 'read-only prompt without note contents')
    _, events = await chat(token, script(call('notes_read', {'id':note}), '@say {{last}}'))
    check('marker-345' in outputs(events), 'explicit read returns content')
    await access('off')
    text = await prompt()
    check('notes_' not in text and 'Persistent notes' not in text, 'explicit off removes tools and instructions')
    _, events = await chat(token, script(call('notes_read', {'id':note}), '@say {{last}}'))
    check('marker-345' not in outputs(events), 'disabled route rejects direct call')
    update = {'title':'Changed','id':note,'content':'New text','revision':1}
    check((await c.post(url, headers=h, json=update)).status_code==200, 'owner edits while disabled')
    check((await c.post(url, headers=h, json=update)).status_code==409, 'stale update rejected')
    check((await c.delete(url+'/'+note+'?revision=2', headers=h)).status_code==200, 'owner deletes note')

    # Revocation must win even when approval arrives after the settings change.
    policy_url = BASE + '/api/settings/policy'
    policy = (await c.get(policy_url, headers=h)).json()
    saved = (await c.put(policy_url, headers=h, json={**policy, 'mode':'ask'})).raise_for_status().json()
    await access('read_write')
    try:
        async with Chat(token) as ch:
            await ch.open()
            msg = script(call('notes_write', {'title':'Revoked', 'content':'not saved'}), '@say {{last}}')
            await ch.ws.send(json.dumps({'type':'user_message', 'text':msg}))
            denied = False
            while True:
                event = await ch.recv(5)
                if event['type'] == 'request':
                    await access('off')
                    await ch.ws.send(json.dumps({'type':'respond', 'request':event['id'], 'response':{'type':'approve'}}))
                if event['type'] == 'tool_result':
                    denied = 'feature unavailable' in event['output']
                if event['type'] == 'turn_done':
                    break
            check(denied, 'turning off access invalidates a pending write')
    finally:
        await access('read_write')
        (await c.put(policy_url, headers=h, json={**policy, 'revision':saved['revision']})).raise_for_status()


async def main():
    started = time.time()
    async with httpx.AsyncClient(timeout=60) as c:
        st = (await c.get(f"{BASE}/api/status")).json()
        check(not st["configured"], "server is not set up yet")
        check(st["llm_defaults"]["has_key"], "server env provides an LLM key")
        check("opencode-go" in [p["id"] for p in st["llm_defaults"]["presets"]], "setup exposes provider presets")
        draft = {"name":"Go", "preset":"opencode-go", "base_url":st["llm_defaults"]["base_url"].removesuffix("/v1")+"/go",
                 "api_key":"mock-go-key", "headers":{"X-Test-Client":"mock-go-header"}, "model":""}
        r = await c.post(f"{BASE}/api/llm/models", json={"setup_code":CODE,"provider":draft})
        check(r.status_code == 200 and "mock-other" in r.json(), "discover models before saving a preset with credentials")
        r = await c.post(f"{BASE}/api/setup", json={"setup_code":CODE,"password":PASSWORD,"device_name":"invalid","provider":draft})
        check(r.status_code == 400, "setup rejects empty model without claiming server")
        r = await c.post(f"{BASE}/api/llm/models", json={"setup_code": "WRONG-CODE", "base_url": st["llm_defaults"]["base_url"]})
        check(r.status_code == 403, "wrong setup code is rejected")
        r = await c.post(f"{BASE}/api/llm/models", json={"setup_code": CODE, "base_url": st["llm_defaults"]["base_url"]})
        check(r.status_code == 200 and r.json() == ["mock-model", "mock-other"], f"models listed ({r.text[:80]})")
        r = await c.post(f"{BASE}/api/setup", json={
            "setup_code": CODE, "password": PASSWORD, "device_name": "e2e web",
            "llm": {"base_url": st["llm_defaults"]["base_url"], "model": st["llm_defaults"]["model"]},
            "create_sandbox": False,
        })
        if not check(r.status_code == 200, f"setup completed ({r.status_code} {r.text[:200]})"):
            sys.exit(1)
        token = r.json()["token"]
        h = {"authorization": f"Bearer {token}"}
        check((await c.get(f"{BASE}/api/status")).json()["configured"], "server reports configured")
        r = await c.post(f"{BASE}/api/setup", json={"setup_code": CODE, "password": "x" * 10, "device_name": "x",
                                                    "llm": {"base_url": "x", "model": "x"}})
        check(r.status_code == 409, "setup cannot run twice")
        check((await c.post(f"{BASE}/api/auth/login", json={"password": "nope", "device_name": "phone"})).status_code == 401,
              "wrong password rejected")
        r = await c.post(f"{BASE}/api/auth/login", json={"password": PASSWORD, "device_name": "e2e phone"})
        check(r.status_code == 200, "second device signs in")
        phone = r.json()["token"]
        check(len((await c.get(f"{BASE}/api/sessions", headers=h)).json()) == 2, "two device sessions listed")

        llm = (await c.get(f"{BASE}/api/settings/llm", headers=h)).json()
        check(llm["key_source"] == "server" and "api_key" not in llm, "LLM settings never return the key")
        await provider_checks(c, token, h, llm)
        check((await c.get(f"{BASE}/api/envs")).status_code == 401, "API requires a session")

        sandbox = c.post(f"{BASE}/api/envs", headers=h, json={"name": ENV, "provider": "docker"})
        # Sections that need no sandbox start while it boots.
        await note_checks(c, token, h)
        await subagent_checks(c, token, h)
        await schedule_checks(c, token, h)
        independent = asyncio.gather(
            runtime_checks(c, token, h), conversation_checks(c, token, h), vault_checks(c, h), mcp_checks(c, token, h),
            browser_checks(c, token, h), device_checks(c, token, h), node_checks(c, token, h),
            return_exceptions=True)
        r = await sandbox
        check(r.status_code == 200 and r.json()["env"]["state"] == "connected", "sandbox created through core")
        dependent = asyncio.gather(environment_checks(c, token, h), request_checks(c, token, h),
                                   skill_checks(c, token, h), project_checks(c, token, h), return_exceptions=True)
        for res in [*await independent, *await dependent]:
            if isinstance(res, BaseException):
                check(False, f"section crashed: {type(res).__name__}: {res}")
        await permission_checks(c, token, h)
        await c.delete(f"{BASE}/api/envs/{ENV}", headers=h)

        sid = next(s["id"] for s in (await c.get(f"{BASE}/api/sessions", headers=h)).json()
                   if s["name"] == "e2e phone")
        check((await c.delete(f"{BASE}/api/sessions/{sid}", headers=h)).status_code == 204, "revoked the phone session")
        check((await c.get(f"{BASE}/api/envs", headers={"authorization": f"Bearer {phone}"})).status_code == 401,
              "revoked token no longer works")

    print(f"\n{len(fails)} failure(s) in {time.time() - started:.0f}s")
    for f in fails:
        print("  -", f)
    sys.exit(len(fails))


if __name__ == '__main__':
    asyncio.run(main())
