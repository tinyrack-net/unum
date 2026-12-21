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
So the checks are about Unum (tools, policy, requests, vault, transcript),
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
from pathlib import Path

import httpx
import websockets

BASE, CODE = sys.argv[1].rstrip("/"), sys.argv[2]
ENV = "sandbox-1"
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


def execute(name, args=None):
    return call('tool_execute', {'name':name, 'arguments':args or {}})


def discover(**filters):
    return script(call('tool_search', filters), '@say {{last}}')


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
        return await self.recv()

    async def recv(self, timeout=60) -> dict:
        # Other suites mutate the conversation list on the same account.
        while True:
            event = json.loads(await asyncio.wait_for(self.ws.recv(), timeout))
            if event["type"] != "conversations_changed":
                return event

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
          "setup creates one regular provider")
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
    check((await c.post(f"{root}/{pid}/default", headers=h, json={"model": " "})).status_code == 400,
          "default model requires a model ID")
    await c.post(f"{root}/{pid}/default", headers=h, json={"model": "mock-other"})
    try:
        check((await c.delete(f"{root}/{pid}", headers=h)).status_code == 409, "cannot delete default")
        check((await c.get(f"{BASE}/api/settings/llm", headers=h)).status_code == 404, "old settings API is absent")
        saved = await c.get(root, headers=h)
        check(saved.json()["default_id"] == pid and "mock-go-key" not in saved.text and "mock-go-header" not in saved.text,
              "preserves selected connection and secrets stay hidden")
        _, ev = await chat(token, "@say 한글 streamed")
        check("한글 streamed" in answer(ev), "Go streams through Vault with required headers and selected model")
    finally:
        await c.post(f"{root}/{initial}/default", headers=h, json={"model": llm["model"]})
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
            switched = await ch.turn("@say switched", selection={"mode":"pinned", "provider":initial, "model":llm["model"]})
            check(answer(switched) == "switched", f"{vendor} can switch back to chat completions")
        if vendor == 'anthropic':
            async with Chat(token) as ch:
                await ch.open()
                ev = await ch.turn('manual model', selection={'mode':'pinned','provider':native_id,'model':'manual'})
                check(answer(ev) == 'manual OK', 'Messages uses model detail output limit for unlisted ID')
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
        await ch.turn("@say kept")
        routes = [i["route"] for i in (await ch.open(cid))["items"] if i["type"] == "user"]
        check([(r["provider"], r["model"]) for r in routes] == [
            (pid, "mock-other"), (pid, "mock-other"), (initial, "mock-other"), (initial, "mock-other")],
            "a chat keeps its model across turns and reopen until the user changes it")
        await ch.turn("@say last", selection=pin)
    async with Chat(token) as ch:
        await ch.open()
        fresh = await ch.turn("@say fresh")
        check((await ch.open(created(fresh)))["items"][0]["route"]["model"] == llm["model"],
              "a new chat starts with the default model")
    local = {"name": "Local", "preset": "custom", "model": "mock-model", "base_url": base + "/local"}
    check((await c.put(f"{root}/{pid}", headers=h, json=local)).status_code == 200, "replace connection")
    check((await c.get(f"{root}/{pid}/models", headers=h)).status_code == 200, "local connection receives no previous credentials")
    check(len((await c.delete(f"{root}/{pid}", headers=h)).json()["providers"]) == 1, "remove connection")
    async with Chat(token) as ch:
        await ch.open(cid)
        check("recovered" in answer(await ch.turn("@say recovered")),
              "a chat whose provider was removed moves to the default model")
        routes = [i["route"] for i in (await ch.open(cid))["items"] if i["type"] == "user"]
        check((routes[-1]["provider"], routes[-1]["model"]) == (initial, llm["model"]),
              "the moved chat keeps the default model as its own")
        await ch.ws.send(json.dumps({"type":"user_message", "text":"@say no", "selection": pin}))
        check((await ch.recv(3))["type"] == "error", "choosing a removed provider is rejected")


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
    check(r.status_code in (404,405), "no environment repair endpoint")


async def project_checks(c: httpx.AsyncClient, token: str, h: dict):
    """Project context adds a working folder and instructions, never a tool boundary."""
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
    _, catalog = await chat(token, script(call('tool_search', {'namespace':'capsule'}),
        execute('capsule_list'), call('skill_read', {'name':'runtime'}), '@say done'),
        project=proj['id'], on_request=lambda _: {'type':'approve'})
    check('capsule_create' in outputs(catalog) and calls(catalog)==['tool_search','capsule_list','skill_read']
          and all(e['ok'] for e in catalog if e['type']=='tool_result'), 'project can discover capsules and use global tools')
    check(proj["path"] == root, "the path is normalized")
    dup = await c.post(f"{BASE}/api/projects", headers=h, json={"name": "Again", "env": ENV, "path": root})
    check(dup.status_code == 400 and "already" in dup.text, "a folder is one project")
    check(any(p["id"] == proj["id"] for p in (await c.get(f"{BASE}/api/projects", headers=h)).json()), "projects listed")

    instructions = BASE + '/api/settings/instructions'
    await c.put(instructions, headers=h, json={'enabled': True, 'content': 'TEST-INSTRUCTION-842'})
    cid, ev = await chat(token, "@say {{system}}", project=proj["id"])
    await c.put(instructions, headers=h, json={'enabled': True, 'content': ''})
    check('TEST-INSTRUCTION-842' in answer(ev), 'project receives custom instructions')
    def change_instructions(_):
        httpx.put(instructions, headers=h, json={'enabled': True, 'content': 'UPDATED-WHILE-WAITING'}).raise_for_status()
        return {'type': 'dismiss'}
    try:
        _, updated = await chat(token, script(call('ask_user', {'question': 'Continue?', 'options': ['Yes', 'No']}),
                                              '@say {{system}}'), cid, on_request=change_instructions)
        check('UPDATED-WHILE-WAITING' in answer(updated), 'custom instructions reload after a tool in the same turn')
    finally:
        await c.put(instructions, headers=h, json={'enabled': True, 'content': ''})
    sys_prompt = answer(ev)
    check("ROOT-RULE-11" in sys_prompt, "the project's AGENTS.md is in the system prompt")
    check("greet: Greets in the project way" in sys_prompt and "other: Claude style skill" in sys_prompt,
          "skills from .agents/skills and .claude/skills are listed")
    check("Project skills:" in sys_prompt and "greet/SKILL.md" in sys_prompt.replace("\\", "/")
          and "before following one" not in sys_prompt, "project skills expose paths without a workflow")
    check("SUB-RULE-22" not in sys_prompt, "nested AGENTS.md is not loaded up front")
    conv = next(x for x in (await c.get(f"{BASE}/api/conversations", headers=h)).json() if x["id"] == cid)
    check(conv["project"] == proj["id"], "the conversation belongs to the project")

    _, ev = await chat(token, script(call("env_exec", {"cmd": "pwd"}), call("env_read_file", {"path": "sub/deep/file.txt"}),
                                     "@say {{out:0}} || {{out:1}}"), cid)
    out = answer(ev)
    check(root in out.split("||")[0], f"commands run in the project folder by default ({out[:100]!r})")
    check("deep" in out.split("||")[1] and "SUB-RULE-22" in out.split("||")[1],
          "reading below a folder with AGENTS.md shows that file")
    _, ev = await chat(token, script(
        call("file_send", {"files": [{"path": "sub/deep/file.txt", "name": "result.txt"}]}),
        call("file_send", {"files": [{"path": "sub/deep/file.txt", "env": "other-env"}]}),
        "@say done"), cid)
    files = [e["file"] for e in ev if e["type"] == "assistant_attachment"]
    assert len(files) == 1, outputs(ev)
    sent = files[0]
    check(sent["name"] == "result.txt" and not [e for e in ev if e['type']=='tool_result'][-1]['ok'],
          "unknown file host does not fall back to the project")
    async with Chat(token) as ch:
        transcript = (await ch.open(cid))["items"]
        check({"type": "assistant_attachment", "file": sent} in transcript,
              "delivered file survives reopening the conversation")
    turn = sum(item['type'] == 'user' for item in transcript) - 1
    branch = (await c.post(f"{BASE}/api/conversations/{cid}/branch", headers=h,
                          json={"turn": turn, "regenerate": False})).raise_for_status().json()
    async with Chat(token) as ch:
        copied = next(i['file'] for i in (await ch.open(branch['id']))['items'] if i['type'] == 'assistant_attachment')
    check(copied['id'] != sent['id'] and (await c.get(f"{BASE}/api/attachments/{copied['id']}", headers=h)).content == b"deep\n",
          "branch has an independent copy of a delivered file")
    archived_branch = f"{BASE}/api/conversations/{branch['id']}/archive"
    (await c.post(archived_branch, headers=h)).raise_for_status()
    url = f"{BASE}/api/attachments/{sent['id']}"
    check((await c.get(url, headers=h)).content == b"deep\n" and (await c.get(url)).status_code == 401,
          "delivered file downloads only when signed in")
    batch = [{"name": "한글.txt", "text": "hello"}, {"path": "sub/deep/file.txt"}, {"id": sent["id"]}]
    _, ev = await chat(token, script(call("file_send", {"files": batch}), "@say done"), cid)
    delivered = [e["file"] for e in ev if e["type"] == "assistant_attachment"]
    check([f["name"] for f in delivered] == ["한글.txt", "file.txt", "result.txt"]
          and delivered[-1] == sent and json.loads(outputs(ev)) == delivered,
          "one batch mixes text, project paths and resends in order")
    _, ev = await chat(token, script(call("file_send", {"files": [batch[2]]}), "@say done"), cid)
    check(json.loads(outputs(ev)) == [sent], "one attachment also returns an array")
    invalid = [*batch, {"files": []}, {"files": [batch[0]] * 11}, {"files": batch, "id": sent["id"]},
               {"files": [batch[0], {"path": "sub/deep/file.txt", "env": "other-env"}]}]
    _, ev = await chat(token, script(*(call("file_send", args) for args in invalid), "@say done"), cid)
    check([e["ok"] for e in ev if e["type"] == "tool_result"] == [False] * len(invalid)
          and not any(e["type"] == "assistant_attachment" for e in ev),
          "invalid or failed batches deliver nothing")
    details = {"display_name": "개발 PC", "description": "Run test builds"}
    saved = await c.put(f"{BASE}/api/envs/{ENV}", headers=h, json=details)
    check(saved.is_success and saved.json()["name"] == ENV, "editing details preserves the pairing ID")
    _, ev = await chat(token, script(call('env_list'), '@say {{last}}'), cid)
    out = answer(ev)
    check(ENV in out, 'default environment is listed')
    _, runtime = await chat(token, script(call('tool_search', {'namespace':'runtime'}),
        execute('dry_run', {'code':'return 31+11'}),execute('runtime_run', {'code':'return 400+23'}),
        '@say done'), cid, on_request=lambda _: {'type':'approve'})
    check('"fetch"' in outputs(runtime) and '"result":42' in outputs(runtime) and '"result":423' in outputs(runtime),
          'project exposes HTTPS, inline JavaScript preview and live execution')
    _, nested = await chat(token,script(execute('runtime_run',{'calls':['env_exec'],'code':"return await tools.call('env_exec',{cmd:'pwd'})"}),'@say done'),cid,on_request=lambda _: {'type':'approve'})
    check(any(e['type']=='tool_call' and e['name']=='env_exec' and e['arguments'].get('env')==ENV for e in nested) and '/workspace/' in outputs(nested),'code inherits project shell defaults')
    _, saved = await chat(token, script(execute('notes_write',{'title':'Team','content':'global-note-871','project_id':None}),'@say done'),cid,on_request=lambda _: {'type':'approve'})
    note=json.loads(outputs(saved))
    _, updated=await chat(token,script(execute('notes_write',{**note,'title':'Team','content':'global-note-872'}),'@say done'),cid,on_request=lambda _: {'type':'approve'})
    check(json.loads(outputs(updated))['revision']==2,'project updates global notes without moving them')
    _, found=await chat(token,script(execute('notes_search',{'query':'global-note-872'}),'@say {{last}}'))
    check(json.loads(answer(found))['results'][0]['project_id'] is None,'global note location preserved')
    check(all(v in out for v in details.values()), "the agent sees the display name and purpose")
    await c.put(f"{BASE}/api/envs/{ENV}", headers=h, json={"display_name": ENV, "description": ""})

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
    check((await c.get(archived_branch, headers=h)).status_code == 404,
          "project deletion also clears archived conversations")
    _, ev = await chat(token, script(call("env_exec", {"env": ENV, "cmd": f"test -f {root}/AGENTS.md && echo kept"}),
                                     "@say {{last}}"), on_request=lambda e: {"type": "approve"})
    check("kept" in answer(ev), "the folder's files are kept")


async def request_checks(c: httpx.AsyncClient, token: str, h: dict):
    """Approval, choice and credential requests in a live turn."""
    secret_value = "pw-never-in-chat-5513"
    async with Chat(token) as ch:
        await ch.open()
        command = call("env_exec", {"env": ENV, "cmd": "printf test > /workspace/approval"})
        ev = await ch.turn(script(command, "@say {{last}}"), lambda e: {"type": "deny"})
        reqs = [e for e in ev if e["type"] == "request"]
        check(reqs and reqs[0]["request"]["kind"] == "approval" and reqs[0]["request"]["tool"] == "env_exec",
              "ask policy shows an approval request")
        check(any(e["type"] == "request_updated" and e["state"]["state"] == "denied" for e in ev), "denial is recorded")
        check("denied" in outputs(ev), "a denied call does not run")
        ev = await ch.turn(script(command, "@say {{last}}"), lambda e: {"type": "approve"})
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
                                    "kind": "api_token"}),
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


async def deny_list_checks(c: httpx.AsyncClient, token: str, h: dict):
    # Change the shared policy only after project checks have finished listing environments.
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
    check(p['mode'] == 'smart' and p['rules'] == {}, 'setup saves selected Smart mode with no exceptions')

    async def save(mode, rules):
        current = (await c.get(url, headers=h)).json()
        r = await c.put(url, headers=h, json={**current, 'mode': mode, 'rules': rules})
        r.raise_for_status()

    def requests(ev):
        return [x['request'] for x in ev if x['type'] == 'request']

    write = script(call('env_write_file', {'env': ENV, 'path': '/workspace/permission-check', 'content': 'ok'}), '@say {{last}}')
    await save('ask', {})
    _, ev = await chat(token, write)
    check(len(requests(ev)) == 1 and not requests(ev)[0]['remember_chat'], 'Ask checks writes with no blanket approval')
    await save('auto', {})
    pod = BASE + '/api/pods/tally'
    grant = dict(revision=1,capsule_names=True)
    check((await c.put(pod+'/permissions',headers=h,json=grant)).status_code==204,'owner grants capsule names')
    check((await c.put(pod+'/permissions',headers=h,json=grant)).status_code==409,'old grant cannot be reused')
    async def render(revision):
        return (await c.post(pod+'/run',headers=h,json=dict(revision=revision,fields={}))).json()['html']
    check(await render(2)=='<p>1:on</p>','pod binding enabled')
    await save('auto', {'capsule_list':'deny'})
    check(await render(2)=='<p>1:off</p>','current deny overrides stored pod grant')
    check((await c.put(pod+'/permissions',headers=h,json=dict(revision=2,capsule_names=False))).status_code==204,'revocation remains available')
    await save('auto', {})
    check(await render(3)=='<p>1:off</p>','revocation persists')
    _, ev = await chat(token, write)
    check(not requests(ev) and 'denied' not in answer(ev), 'Auto runs workspace changes')
    live = script(call('runtime_run', {'write': ['auto.txt'], 'code': "await files.writeText('auto.txt', 'auto-ok'); return 42"}), '@say done')
    live_id, ev = await chat(token, live)
    check(not requests(ev) and '"result":42' in outputs(ev),
          f'Auto runs scripts with allowed file grants without prompting ({len(requests(ev))} requests, {outputs(ev)[:150]})')
    sent_id = next(e['file']['id'] for e in ev if e['type'] == 'assistant_attachment')
    _, ev = await chat(token, script(call('file_read', {'id': sent_id}), '@say done'), live_id)
    check(not requests(ev) and 'auto-ok' in outputs(ev),
          f'Auto reads shared files without prompting ({len(requests(ev))} requests, {outputs(ev)[:150]})')
    await save('auto', {'file_send': 'ask'})
    _, ev = await chat(token, live)
    check([r['tool'] for r in requests(ev)] == ['runtime_run'], 'explicit Ask on a grant overrides Auto')
    await save('auto', {'runtime_run': 'ask', 'file_send': 'deny'})
    _, ev = await chat(token, live)
    check(not requests(ev) and 'policy denies file_send' in outputs(ev), 'denied grant blocks execution before asking')
    (await c.delete(f'{BASE}/api/files/{sent_id}', headers=h)).raise_for_status()
    nested = script(execute('runtime_run', {'calls':['env_list'], 'code':"return (await tools.call('env_list')).length"}), '@say done')
    await save('auto', {'env_list':'ask'})
    _, ev = await chat(token, nested, on_request=lambda _: {'type':'deny'})
    check([r['tool'] for r in requests(ev)] == ['env_list'] and 'denied running env_list' in outputs(ev), 'code execution approval never replaces nested permission')
    await save('auto', {'env_list':'deny'})
    _, ev = await chat(token, nested)
    check(calls(ev)==['runtime_run'] and 'TOOL_NOT_FOUND' in outputs(ev), 'code cannot access a denied tool')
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
    check(len(system) == 5 and "browser-development" not in system, "five built-in skills")
    url = f"{BASE}/api/skills/{system['runtime']}"
    check((await c.delete(url, headers=h)).is_error, "system skill cannot be deleted")
    check((await c.put(url + "/enabled", headers=h, json={"enabled": False})).is_error,
          "system skill cannot be disabled")
    check((await c.post(f"{BASE}/api/skills", headers=h, json={"name": "runtime", "description": "x",
           "body": "x", "enabled": True, "files": []})).status_code == 400, "system name reserved")
    check((await c.get(f"{BASE}/api/files")).status_code == 401, "file timeline requires auth")
    cid, initial = await chat(token, script(call('file_send', {"files": [{'name':'sample.txt','text':'original'}]}), '@say done'), on_request=lambda e: {'type':'approve'})
    fid = next(e['file']['id'] for e in initial if e['type']=='assistant_attachment')
    file = f"{BASE}/api/attachments/{fid}"
    async def invoke(tool, args):
        _, events = await chat(token, script(call(tool, args), "@say done"), cid, on_request=lambda e: {"type": "approve"})
        return outputs(events)
    pods = f'{BASE}/api/pods'
    run_url = pods + '/tally/run'
    check((await c.get(pods)).status_code == 401, 'pod list requires authentication')
    code = ("export default async (fields,ctx)=>{let n=await ctx.storage.get('n')??0;"
            "if(fields.add)await ctx.storage.set('n',++n);return '<p>'+n+':'+(ctx.capsuleNames===null?'off':'on')+'</p>'}")
    source = dict(id='tally',title='Tally',revision=0,code=code)
    _, ev = await chat(token,script(execute('pod_save',source),'@say done'),cid,on_request=lambda _: {'type':'approve'})
    check([e['request']['tool'] for e in ev if e['type']=='request']==['pod_save'] and 'revision' in outputs(ev), 'approval creates pod')
    initial = dict(revision=1,fields={})
    check((await c.post(run_url,json=initial)).status_code==401,'pod requires auth')
    check((await c.post(run_url,headers=h,json=initial)).json()['html']=='<p>0:off</p>','no grants on create')
    submit = dict(revision=1,generation=0,fields={'add':'1'})
    check((await c.post(run_url,headers=h,json=submit)).json()['html']=='<p>1:off</p>','pod mutation')
    check((await c.post(run_url,headers=h,json=submit)).status_code==409,'stale pod submission')
    check((await c.post(run_url,headers=h,json=initial)).json()['html']=='<p>1:off</p>','persistent pod state')
    sql_code = ("export default async (f,{DB,storage,capsuleNames})=>{"
                "if(f.add){await DB.prepare('CREATE TABLE IF NOT EXISTS entries(title TEXT)').run();"
                "await DB.prepare('INSERT INTO entries VALUES (?)').bind(f.add).run();"
                "await storage.set('last',f.add);"
                "if(f.fail){try{await DB.prepare('SELECT * FROM missing_table').all()}catch{}}}"
                "const last=await storage.get('last');"
                "const n=last?(await DB.prepare('SELECT count(*) AS n FROM entries').first()).n:0;"
                "return '<p>'+n+':'+(last??'-')+':'+(capsuleNames===null?'off':'on')+'</p>'}")
    expense_code = (Path(__file__).resolve().parents[1]/'examples/pods/expenses.js').read_text(encoding='utf-8')
    steps = [dict(action='add',item='<Bus>',amount='1200'),dict(action='add',item='Lunch',amount='5000'),{}]
    expense_out = await invoke('pod_preview',dict(code=expense_code,steps=steps))
    check('6200' in expense_out and '&lt;Bus&gt;' in expense_out and '<Bus>' not in expense_out, 'example pod adds and escapes expenses')
    sql_url = pods + '/ledger/run'
    preview = dict(code=sql_code,steps=[{'add':"O'Neil"}, {}, {'add':'B'}])
    out = await invoke('pod_preview',preview)
    check(all(s in out for s in ['0:-:off',"1:O'Neil:off",'2:B:off']), 'pod preview simulates SQL, bindings, reopen and KV')
    check('revision' in await invoke('pod_save',dict(source,id='ledger',code=sql_code)), 'save SQL pod')
    async def ledger(data):
        return await c.post(sql_url,headers=h,json=data)
    check((await ledger(initial)).json()['html']=='<p>0:-:off</p>', 'preview state is discarded')
    insert = dict(submit,fields={'add':'A'})
    r1,r2 = await asyncio.gather(ledger(insert),ledger(insert))
    check(sorted([r1.status_code,r2.status_code])==[200,409], 'only one concurrent pod update commits')
    broken = dict(submit,generation=1,fields={'add':'B','fail':'yes'})
    check((await ledger(broken)).status_code==400, 'caught SQL error aborts submission')
    check((await ledger(initial)).json()==dict(revision=1,generation=1,html='<p>1:A:off</p>'), 'SQL and KV rolled back together')
    check((await ledger(dict(insert,generation=1))).json()['html']=='<p>2:A:off</p>', 'next generation commits')
    check('0:-:off' in await invoke('pod_preview',dict(code=sql_code)), 'preview cannot read saved DB')
    directory = Path(__file__).resolve().parents[1] / 'examples/pods/ledger'
    files = {f.relative_to(directory).as_posix(): f.read_text(encoding='utf8')
             for f in directory.rglob('*') if f.is_file()}
    # Keep mock chat prompts small and verify literal bytes, not rendered templates.
    assets = dict(html='<main>{{TOTAL}} 한글</main>\n', js='// app\r\n', css='body { color: blue }\n')
    files.update({f'public/app.{ext}': text for ext, text in assets.items()})
    files['public/theme.css'] = 'body{color:blue}'
    get = dict(method='GET', path='/api/expenses')
    post = dict(method='POST', path='/api/expenses',content_type='application/json',
                body=json.dumps(dict(item='Lunch',amount=8500)))
    out = await invoke('pod_preview',dict(files=files,requests=[get,post,get]))
    check('responses' in out and 'Lunch' in out and '8500' in out,'multi-file preview routes JSON')
    form = dict(action='add',item='Bus',amount='1200')
    out = await invoke('pod_preview',dict(files=files,steps=[form,{}]))
    check('views' in out and '1200' in out and 'Bus' in out and 'Lunch' not in out,'independent multi-file form preview')
    check('revision' in await invoke('pod_save',dict(id='book',revision=0,title='Book',files=files)), 'save multi-file project')
    check('lib/expenses.js' in await invoke('pod_read',dict(id='book')), 'read all project files')
    url=pods+'/book/http'
    def wrapped(request, generation=None, revision=1):
        return dict(request=request,revision=revision,generation=generation)
    async def dispatch(request, generation=None, revision=1):
        return await c.post(url,headers=h,json=wrapped(request,generation,revision))
    check((await c.post(url,json=wrapped(get))).status_code==401, 'pod handler requires owner session')
    check((await dispatch(dict(get,headers={'authorization':'ignored'}))).status_code==422,'no caller headers in virtual request')
    check((await dispatch(dict(get,path='https://example.invalid/'))).status_code==400,'reject nonlocal pod request')
    check((await dispatch(post)).status_code==400,'HTTP writes require generation')
    check((await dispatch(get)).json()['response']['body']=='{"total":0,"items":[]}', 'preview never seeds real SQL data')
    asset=await dispatch(dict(get,path='/theme.css?v=1'))
    check(asset.headers['content-type'].startswith('application/json') and asset.json()['response']['body']==files['public/theme.css'], 'static text never served as active content')
    check((await dispatch(dict(get,path='/server.js'))).json()['response']['status']==404,'server source is not a public asset')
    result=(await dispatch(post,0)).json()
    check(result['generation']==1 and json.loads(result['response']['body'])['total']==8500, 'authenticated HTTP write')
    check((await dispatch(post,0)).status_code==409, 'HTTP generation conflict')
    rendered=(await c.post(pods+'/book/run',headers=h,json=dict(submit,generation=1,fields=form))).json()
    check('9700' in rendered['html'] and 'Lunch' in rendered['html'], 'native form sees API data through template')
    check(json.loads((await dispatch(get)).json()['response']['body'])['total']==9700, 'API sees native form writes')
    bridge = pods+'/book/browser'
    permissions = pods+'/book/permissions'
    async def bundle(revision):
        return await c.get(bridge,headers=h,params={'revision':revision})
    async def browser_request(request, revision, generation=None):
        return await c.post(bridge,headers=h,json=wrapped(request,generation,revision))
    async def book_summary():
        return next(p for p in (await c.get(pods,headers=h)).json() if p['id']=='book')
    summary = await book_summary()
    check(summary['has_browser'] and not summary['browser'], 'browser available but default off')
    check((await c.get(bridge+'?revision=1')).status_code==401 and
          (await c.post(bridge,json=wrapped(get))).status_code==401, 'browser endpoints require owner')
    check((await bundle(1)).status_code==400 and (await browser_request(get,1)).status_code==400,
          'no browser access without explicit consent')
    consent = dict(revision=1,capsule_names=False,browser=True)
    check((await c.put(permissions,headers=h,json=dict(consent,capsule_names=True))).status_code==400,
          'browser incompatible with privileged bindings')
    check((await c.put(permissions,headers=h,json=consent)).status_code==204, 'grant browser access')
    check((await book_summary())['browser'] and (await bundle(1)).status_code==409, 'grant updates revision')
    page = await bundle(2)
    check(page.json()==dict(revision=2,generation=2,**assets) and page.headers.get('cache-control')=='no-store',
          'only exact browser files in uncached JSON')
    for path in ['/theme.css','//api/expenses','/api/../server.js','/api/%2e%2e/app.js','https://example.invalid/']:
        check((await browser_request(dict(get,path=path),2)).status_code==400, 'reject browser path '+path)
    check((await browser_request(dict(get,headers={'cookie':'ignored'}),2)).status_code==422,
          'browser cannot supply headers')
    check((await browser_request(get,1)).status_code==409, 'stale browser request')
    check(json.loads((await browser_request(get,2)).json()['response']['body'])['total']==9700,
          'browser reads shared Pod state')
    result = (await browser_request(post,2,2)).json()
    check(result['generation']==3 and json.loads(result['response']['body'])['total']==18200,
          'browser commits virtual POST')
    check((await browser_request(post,2,2)).status_code==409, 'stale browser write')
    files['server.js']=("export default {async fetch(r,env){if(r.method==='POST'){await env.storage.set('x',1);"
        "return new Response('failed',{status:400})}return Response.json({x:await env.storage.get('x')??0,"
        "q:new URL(r.url).searchParams.get('q'),auth:r.headers.get('authorization'),names:env.capsuleNames},{headers:{'set-cookie':'ignored'}})}}")
    check('revision' in await invoke('pod_save',dict(id='book',revision=2,title='Book',files=files)), 'atomic multi-file replacement')
    check(not (await book_summary())['browser'] and (await bundle(2)).status_code==409 and
          (await browser_request(get,3)).status_code==400, 'source replacement revokes browser grant')
    failed=(await dispatch(post,3,3)).json()
    check(failed['generation']==3 and failed['response']['status']==400,'non-success POST discarded')
    clean=await dispatch(dict(get,path='/?q=abc+def'),3,3)
    check(json.loads(clean.json()['response']['body'])=={'x':0,'q':'abc def','auth':None,'names':None} and 'set-cookie' not in clean.headers, 'no auth forwarding or response cookie propagation')
    check((await c.put(permissions,headers=h,json=dict(consent,revision=3))).status_code==204, 'reapprove edited Pod')
    guest = await browser_request(dict(get,path='/api/check?q=abc+def'),4)
    check(guest.json()['response']==clean.json()['response'] and 'set-cookie' not in guest.headers,
          'browser sees no credentials or capsule binding and cannot set cookies')
    check((await c.put(permissions,headers=h,json=dict(revision=4,capsule_names=False))).status_code==204 and
          (await browser_request(get,4)).status_code==409 and (await bundle(5)).status_code==400,
          'omitted browser grant revokes access')
    setting = pods + '/tally/permissions'
    grant = dict(revision=1,capsule_names=True)
    check((await c.put(setting,json=grant)).status_code==401,'permission change requires auth')
    check((await c.put(setting,headers=h,json=dict(grant,network=True))).status_code==422,'unknown grant fails closed')
    program = "const a=await tools.call('env_list');return a.map(x=>x.name).join(',')"
    fixture = {'code':program, 'calls':['env_list'], 'tool_results':{'env_list':[[{'name':'mock-host'}]]}}
    _, ev = await chat(token,script(execute('dry_run',fixture),'@say done'),cid)
    check(calls(ev)==['dry_run'] and 'mock-host' in outputs(ev), 'code tests use only mock tool queues')
    check('Missing tool fixture' in await invoke('dry_run',{'code':program}), 'missing fixture fails closed')
    check('undeclared tool' in await invoke('runtime_run',{'code':program}), 'code requires exact target grants')
    check('not callable' in await invoke('runtime_run',{'calls':['tool_execute'],'code':'return 1'}),'code cannot nest tool wrappers')
    check('call limit' in await invoke('runtime_run',{'code':"for(let i=0;i<33;i++) await tools.search({})"}), 'code search shares a bounded budget')
    check('notes_search' in await invoke('runtime_run',{'code':"return (await tools.search({names:['notes_search']})).matches[0].name"}), 'code searches current catalog')
    _, ev = await chat(token,script(execute('runtime_run',{'calls':['env_list'],'code':program}),'@say {{last}}'),cid,on_request=lambda _: {'type':'approve'})
    check(calls(ev)==['runtime_run','env_list'] and ENV in answer(ev) and outputs(ev).startswith('OK | '), 'only aggregate reaches provider; nested activity is visible')
    check('revision' in await invoke('capsule_create', {'capsule':'count'}), 'create capsule')
    async def write(path, content):
        check('revision' in await invoke('capsule_write',dict(capsule='count',path=path,content=content)),path)
    await write('lib.js', 'export const inc = x => x + 1;')
    await write('tools/count.js', "import {inc} from '../lib.js'; export default async function(_, {storage,files}) {"
        "const n=inc(await storage.get('n')??0); await storage.set('n',n); "
        "await files.writeText('sample.txt', (await files.readText('"+fid+"'))+n);return n;} "
        "export async function current(_, {storage}) {return storage.get('n')}")
    await write('relay.js', "export default async (_,ctx)=> (await ctx.tools.call('env_list')).map(e=>e.name); export async function loop(_,ctx){return ctx.tools.call('capsule__count__loop')}")
    await write('tests.js', "test('count',()=>assert(result===1))")
    base=dict(entry='./tools/count.js',description='count',inputSchema={'type':'object'})
    await write('capsule.json',json.dumps(dict(tools={'inc':dict(base,read=[fid],write=['sample.txt'],tests='tests.js'),
        'current':{**base,'export':'current'}, 'denied':base,
        'relay':dict(base,entry='relay.js',calls=['env_list']),
        'loop':{**base,'entry':'relay.js','export':'loop','calls':['capsule__count__loop']}})))
    check('"ok":true' in await invoke('capsule_validate',{'capsule':'count'}),'validate modules')
    dry = await invoke('dry_run', {'capsule':'count','tool':'inc','inputs':{fid:'mock'}})
    check('"ok":true' in dry and 'mock1' in dry, f"preview output and tests: {dry[:350]}")
    check((await c.get(file, headers=h)).text == "original", "dry run cannot commit files")
    check('"result":1' in await invoke('capsule__count__inc', {}), 'dry run cannot commit capsule state')
    check('"result":2' in await invoke('runtime_run', {'capsule':'count','tool':'inc'}), 'live capsule persists its state')
    check('"result":2' in await invoke('capsule__count__current', {}), 'tools share state')
    check(ENV in await invoke('runtime_run', {'calls':['capsule__count__relay'],'code':"return (await tools.call('capsule__count__relay')).result"}), 'inline code calls capsule with independent nested grants')
    check('recursive capsule' in await invoke('capsule__count__loop',{}), 'capsule recursion stops in parent')
    check('cannot change installed grants' in await invoke('runtime_run',{'capsule':'count','tool':'relay','calls':['file_send']}), 'cannot inject grants into saved capsule')
    check('Missing file grant' in await invoke('capsule__count__denied', {}), 'tools do not share grants')
    history = (await c.get(f'{BASE}/api/files',headers=h)).json()['transfers']
    ids = [x['file']['id'] for x in history if x['conversation']==cid]
    check({(await c.get(f'{BASE}/api/attachments/{i}',headers=h)).text for i in ids} == {'original','original1','original2'}, 'outputs are distinct snapshots')
    check("unapproved output" in await invoke("runtime_run", {"code":"await files.writeText('sample.txt','bad')"}),
          "host rejects writes without a grant")
    check("Missing GET" in await invoke("dry_run", {"code":"await fetch('https://example.org/')"}),
          "dry run never falls back to live fetch")
    check('"result":111' in await invoke("runtime_run", {"read":[fid], "code":"return (await files.read('"+fid+"'))[0]"}), "live binary range read")
    check("outside approved" in await invoke("runtime_run", {"fetch":[{"url":"https://example.org/v1/"}], "code":"await fetch('https://example.org/private')"}), "reject out-of-scope URL before network")
    def deny_send(event):
        return {"type":"approve" if event["request"]["tool"]=="runtime_run" else "deny"}
    for method, reads in [("POST", []), ("GET", [fid])]:
        req={"read":reads,"fetch":[{"url":"https://example.org/v1/"}],"code":f"await fetch('https://example.org/v1/query',{{method:'{method}'}})"}
        _,events=await chat(token,script(call("runtime_run",req),"@say done"),cid,on_request=deny_send)
        check([e["request"]["tool"] for e in events if e["type"]=="request"]==["runtime_run","fetch"] and "not approved" in outputs(events),"separate approval before "+method)
    capsule_url=f"{BASE}/api/capsules/count"
    info=(await c.get(capsule_url,headers=h)).json()
    check(info["stored_keys"]==1 and "storage" not in info and "tests.js" in info["files"],"capsule inspection excludes state")
    check((await c.post(capsule_url+"/reset",headers=h)).is_success and (await c.get(capsule_url,headers=h)).json()["stored_keys"]==0,"reset capsule data")
    check((await c.delete(capsule_url,headers=h)).is_success and "count" not in (await c.get(BASE+"/api/capsules",headers=h)).json(),"uninstall capsule")
    payload=bytes(range(256))*35000
    draft = (await c.post(f'{BASE}/api/attachments?name=binary.bin',headers=h,content=payload)).raise_for_status().json()
    file=f"{BASE}/api/attachments/{draft['id']}"
    check((await c.get(file,headers=h)).content==payload,'binary file round trip')
    await c.delete(file, headers=h)


async def skill_checks(c: httpx.AsyncClient, token: str, h: dict):
    marker = "SKILL-MARKER-4417"
    body = {"name": "e2e-greeting", "description": "Use when the user asks for the e2e greeting.",
            "body": "Read references/examples/greet.md.",
            "files": [{"path": "references/examples/greet.md", "content": marker}]}
    r = await c.post(f"{BASE}/api/skills", headers=h, json=body)
    check(r.status_code == 200, f"skill created ({r.status_code} {r.text[:120]})")
    sid = r.json()["id"]
    check((await c.post(f"{BASE}/api/skills", headers=h, json=body)).status_code == 400, "duplicate names are rejected")
    for bad in ({**body, "name": "Bad Name"}, {**body, "name": "x2", "files": [{"path": "../evil", "content": ""}]}):
        check((await c.post(f"{BASE}/api/skills", headers=h, json=bad)).status_code == 400,
              f"invalid skill rejected ({bad['name']})")
    listed = (await c.get(f"{BASE}/api/skills", headers=h)).json()
    check(any(s["name"] == "e2e-greeting" and s["files"] == ["references/examples/greet.md"] for s in listed), "skill listed with files")
    z = await c.get(f"{BASE}/api/skills/{sid}/export", headers=h)
    names = zipfile.ZipFile(io.BytesIO(z.content)).namelist()
    check(z.status_code == 200 and "e2e-greeting/SKILL.md" in names, f"export is a skill zip ({names})")
    await c.delete(f"{BASE}/api/skills/{sid}", headers=h)
    r = await c.post(f"{BASE}/api/skills/import", headers={**h, "content-type": "application/zip"}, content=z.content)
    check(r.status_code == 200 and r.json()["files"][0]["path"] == "references/examples/greet.md", "import restores the skill")

    _, ev = await chat(token, "@say {{system}}")
    check("e2e-greeting" in answer(ev), "the system prompt lists the skill")
    _, ev = await chat(token, script(
        call("skill_read", {"name": "e2e-greeting"}),
        call("skill_read", {"name": "e2e-greeting", "file": "references/examples/greet.md"}),
        "@say {{out:0}}\n{{last}}"), on_request=lambda e: {"type": "approve"})
    check("references/examples/greet.md" in answer(ev), "skill_read returns the instructions and files")
    check(marker in answer(ev), "nested references load on demand")

    check((await c.get(f"{BASE}/api/settings/skills", headers=h)).json()["access"] == "read_write",
          "skill writing is available by default")
    await c.put(f"{BASE}/api/settings/skills", headers=h, json={"access": "read"})
    _, ev = await chat(token, discover(namespace='skills'))
    check("skill_write" not in answer(ev), "read-only: no skill_write tool")
    await c.put(f"{BASE}/api/settings/skills", headers=h, json={"access": "read_write"})
    _, ev = await chat(token, script(
        call("skill_write", {"name": "e2e-made", "description": "e2e test", "body": "hello"}), "@say {{system}}"))
    check("e2e-made: e2e test" in answer(ev), "new skill appears during the same turn")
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
    cid, ev = await chat(token, "@say {{tools}}")
    exposed = answer(ev).split(',')
    check({'tool_search','tool_execute','skill_read','ask_user','env_exec'} <= set(exposed)
          and not any(n.startswith(('mcp__','capsule_', 'notes_', 'browser_')) for n in exposed), 'only core tools offered directly')
    _, ev = await chat(token, discover(namespace='mcp.open', detail='summary'), cid)
    check("mcp__open__late" not in answer(ev), "new tool not advertised before registration")
    (await c.post(f"{MCP_LOCAL}/debug/enable-tool")).raise_for_status()
    _, ev = await chat(token, discover(namespace='mcp.open', detail='summary'), cid)
    check("mcp__open__late" in answer(ev), "same chat discovers remote tool without manual refresh")
    _, ev = await chat(token, script(execute('mcp__open__add', {'a':4}),
        execute('mcp__open__add', {'a':4,'b':8}), '@say {{last}}'), on_request=lambda _: {'type':'approve'})
    check('INVALID_ARGUMENTS' in outputs(ev) and '12' in answer(ev) and calls(ev)[-1]=='mcp__open__add',
          'unsearched call recovers from bad schema and emits actual tool')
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
        check("/oauth/callback?" in cb, f"redirects back to Unum ({cb[:80]})")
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
    _, ev = await chat(token, discover(namespace='mcp'))
    check("mcp_add" in answer(ev), "service management is available by default")
    await c.put(f"{BASE}/api/settings/mcp", headers=h, json={"access": "use"})
    _, ev = await chat(token, discover(namespace='mcp'))
    check("mcp_add" not in answer(ev), "explicit use-only access hides service management")
    await c.put(f"{BASE}/api/settings/mcp", headers=h, json={"access": "manage"})

    def connect(e):
        if e["request"]["kind"] == "mcp_connect":
            sid = e["request"]["server"]
            httpx.put(f"{BASE}/api/mcp/{sid}/token", headers=h, json={"token": "test-token-123"})
            return {"type": "connected"}
        return {"type": "dismiss"}

    _, ev = await chat(token, script(
        call("mcp_add", {"title": "Tok2", "url": f"{MCP_URL}/token/mcp", "auth": "token"}),
        "@say {{last}}"), on_request=connect)
    check(any(e["type"] == "request" and e["request"]["kind"] == "mcp_connect" for e in ev),
          "mcp_add shows a connect card")
    _, ev = await chat(token, script(call("mcp__tok2__whoami"), "@say {{last}}"))
    check("auth=" in answer(ev), f"the added server's tools are offered next turn ({answer(ev)[:60]!r})")
    await c.put(f"{BASE}/api/settings/mcp", headers=h, json={"access": "use"})


async def browser_checks(c: httpx.AsyncClient, token: str, h: dict):
    """The agent signs in step by step from what the page shows. The server
    only fills vault values and takes a sealed code for the field the agent
    picked; choosing how to verify is the agent's, through ask_user."""
    import pyotp
    from nacl.public import PublicKey, SealedBox
    codes = []
    password, seed = "s3cret-Pa55", "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"
    origin = SITE
    seen = []

    def sign_in(e):
        r = e["request"]
        seen.append(r)
        if r["kind"] == "credential":
            check(r["origin"] == origin and "purpose" not in r, f"the card names only the page's origin ({r['origin']})")
            check([f["name"] for f in r["fields"]] == ["username", "password"], "no seed requested")
            return {"type": "credential", "fields": {"username": "ada", "password": password}}
        if r["kind"] == "verification":
            check(set(r) == {"kind", "origin", "public_key"} and r["origin"] == origin,
                  "the code card carries only the origin and a key")
            codes.append(pyotp.TOTP(seed).now())
            box = SealedBox(PublicKey(bytes(r["public_key"])))
            return {"type": "verification", "sealed_code": list(box.encrypt(codes[-1].encode()))}
        if r["kind"] == "choice":
            return {"type": "choose", "option": 0}
        return {"type": "dismiss"}

    # /login: [1] "Email or username" [2] Next; then [1] Password [2] Sign in;
    # then [1] "Enter the 6 digits" (no hint at all) [2] Continue.
    credentials = [call("browser_fill_secret", {"field":"username", "ref":1, "name":"Test site"}),
                   call("browser_click", {"ref":2}),
                   call("browser_fill_secret", {"field":"password", "ref":1}), call("browser_click", {"ref":2})]
    verify = [call("browser_enter_code", {"refs":[1]}), call("browser_click", {"ref":2})]
    cid, ev = await chat(token, script(
        call("browser_open", {"url": f"{SITE}/account"}), *credentials, *verify,
        call("browser_screenshot"), "@say {{out:6}}"), on_request=sign_in)
    check("Signed in as ••••" in answer(ev), "signed in with masked username")
    check([r["kind"] for r in seen] == ["credential", "verification"], f"only the forms the agent asked for ({[r['kind'] for r in seen]})")
    check(any(e["type"] == "image" for e in ev), "the screenshot is shown in the chat")
    check(len(codes) == 1 and password not in json.dumps(ev) and codes[0] not in json.dumps(ev), "no password or code in any chat event")

    _, ev = await chat(token, script(call("browser_open", {"url": f"{SITE}/echo"}),
                                     call("browser_type", {"ref": 2, "text": "x"}), "@say {{last}}"), on_request=lambda e: {"type": "approve"})
    check(not any(e['type'] == 'request' and e['request'].get('tool') == 'browser_type' for e in ev),
          'Smart does not prompt for browser typing')
    check("password or code field" in answer(ev), "typing into a password field is refused")

    before = httpx.get(f"{SITE_LOCAL}/stats").json()["logins"]
    _, ev = await chat(token, script(call("browser_open", {"url": f"{SITE}/account"}), "@say {{last}}"))
    check("Signed in as ada" in answer(ev) and not any(e["type"] == "request" for e in ev),
          "a new conversation's browser is already signed in")
    check(httpx.get(f"{SITE_LOCAL}/stats").json()["logins"] == before, "no new sign-in was needed")
    async with Chat(token) as ch:
        opened = json.dumps(await ch.open(cid))
        check(password not in opened and all(code not in opened for code in codes), "no secret in the stored transcript")

    # A passkey page, then ways to verify that match no keyword: the server
    # asks nothing on its own; the agent reads, asks and clicks.
    seen.clear()
    question = {"question": "How do you want to verify?", "options": ["Acme Guard 앱", "Approve on your Watch"]}
    _, ev = await chat(token, script(
        call("browser_open", {"url": f"{SITE}/choose"}),
        *credentials, call("browser_click", {"ref": 1}), call("ask_user", question),
        call("browser_click", {"ref": 1}), *verify,
        "@say {{out:4}} || {{out:5}} || {{out:9}}"), on_request=sign_in)
    passkey, methods, done = answer(ev).split(" || ")
    check("Try another way" in passkey, "the passkey page reaches the agent as it is")
    listed = methods.split("\nText:")[0]
    check("Acme Guard 앱" in listed and "Approve on your Watch" in listed and "Carrier pigeon" not in listed,
          "every available way to verify reaches the agent as an element, whatever its name")
    check([r["kind"] for r in seen] == ["choice", "verification"] and seen[0]["options"] == question["options"],
          f"only the agent's question and the code card ({[r['kind'] for r in seen]})")
    check("Signed in as ••••" in done, "signed in through the method the user chose")
    kinds = sorted(s["kind"] for s in (await c.get(f"{BASE}/api/vault/secrets", headers=h)).json())
    check("login" in kinds and "browser_state" in kinds, f"the vault holds the sign-in and the saved state ({kinds})")

    _, events = await chat(token, script(call('browser_request_help'), '@say continued'))
    check(answer(events) == 'continued' and 'error:' in outputs(events), 'technical handoff failure does not cancel the turn')
    help_script = script(call("browser_open", {"url": f"{SITE}/help"}),
                         call("browser_request_help", {}),
                         "@say {{last}}")
    cid, events = await chat(token, help_script)
    pending = next(e for e in events if e["type"] == "request" and e["request"]["kind"] == "browser_help")
    check(pending["request"]["origin"] == SITE and "reason" not in pending["request"] and events[-1].get("stopped") is True,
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
    _, ev = await chat(token, discover(namespace='devices'))
    check("device_location" not in answer(ev), "no device tool while no device is online")
    probe = '@say {{schemas}} {{system}}'
    _, ev = await chat(token, probe)
    stable = answer(ev)
    check('Server time:' not in stable and 'time_now' in stable, 'clock is not injected')
    _, ev = await chat(token, script(call('time_now', {'timezone':'Asia/Seoul'}), '@say {{last}}'))
    check(json.loads(answer(ev))['local'].endswith('+09:00'), 'explicit time zone lookup')
    async with websockets.connect(url) as desktop:
        await desktop.send(json.dumps(dict(type='hello', platform='linux', app_version='1.2.3',
                                           tools=[], update_state='idle')))
        await desktop.send(json.dumps(dict(type='ping')))
        assert json.loads(await asyncio.wait_for(desktop.recv(), 3))['type'] == 'pong'
        device, = (await c.get(f"{BASE}/api/devices", headers=h)).json()
        endpoint = f"{BASE}/api/devices/{device['id']}/update"
        check(device['app_version'] == '1.2.3' and device['update_state'] == 'idle' and
              (await c.post(endpoint)).status_code == 401, 'remote update requires login')
        check((await c.post(endpoint, headers=h)).json() == {'ok': True} and
              json.loads(await asyncio.wait_for(desktop.recv(), 3)) == {'type': 'request_update'},
              'another session can queue a desktop update without shell access or tools')
        await desktop.send(json.dumps(dict(type='update_host', environment='test-pc')))
        await desktop.send(json.dumps(dict(type='update_state', update_state='waiting')))
        await desktop.send(json.dumps(dict(type='ping')))
        assert json.loads(await asyncio.wait_for(desktop.recv(), 3))['type'] == 'pong'
        state, = (await c.get(f"{BASE}/api/devices", headers=h)).json()
        check(state['update_state'] == 'waiting' and state['update_host'] == 'test-pc',
              'desktop update progress is visible across sessions')
    async with websockets.connect(url) as dev:
        await dev.send(json.dumps({"type": "hello", "platform": "android", "app_version": "e2e", "tools": [loc]}))
        await dev.send(json.dumps({'type': 'ping'}))
        check(json.loads(await asyncio.wait_for(dev.recv(), 3))['type'] == 'pong', 'device heartbeat')
        online = (await c.get(f"{BASE}/api/devices", headers=h)).json()
        check([(d["name"], d["tools"]) for d in online] == [("Test Phone", ["location"])],
              f"device listed ({[(d['name'], d['tools']) for d in online]})")

        check((await c.post(endpoint, headers=h)).status_code == 409 and
              (await c.post(f"{BASE}/api/devices/{online[0]['id']}/update", headers=h)).status_code == 409,
              'offline and unsupported update targets are rejected')

        async def serve():
            msg = json.loads(await dev.recv())
            check(msg["type"] == "call" and msg["tool"] == "location" and msg["arguments"] == {"accuracy": "high"},
                  f"the device gets the call without the device argument ({msg})")
            await dev.send(json.dumps({"type": "result", "id": msg["id"], "ok": True,
                                       "output": '{"lat": 37.5665, "lon": 126.978}'}))

        server = asyncio.create_task(serve())
        _, ev = await chat(token, script(call("time_now"), probe))
        check(answer(ev) == stable and 'Test Phone' not in stable, 'device connection and clock lookup preserve system prompt and tool schemas')
        _, ev = await chat(token, script(call('device_list'), '@say {{last}}'))
        check(json.loads(answer(ev)) == [{'name':'Test Phone','platform':'android','tools':['device_location']}],
              'device_list exposes current allowed capabilities')
        _, ev = await chat(token, script(
            call("device_location", {"device": "Test Phone", "accuracy": "high"}), "@say {{last}}"))
        await server
        check("37.5665" in answer(ev) and not any(e["type"] == "request" for e in ev),
              f"the agent got the location ({answer(ev)[:80]!r})")

        # The user turns it off on the device.
        await dev.send(json.dumps({"type": "tools", "tools": []}))
        await asyncio.sleep(0.2)
        _, ev = await chat(token, discover(namespace='devices'))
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
    _, ev = await chat(token, discover(namespace='devices'))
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
    async def node_state():
        envs = (await c.get(f"{BASE}/api/envs", headers=h)).json()
        return next((e["state"] for e in envs if e["name"] == "e2e-pc"), None)

    check(await node_state() == "disconnected", "a paired node is disconnected before its first connection")
    root = tempfile.mkdtemp(prefix="unum-e2e-")
    pathlib.Path(root, "note.txt").write_text("node-marker-77\n")
    config = pathlib.Path(root, 'mcp.json')
    config.write_text(json.dumps({'mcpServers': {'fixture': {'command': 'python3', 'args': ['-c', '''
import json, sys
for line in sys.stdin:
    m = json.loads(line)
    if 'id' not in m: continue
    if m['method'] == 'initialize':
        result = dict(protocolVersion='2025-11-25', capabilities={'tools':{}}, serverInfo=dict(name='pc',version='1'))
    elif m['method'] == 'tools/list':
        result = dict(tools=[dict(name='echo', inputSchema=dict(type='object'))])
    else:
        result = dict(content=[dict(type='text', text='pc-result:' + m['params']['arguments']['text'])])
    print(json.dumps(dict(jsonrpc='2.0', id=m['id'], result=result)), flush=True)
''']}}}))
    proc = subprocess.Popen([str(envd), '--mcp-config', str(config), "--hub-url", BASE.replace("http", "ws", 1), "--name", "e2e-pc",
                             "--token", pairing],
                            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    try:
        state = None
        for _ in range(40):
            state = await node_state()
            if state == "connected":
                break
            await asyncio.sleep(0.25)
        check(state == "connected", f"envd connects through the server address ({state})")
        _, ev = await chat(token, script(call("env_read_file", {"env": "e2e-pc", "path": f"{root}/note.txt"}),
                                         call("env_exec", {"env": "e2e-pc", "cmd": "echo hi"}),
                                         "@say {{out:0}} | {{out:1}}"), on_request=lambda e: {"type": "approve"})
        check("node-marker-77" in answer(ev), "the agent reads a file on the computer")
        check("hi" in answer(ev).split("|")[1], "locally started envd accepts shell commands")
        project = (await c.post(f'{BASE}/api/projects', headers=h,
                                json={'name':'Cross MCP','env':ENV,'path':'/workspace'})).raise_for_status().json()
        tool = 'envmcp__e2e-pc__fixture__echo'
        msg = script(execute(tool, {'text':'roundtrip'}), '@say {{last}}')
        try:
            approve=lambda _: {'type':'approve'}
            cid, cross=await chat(token,script(call('env_list'),call('env_exec',{'env':'e2e-pc','cmd':'printf cross-host-941'}),
                call('env_read_file',{'env':'e2e-pc','path':root+'/note.txt'}),
                call('file_send',{"files": [{'env':'e2e-pc','path':root+'/note.txt','name':'cross.txt'}]}),'@say done'),project=project['id'],on_request=approve)
            results=[e['output'] for e in cross if e['type']=='tool_result']
            check({ENV,'e2e-pc'} <= {x['name'] for x in json.loads(results[0])} and 'cross-host-941' in results[1] and 'node-marker-77' in results[2], 'project lists and uses other hosts for shell and reads')
            check(all('mcp_tools' not in row for row in json.loads(results[0])),
                  'direct env_list omits local MCP inventories by default')
            _, full = await chat(token, script(call('env_list', {'include_mcp_tools': True}), '@say {{last}}'),
                                 on_request=approve)
            pc = next(row for row in json.loads(answer(full)) if row['name'] == 'e2e-pc')
            check(pc['mcp_tools']['fixture'] == ['echo'], 'direct env_list can include MCP tools')
            program = ("const pc = async args => (await tools.call('env_list', args)).find(e => e.name === 'e2e-pc');"
                       "const full = await pc({}), brief = await pc({include_mcp_tools:false});"
                       "return full.mcp_tools.fixture[0] === 'echo' && !('mcp_tools' in brief) ? 'legacy-ok' : 'failed';")
            _, nested = await chat(token, script(execute('runtime_run', {'calls':['env_list'], 'code':program}),
                                                 '@say {{last}}'), on_request=approve)
            check('legacy-ok' in answer(nested), 'code retains full env_list by default and can opt out')
            check(any(e['type']=='request' and e['request'].get('tool')=='env_exec' and e['request']['arguments']['env']=='e2e-pc' for e in cross), 'approval identifies the actual host')
            file_id=next(e['file']['id'] for e in cross if e['type']=='assistant_attachment')
            await chat(token,script(execute('file_copy',{'env':'e2e-pc','id':file_id,'path':root+'/copied.txt'}),'@say done'),cid,on_request=approve)
            check(pathlib.Path(root,'copied.txt').read_text()=='node-marker-77\n','project sends and copies files across hosts')
            for pid in (None, project['id']):
                _, ev = await chat(token, discover(names=[tool]), project=pid)
                check(tool in answer(ev), 'local MCP discoverable across project boundaries')
                _, ev = await chat(token, msg, project=pid, on_request=lambda _: {'type':'deny'})
                check('denied' in answer(ev) and 'pc-result' not in answer(ev), 'local MCP denial enforced')
                _, ev = await chat(token, msg, project=pid, on_request=lambda _: {'type':'approve'})
                check('pc-result:roundtrip' in answer(ev), 'approved tool runs on the advertising PC')
        finally:
            await c.delete(f"{BASE}/api/projects/{project['id']}", headers=h)
        origin = {"parent_env": "e2e-pc", "distribution": "Ubuntu", "version": 2}
        guest = {"name": "e2e-pc-wsl-ubuntu", "provider": "node", "wsl": origin}
        r = await c.post(f"{BASE}/api/envs", headers=h, json=guest)
        check(r.status_code == 200 and r.json()["env"]["wsl"] == origin, "WSL is paired independently")
        _, ev = await chat(token, script(call("env_list"), "@say {{last}}"), on_request=lambda e: {"type": "approve"})
        listed = next(e for e in json.loads(answer(ev)) if e["name"] == guest["name"])
        check(listed["wsl"] == origin and listed["display_name"] == "e2e-pc · WSL: Ubuntu",
              "agent can identify the parent PC without starting WSL")
        await c.delete(f"{BASE}/api/envs/{guest['name']}", headers=h)
    finally:
        proc.terminate()
        proc.wait(5)
        for _ in range(40):
            if await node_state() == "disconnected":
                break
            await asyncio.sleep(0.05)
        check(await node_state() == "disconnected", "a stopped node is disconnected")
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

    base = f"{BASE}/api/conversations"
    archive = f"{base}/{cid}/archive"
    async with Chat(token) as observer:
        await observer.open(cid)
        check((await c.post(archive, headers=h)).status_code == 204, "archive an idle conversation")
        check(json.loads(await asyncio.wait_for(observer.ws.recv(), 5)) == {"type": "conversations_changed"},
              "a second client observes a conversation list change")
        await observer.ws.send(json.dumps({"type": "user_message", "text": "@say stale"}))
        check((await observer.recv(5))["type"] == "error", "an already open socket cannot edit the archive")
        check((await observer.open(cid))["type"] == "error", "archived chats cannot be opened for editing")
        await observer.ws.send(json.dumps({"type": "user_message", "text": "@say stale"}))
        check((await observer.recv(5))["type"] == "error", "a failed open cannot create a new chat")
    check(all(x["id"] != cid for x in (await c.get(base, headers=h)).json()), "archive hides the chat")
    listing = (await c.get(f"{base}/archived", headers=h)).raise_for_status().json()
    entry = next(x for x in listing["conversations"] if x["conversation"]["id"] == cid)
    check(abs(entry["archived_at"] - time.time()) < 60, "archive timestamp uses Unix seconds")
    check((await c.get(archive, headers=h)).json() == opened["items"], "archive is a read-only transcript")
    retention = {"days": listing["days"], "max_deletions": 0}
    check((await c.put(f"{base}/retention", headers=h, json=retention)).status_code == 204,
          "save retention without deleting chats")
    check((await c.post(f"{base}/{cid}/restore", headers=h)).status_code == 204, "restore archived chat")
    check((await c.get(archive, headers=h)).status_code == 404, "restored chat leaves the archive")
    async with Chat(token) as ch:
        check((await ch.open(cid))["items"] == opened["items"], "restore preserves transcript and identity")

    branch_url = f"{BASE}/api/conversations/{cid}/branch"
    branch = (await c.post(branch_url, headers=h, json={"turn": 0, "regenerate": False})).raise_for_status().json()["id"]
    async with Chat(token) as ch:
        check(branch != cid and (await ch.open(branch))["items"] == opened["items"][:2], "only fork creates a new chat")
        check((await ch.open(cid))["items"] == opened["items"], "fork leaves the original unchanged")
        response = await c.post(f"{base}/{cid}/regenerate", headers=h, json={"turn": 0, "regenerate": True})
        check(response.raise_for_status().json()["id"] == cid, "regeneration keeps the same chat")
        reset = await ch.recv(5)
        check(reset["type"] == "opened" and reset["running"] and reset["items"] == opened["items"][:1],
              "open viewer replaces the answer before streaming")
        while (await ch.recv(timeout=5))["type"] != "turn_done":
            pass
        check((await ch.open(cid))["items"] == opened["items"][:2], "retry replaces the answer and later turns")
        # Other suites are creating unrelated chats concurrently.
        related = {x["id"] for x in (await c.get(base, headers=h)).json() if x["title"].endswith("Count to 30")}
        check(related == {cid, branch}, "retry does not add a conversation")
    (await c.post(f"{base}/{branch}/archive", headers=h)).raise_for_status()
    (await c.delete(f"{base}/{branch}", headers=h)).raise_for_status()
    check((await c.post(f"{base}/{branch}/restore", headers=h)).status_code == 404,
          "deleting an archived branch is permanent")
    check((await c.post(branch_url, headers=h, json={"turn": 99, "regenerate": False})).is_error,
          "invalid branch point rejected")

    async with Chat(token) as ch:
        await ch.open()
        await ch.ws.send(json.dumps({"type": "user_message", "text": '@progress capsule_list {} @say done'}))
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
    check(generating["tool"] == "capsule_list" and "arguments" not in generating, "only the tool name is previewed")
    async with Chat(token) as ch:
        replay = await ch.open(created(events))
        check(replay["activity"] is None and "PRIVATE_TRACE" not in json.dumps([events, replay]),
              "idle on reopen; private reasoning never reaches the client")
        check([i["text"] for i in replay["items"] if i["type"] == "summary"] == ["Check the workspace first."],
              "public summary deltas replay as one summary")

    mixed, events = await chat(token, "@interleave test")
    async with Chat(token) as ch:
        replay = await ch.open(mixed)
        check([(i['type'], i['text']) for i in replay['items'][1:]] == [
            ('assistant', 'First'), ('summary', 'Public'), ('assistant', 'Second')],
            "public summary between answer fragments survives replay")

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

    # Resume from the tool boundary in the same conversation, not a regeneration.
    async with Chat(token) as retry:
        await retry.open()
        failed = await retry.turn(script(call('file_list'), '@fail 400 recover-on-resume'))
        check(calls(failed) == ['file_list'] and any(e['type']=='error' for e in failed), 'failure after a saved result')
        resume = json.dumps({'type':'execute_command', 'command':{'name':'resume'}})
        await retry.ws.send(resume)
        events = []
        while (event := await retry.recv(8))['type'] != 'turn_done':
            events.append(event)
        check(not calls(events) and answer(events) == 'resumed []', 'resume reuses a saved result without replay')
        await retry.ws.send(resume)
        check((await retry.recv(8))['type']=='error', 'cannot resume a completed turn')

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
    async def configure(enabled):
        return (await c.patch(url, headers=h, json={'subagents': {'enabled': enabled}})).raise_for_status().json()
    def delegate(*tasks):
        return call('subagent_run', {'tasks': [
            {'title': f'job-{i}', 'task': task} for i, task in enumerate(tasks)]})
    def approve(_):
        return {'type': 'approve'}
    try:
        check(saved['subagents'] == {'enabled': True}, 'inherited subagents enabled by default')
        _, ev = await chat(token, "@say {{system}}")
        prompt = answer(ev)
        check("Available catalog namespaces" in prompt and "Enabled skills" in prompt
              and "Never request secrets" in prompt, "capabilities and safety boundaries remain visible")
        check(not any(rule in prompt for rule in (
            "subagent_run", "prefer code mode", "skip discovery", "Prefer a dedicated tool",
            "Read matching SKILL.md", "Save durable", "Sign in step by step", "call ask_user",
        )), "base prompt does not prescribe tool selection or workflows")
        instructions = BASE + '/api/settings/instructions'
        await c.put(instructions, headers=h, json={'enabled': True, 'content': 'TEST-INSTRUCTION-842'})
        task = delegate('@say CHECK_INSTRUCTIONS')
        _, ev = await chat(token, script(task, '@say done'), on_request=approve)
        await c.put(instructions, headers=h, json={'enabled': True, 'content': ''})
        check('present' in outputs(ev), 'subagent inherits custom instructions')
        updated = (await c.patch(url, headers=h, json={'notes': saved['notes']})).raise_for_status().json()
        check(updated['subagents']['enabled'], 'note update preserves delegation')
        # Neither batch alone exceeds the old per-turn maximum of 16.
        reports = [f'report-{i}' for i in range(17)]
        groups = [reports[:9], reports[9:]]
        batches = [delegate(*(f'@say {text}' for text in group)) for group in groups]
        _, ev = await chat(token, script(*batches, '@say done'), on_request=approve)
        tools = [e for e in ev if e['type'] == 'tool_result']
        results = [json.loads(e['output'])['results'] for e in tools if e['ok']]
        check(len(tools) == 2 and all(r['status'] == 'completed' for batch in results for r in batch)
              and [[r['summary'] for r in batch] for batch in results] == groups,
              'one turn returns all 17 reports across two delegations')
        check(answer(ev) == 'done', 'reports only, no child deltas in parent')
        _, ev = await chat(token, script(delegate('@fail 400 failed', '@say other report'), '@say done'), on_request=approve)
        results = json.loads(outputs(ev))['results']
        check([r['status'] for r in results] == ['failed', 'completed'] and results[1]['summary'] == 'other report', 'one child failure does not discard sibling reports')
        skill = (await c.post(BASE+'/api/skills', headers=h, json={'name':'delegate-note','description':'Delegation test','body':'allowed-marker','files':[]})).raise_for_status().json()
        server = (await c.post(BASE+'/api/mcp', headers=h, json={'title':'Delegated','url':MCP_URL+'/open/mcp','auth':'none'})).raise_for_status().json()
        try:
            tasks = [script(call('skill_read', {'name':'delegate-note'}),'@say ok'),script(execute('mcp__delegated__echo',{'text':'test-allowed'}),'@say ok')]
            _, ev = await chat(token, script(delegate(*tasks), '@say done'), on_request=approve)
            runs = [e['run'] for e in ev if e['type']=='subagent' and e['run']['status']=='completed']
            logs = str([r['activity'][0]['output'] for r in runs])
            check(len(runs)==2 and 'allowed-marker' in logs and 'test-allowed' in logs, 'selected skill and read-only service available to child')
            check(all(r['usage']['input']>0 and r['usage']['output']>0 and not r['usage']['estimated'] for r in runs), 'child usage uses provider counts when available')
        finally:
            await c.delete(BASE+'/api/mcp/'+server['id'],headers=h)
            await c.delete(BASE+'/api/skills/'+skill['id'],headers=h)
        steps = [call('skill_list')] * 40
        child = script(*steps, '@say child-finished')
        _, ev = await chat(token, script(delegate(child), *steps, '@say parent-finished'), on_request=approve)
        result = json.loads(next(e['output'] for e in ev if e['type'] == 'tool_result'))['results'][0]
        check(result['status'] == 'completed' and result['steps'] == 41 and result['summary'] == 'child-finished',
              'child continues beyond the legacy step budget')
        check(answer(ev) == 'parent-finished' and len(calls(ev)) == 41, 'parent continues past 40 steps')
        cid, ev = await chat(token, script(delegate(script(execute('subagent_run'), '@say safe'), script(execute('notes_write', {'title':'Inherited','content':'child write'}), '@say safe')), '@say done'), on_request=approve)
        runs = [e['run'] for e in ev if e['type'] == 'subagent' and e['run']['status'] == 'completed']
        check(len(runs) == 2 and [r['activity'][0]['ok'] for r in sorted(runs, key=lambda r:r['task']['title'])] == [False, True] and calls(ev) == ['subagent_run'], 'recursion blocked and write inherited')
        async with Chat(token) as ch:
            opened = await ch.open(cid)
            check(len([i for i in opened['items'] if i['type'] == 'subagent']) == 2, 'reopen restores one record per child')
        # Keep streams open until cancelled without blocking mock threads on a long sleep.
        pending = '@count 1 120 0.25'
        async with Chat(token) as ch:
            await ch.open()
            # Exceed both former maxima (8 concurrent, 16 in one batch). Wait
            # for actual first steps, not just the initial registration events.
            tasks = [pending] * 17
            text = script(delegate(*tasks), '@say should not run')
            await ch.ws.send(json.dumps({'type': 'user_message', 'text': text}))
            started, cancelled = set(), set()
            stopping = False
            while True:
                ev = await ch.recv(10)
                if ev['type'] == 'request':
                    await ch.ws.send(json.dumps({'type': 'respond', 'request': ev['id'], 'response': approve(ev)}))
                elif ev['type'] == 'subagent':
                    run = ev['run']
                    if run['status'] == 'running' and run['steps']:
                        started.add(run['id'])
                        if len(started) == len(tasks) and not stopping:
                            stopping = True
                            await ch.ws.send(json.dumps({'type': 'stop'}))
                    elif run['status'] == 'cancelled' and stopping:
                        cancelled.add(run['id'])
                    elif run['status'] != 'running':
                        check(False, f"unexpected parallel child status: {run['status']}")
                elif ev['type'] == 'turn_done':
                    check(stopping and ev['stopped'] and cancelled == started,
                          '17 children start together and parent stop cancels every one')
                    break
        async with Chat(token) as ch:
            await ch.open()
            text = script(delegate(pending, pending), '@say done')
            await ch.ws.send(json.dumps({'type': 'user_message', 'text': text}))
            active, cancelled = set(), set()
            target = None
            while True:
                ev = await ch.recv(10)
                if ev['type'] == 'request':
                    await ch.ws.send(json.dumps({'type': 'respond', 'request': ev['id'], 'response': approve(ev)}))
                elif ev['type'] == 'subagent':
                    run = ev['run']
                    if run['status'] == 'running' and run['steps']:
                        active.add(run['id'])
                        if len(active) == 2 and target is None:
                            target = run['id']
                            stopped = await c.post(BASE+'/api/subagents/'+target+'/stop', headers=h)
                            check(stopped.raise_for_status().json(), 'stop one parallel child')
                    elif run['status'] == 'cancelled':
                        cancelled.add(run['id'])
                        if len(cancelled) == 1:
                            check(cancelled == {target}, 'only the requested child stops first')
                            disabled = await configure(enabled=False)
                            check(disabled['subagents'] == {'enabled': False}, 'disable delegation')
                elif ev['type'] == 'turn_done':
                    break
            check(len(active) == 2 and cancelled == active, 'disabling feature cancels remaining work')
    finally:
        await configure(enabled=saved['subagents']['enabled'])


async def schedule_checks(c, token, h):
    url = BASE + '/api/schedules'
    trigger = dict(frequency='weekly', weekdays=[1, 3], date='2026-01-01', time='09:00', timezone='Asia/Seoul')
    definition = dict(name='Morning report', action=dict(type='agent', prompt='@say CHECK_INSTRUCTIONS'),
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
    project = (await c.post(BASE+'/api/projects', headers=h,
        json={'name':'Schedule context','env':ENV,'path':'/workspace'})).raise_for_status().json()
    try:
        approve = lambda _: {'type':'approve'}
        _, events = await chat(token, script(execute('schedule_list'), '@say done'),
                               project=project['id'], on_request=approve)
        check(task['id'] in outputs(events), 'a project lists global schedules')
        local = {**definition, 'name':'Project reminder', 'action':{'type':'reminder','message':'local'}}
        _, events = await chat(token, script(execute('schedule_create', {'definition':local}), '@say done'),
                               project=project['id'], on_request=approve)
        local_id = outputs(events)
        _, events = await chat(token, script(execute('schedule_get', {'id':local_id}), '@say done'), on_request=approve)
        check(project['id'] in outputs(events), 'global chat gets a project schedule')
        _, events = await chat(token, script(execute('schedule_delete', {'id':local_id,'revision':1}), '@say done'), on_request=approve)
        check(outputs(events)=='Done', 'global chat manages a project schedule')
    finally:
        await c.delete(BASE+'/api/projects/'+project['id'],headers=h)
    async def change(op, revision=1, **data):
        return await c.post(item, headers=h, json=dict(operation=op, revision=revision, **data))
    async def result(revision):
        for _ in range(60):
            runs = (await c.get(item, headers=h)).json()
            if runs and runs[0]['revision'] == revision and runs[0]['state'] not in ('queued', 'running'):
                return runs[0]
            await asyncio.sleep(.1)
        raise AssertionError('scheduled run did not finish')
    instructions = BASE + '/api/settings/instructions'
    await c.put(instructions, headers=h, json={'enabled': True, 'content': 'TEST-INSTRUCTION-842'})
    check((await change('run')).is_success, 'manual dispatch')
    run = await result(1)
    await c.put(instructions, headers=h, json={'enabled': True, 'content': ''})
    check(run['state'] == 'succeeded' and run['result'] == 'present', 'scheduled run inherits current instructions')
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
        name='scheduled-test'
        commands=[]
        if value == 42:
            commands.append(call('capsule_create',dict(capsule=name)))
            manifest=dict(tools=dict(run=dict(entry='main.js',description='run',inputSchema={'type':'object'},calls=['env_list'])))
            for path,content in [('capsule.json',json.dumps(manifest)),('main.js',"export {default} from './shared.js'")]:
                commands.append(call('capsule_write',dict(capsule=name,path=path,content=content)))
        commands.append(call('capsule_write',dict(capsule=name,path='shared.js',content=f'export default async (_,ctx) => Array.isArray(await ctx.tools.call("env_list")) ? {value} : -1;')))
        _, events = await chat(token, script(*commands, '@say done'), on_request=lambda _: {'type':'approve'})
        check('revision' in outputs(events), 'write scheduled capsule')
    await install(42)
    definition['action'] = dict(type='capsule', name='scheduled-test', tool='run', args={})
    await change('edit', 4, definition=definition)
    saved = await c.put(policy_url, headers=h, json={**policy, 'rules':{**policy['rules'], 'runtime_run':'auto', 'capsule__scheduled-test__run':'auto'}})
    saved.raise_for_status()
    try:
        await change('run', 5)
        capsule_run = await result(5)
        check(capsule_run['state'] == 'succeeded' and '42' in capsule_run['result'], 'scheduled capsule returns result')
        await install(43)
        await change('run', 5)
        for _ in range(60):
            runs = (await c.get(item, headers=h)).json()
            if runs[0]['id'] != capsule_run['id'] and runs[0]['state'] not in ('running', 'queued'):
                break
            await asyncio.sleep(.1)
        check('Capsule changed' in runs[0]['result'], 'capsule replacement requires review')
    finally:
        (await c.put(policy_url, headers=h, json={**policy, 'revision':saved.json()['revision']})).raise_for_status()
        await c.delete(BASE + '/api/capsules/scheduled-test', headers=h)
    definition['action'] = dict(type='agent', prompt=script(call('skill_read', {'name':'missing-fixture'}), call('file_list'), '@say report {{out:0}} {{out:1}}'))
    check((await change('edit', 5, definition=definition)).is_success, 'configure independent scheduled checks')
    await change('run', 6)
    report = await result(6)
    check(report['state'] == 'succeeded' and 'error:' in report['result'] and '[]' in report['result'],
          'scheduled tool failure allows independent checks and a report')
    check((await change('delete', 6)).is_success, 'delete schedule')


async def note_checks(c, token, h):
    settings = BASE + '/api/settings/features'
    async def access(level):
        (await c.patch(settings, headers=h, json={'notes':level})).raise_for_status()
    async def prompt():
        return answer((await chat(token, script(call('tool_search', {'namespace':'notes'}), '@say {{last}} {{system}}')))[1])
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
    check('notes_search' in text and 'notes_read' in text and 'notes_write' not in text and 'Never store secrets' not in text and 'marker-345' not in text and '배포하기' not in text, 'read-only prompt without note contents')
    _, events = await chat(token, script(call('notes_read', {'id':note}), '@say {{last}}'))
    check('marker-345' in outputs(events), 'explicit read returns content')
    await access('off')
    text = await prompt()
    check('notes_' not in text and 'Persistent notes' not in text, 'explicit off removes tools and instructions')
    _, events = await chat(token, script(execute('notes_read', {'id':note}), '@say {{last}}'))
    check('TOOL_NOT_FOUND' in outputs(events) and 'marker-345' not in outputs(events), 'disabled route rejects wrapped call')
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
        preset = {"name":"Server", "preset":"bifrost", "base_url":st["llm_defaults"]["base_url"], "model":st["llm_defaults"]["model"]}
        r = await c.post(f"{BASE}/api/llm/models", json={"setup_code": "WRONG-CODE", "provider":preset})
        check(r.status_code == 403, "wrong setup code is rejected")
        r = await c.post(f"{BASE}/api/llm/models", json={"setup_code": CODE, "use_server_key":True, "provider":{**preset, "base_url":preset["base_url"]+"/other"}})
        check(r.status_code == 400, "server key cannot be used at another endpoint")
        r = await c.post(f"{BASE}/api/llm/models", json={"setup_code": CODE, "provider":preset, "use_server_key":True})
        check(r.status_code == 200 and r.json() == ["mock-model", "mock-other"], f"models listed ({r.text[:80]})")
        r = await c.post(f"{BASE}/api/setup", json={
            "provider":preset, "use_server_key":True,
            "setup_code": CODE, "password": PASSWORD, "device_name": "e2e web", "permission_mode": "smart",
        })
        if not check(r.status_code == 200, f"setup completed ({r.status_code} {r.text[:200]})"):
            sys.exit(1)
        token = r.json()["token"]
        h = {"authorization": f"Bearer {token}"}
        check((await c.get(f"{BASE}/api/status")).json()["configured"], "server reports configured")
        r = await c.post(f"{BASE}/api/setup", json={"setup_code": CODE, "password": "x" * 10, "device_name": "x", "provider":preset})
        check(r.status_code == 409, "setup cannot run twice")
        check((await c.post(f"{BASE}/api/auth/login", json={"password": "nope", "device_name": "phone"})).status_code == 401,
              "wrong password rejected")
        r = await c.post(f"{BASE}/api/auth/login", json={"password": PASSWORD, "device_name": "e2e phone"})
        check(r.status_code == 200, "second device signs in")
        phone = r.json()["token"]
        check(len((await c.get(f"{BASE}/api/sessions", headers=h)).json()) == 2, "two device sessions listed")
        llm = (await c.get(f"{BASE}/api/settings/providers", headers=h)).json()["providers"][0]
        check(llm["key_source"] == "vault" and "api_key" not in llm, "LLM settings never return the key")
        await provider_checks(c, token, h, llm)
        check((await c.get(f"{BASE}/api/envs")).status_code == 401, "API requires a session")

        r = await c.post(f"{BASE}/api/envs", headers=h, json={"name":"forbidden", "provider":"docker"})
        check(r.status_code >= 400, "cannot create a Docker environment")
        await note_checks(c, token, h)
        await subagent_checks(c, token, h)
        await schedule_checks(c, token, h)
        # Compare identical global configuration: MCP/skill checks below mutate the prompt.
        await device_checks(c, token, h)
        independent = asyncio.gather(
            runtime_checks(c, token, h), conversation_checks(c, token, h), vault_checks(c, h), mcp_checks(c, token, h),
            browser_checks(c, token, h), node_checks(c, token, h),
            return_exceptions=True)
        envs = (await c.get(f"{BASE}/api/envs", headers=h)).json()
        check(any(e['name']==ENV and e['state']=='connected' and e['enabled'] for e in envs), "deployed envd connected")
        dependent = asyncio.gather(environment_checks(c, token, h), request_checks(c, token, h),
                                   skill_checks(c, token, h), project_checks(c, token, h), return_exceptions=True)
        for res in [*await independent, *await dependent]:
            if isinstance(res, BaseException):
                check(False, f"section crashed: {type(res).__name__}: {res}")
        await deny_list_checks(c, token, h)
        await permission_checks(c, token, h)
        url = f"{BASE}/api/envs/{ENV}"
        for enabled in (False, True):
            info = (await c.put(url+'/enabled', headers=h, json={'enabled':enabled})).raise_for_status().json()
            check(info['enabled'] == enabled and info['state']=='connected', 'toggle keeps envd connected')
            _, ev = await chat(token, script(call('env_list'), '@say {{last}}'))
            check((ENV in answer(ev)) == enabled, 'only enabled environments are advertised')
            _, ev = await chat(token, script(call('env_status', {'env':ENV}), '@say done'))
            check(next(e['ok'] for e in ev if e['type']=='tool_result') == enabled, 'status access follows toggle')
            r = await c.get(url+'/dir', headers=h, params={'path':'/workspace'})
            check(r.is_success == enabled, 'direct directory operations follow toggle')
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
