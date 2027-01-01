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
import uuid
import zipfile
from contextlib import asynccontextmanager
from pathlib import Path

import httpx
import websockets
from ui import env_fixture

BASE, CODE = sys.argv[1].rstrip("/"), sys.argv[2]

ENV = env_fixture.NAME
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


PROFILE = 'Browser'  # the profile every new account starts with
IDS = {}  # browser profile IDs by name, filled after setup


def in_profile(tool, args):
    """Browser calls need a profile ID. Pass a name here, or None to leave it out."""
    args = dict(args or {})
    if tool.startswith('browser_') and tool != 'browser_tabs':
        args.setdefault('profile', PROFILE)
        if args['profile'] is None:
            del args['profile']
        else:
            args['profile'] = IDS.get(args['profile'], args['profile'])
    return args


def call(tool: str, args: dict | None = None) -> str:
    return f"@call {tool} {json.dumps(in_profile(tool, args))}"


def execute(name, args=None):
    return call('tool_execute', {'name':name, 'arguments':in_profile(name, args)})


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


AGENTS = BASE + '/api/agents'


def with_instructions(profiles, text):
    return {**profiles, 'agents': [
        dict(a, enabled=True, inherit_instructions=False, instructions=text) if a['id'] == profiles['default_id'] else a
        for a in profiles['agents']]}


@asynccontextmanager
async def temporary_agents(c, h, text, *extra, allow_default=True):
    original = (await c.get(AGENTS, headers=h)).raise_for_status().json()
    draft = with_instructions(original, text)
    default = next(a for a in draft['agents'] if a['id'] == draft['default_id'])
    default['allow_subagent'] = allow_default
    draft['agents'].extend(extra)
    saved = (await c.put(AGENTS, headers=h, json=draft)).raise_for_status().json()
    try:
        yield saved
    finally:
        restore = {**original, 'revision': saved['revision']}
        (await c.put(AGENTS, headers=h, json=restore)).raise_for_status()


async def agent_checks(c, token, h, provider):
    # The mock Go endpoint rejects models other than mock-other.
    reviewer = dict(id=str(uuid.uuid4()), name='Reviewer', description='Review fixture',
                    instructions='TEST-INSTRUCTION-842', enabled=True, agent_edit=False,
                    allow_subagent=True, permissions={'skill_list': 'deny'},
                    model={'provider': provider, 'model': 'mock-other'})
    probe = script(call('skill_list'), '@say CHECK_INSTRUCTIONS')
    async with temporary_agents(c, h, 'PARENT-ONLY-731', reviewer) as profiles:
        task = dict(title='Review', agent=reviewer['name'], task=probe)
        _, ev = await chat(token, script(call('subagent_run', {'tasks': [task]}), '@say {{system}}'),
                           on_request=lambda _: {'type': 'approve'})
        check('PARENT-ONLY-731' in answer(ev) and 'Review fixture' not in answer(ev)
              and reviewer['instructions'] not in answer(ev), 'parent prefix omits the live target directory')
        _, listing = await chat(token, script(call('subagent_list', {'targets':True}), '@say {{last}}'),
                                on_request=lambda _: {'type':'approve'})
        check('Review fixture' in answer(listing) and reviewer['instructions'] not in answer(listing),
              'eligible delegation targets are discoverable without private instructions')
        runs = [e['run'] for e in ev if e['type'] == 'subagent' and e['run']['status'] == 'completed']
        check(len(runs) == 1 and runs[0]['task']['agent'] == reviewer['name']
              and runs[0]['model'] == 'mock-other' and runs[0]['result'] == 'present',
              'named worker uses its own instructions and model')
        check(len(runs) == 1 and [(a['tool'], a['ok']) for a in runs[0]['activity']] == [('skill_list', False)],
              'named worker cannot call a denied tool even with approval')

        async with Chat(token) as ch:
            await ch.open()
            first = await ch.turn('@say {{system}}', selection={'mode': 'agent', 'agent_id': reviewer['id']})
            cid = created(first)
            check(reviewer['instructions'] in answer(first) and 'PARENT-ONLY-731' not in answer(first),
                  'foreground selection replaces default instructions')
        async with Chat(token) as ch:
            await ch.open(cid)
            resumed = await ch.turn(probe, on_request=lambda _: {'type': 'approve'})
            check(answer(resumed) == 'present' and [e['ok'] for e in resumed if e['type'] == 'tool_result'] == [False],
                  'reopen restores foreground instructions and permission denial')
            switched = await ch.turn(probe, selection={'mode': 'agent', 'agent_id': profiles['default_id']})
            check(answer(switched) == 'absent' and [e['ok'] for e in switched if e['type'] == 'tool_result'] == [True],
                  'switching back restores default permissions and instructions')
            routes = [i['route'] for i in (await ch.open(cid))['items'] if i['type'] == 'user']
            check([(r['agent_id'], r['provider'], r['model']) for r in routes[:2]] ==
                  [(reviewer['id'], provider, 'mock-other')] * 2 and routes[-1]['agent_id'] == profiles['default_id']
                  and routes[-1]['provider'] != provider, 'saved routes follow foreground agent selection and reopen')

    implicit = script(call('subagent_run', {'tasks': [dict(title='Review', task='@say CHECK_INSTRUCTIONS')]}),
                      '@say done')

    async def resolve(*eligible, allow_default=False):
        async with temporary_agents(c, h, '', *eligible, allow_default=allow_default):
            _, events = await chat(token, implicit, on_request=lambda _: {'type': 'approve'})
            return events

    for allowed, name, summary in [(True, 'Unum', 'absent'), (False, 'Reviewer', 'present')]:
        events = await resolve(reviewer, allow_default=allowed)
        completed = [e['run'] for e in events if e['type'] == 'subagent' and e['run']['status'] == 'completed']
        expected_id = profiles['default_id'] if allowed else reviewer['id']
        check([(r['agent_id'], r['task']['agent'], r['result']) for r in completed] == [(expected_id, name, summary)],
              f'omitted target uses {name} and its instructions')
    other = dict(reviewer, id=str(uuid.uuid4()), name='Other')
    for eligible in [(), (reviewer, other)]:
        events = await resolve(*eligible)
        check([e['ok'] for e in events if e['type'] == 'tool_result'] == [False]
              and not any(e['type'] in ('subagent', 'subagent_batch') for e in events),
              f'ineligible default and {len(eligible)} alternatives fail without starting a child')


def custom(url, protocol='chat', auth='bearer', auth_header='', **extra):
    return dict(dict(kind='custom', base_url=url, protocol=protocol, auth=auth, auth_header=auth_header,
                     header_templates={}, extra_body={}, headers={}), **extra)


async def provider_checks(c, token, h, llm):
    root = f"{BASE}/api/settings/providers"
    check_url = f"{BASE}/api/llm/connections/check"

    async def draft(connection, **extra):
        r = await c.post(check_url, headers=h, json=dict(connection=connection, **extra))
        return r.raise_for_status().json()

    async def refused(connection, status, code, **extra):
        r = await c.post(check_url, headers=h, json=dict(connection=connection, **extra))
        return r.status_code == status and r.json().get('code') == code and 'fixture' not in r.text

    async def default(provider, model):
        return await c.put(f"{root}/default", headers=h, json={"provider": provider, "model": model})

    check((await c.get(root)).status_code == 401, "provider list requires authentication")
    config = (await c.get(root, headers=h)).json()
    for vendor in ("codex", "claude"):
        start = f"{BASE}/api/llm/connections/account/{vendor}/start"
        check((await c.post(start, json={})).status_code == 401, "account flow requires authentication")
        result = await c.post(start, headers=h, json={})
        check(result.status_code == 200 and set(result.json()) == {"url"} and
              "code_challenge_method=S256" in result.json()["url"], "account flow keeps PKCE verifier private")
        check(await refused(dict(kind='account', vendor=vendor, callback='fixture#invalid'), 400, 'sign_in_failed'),
              "invalid callbacks fail privately")
    initial = config["default_model"]["provider"]
    check(config["providers"][0]["id"] == initial and len(config["providers"]) == 1,
          "setup creates one regular provider")
    base = llm["base_url"].removesuffix("/v1")
    go = custom(base + '/go', api_key='mock-go-key', headers={'X-Test-Client': 'mock-go-header'},
                header_templates={'x-opencode-session': '$SESSION_ID'})
    for headers in ({"X-A": "one", "x-a": "two"}, {"Host": "other"}, {"Authorization": "other"}):
        check(await refused(dict(go, headers=headers), 400, 'invalid'), "invalid provider headers rejected")
    check(await refused(dict(go, api_key='fixture'), 400, 'key_rejected'), "a wrong key is reported as such")
    check(await refused(custom('http://127.0.0.1:1/v1'), 502, 'unreachable'), "an unreachable server can be retried")
    unlisted = await draft(custom(base + '/unlisted'))
    check(unlisted['listing'] == 'unsupported' and unlisted['models'] == [], "an endpoint without a list still connects")
    checked = await draft(go)
    check(checked["models"] == ["mock-model", "mock-other"] and checked["listing"] == "ok",
          "custom templates and secret headers reach the model list")
    r = await c.post(root, headers=h, json={"draft_id": checked["draft_id"], "name": "Test Go"})
    check(r.status_code == 200 and "mock-go-key" not in r.text and "mock-go-header" not in r.text,
          "provider creation never echoes credentials")
    check(r.json()["default_model"]["provider"] == initial, "adding a provider keeps the default model")
    again = await c.post(root, headers=h, json={"draft_id": checked["draft_id"]})
    check(again.status_code == 410 and again.json()["code"] == "draft_expired", "a checked connection is saved once")
    pid = r.json()["providers"][-1]["id"]
    check((await c.get(f"{root}/{pid}/models", headers=h)).json() == ["mock-model", "mock-other"],
          "Go model lookup uses Vault key, custom header and session")
    kept = {k: v for k, v in go.items() if k not in ('api_key', 'headers')}
    check(await refused(dict(kept, base_url=base + '/local'), 400, 'invalid', replace=pid, keep_credentials=True),
          "retaining credentials requires the original endpoint")
    renamed = await c.patch(f"{root}/{pid}", headers=h, json={"name": "Renamed"})
    check(renamed.status_code == 200 and renamed.json()["providers"][-1]["name"] == "Renamed",
          "editing provider metadata needs no check")
    edited = await draft(dict(kept, extra_body={'temperature': 0.5}), replace=pid, keep_credentials=True)
    r = await c.patch(f"{root}/{pid}", headers=h, json={"draft_id": edited["draft_id"]})
    check(r.status_code == 200 and r.json()["providers"][-1]["extra_body"] == {'temperature': 0.5},
          "editing the endpoint preserves sealed credentials")
    check((await default(pid, " ")).status_code == 400, "default model requires a model ID")
    await default(pid, "mock-other")
    try:
        check((await c.delete(f"{root}/{pid}", headers=h)).status_code == 409, "cannot delete default")
        for method, path in [('GET', 'settings/llm'), ('POST', 'llm/models'), ('POST', f'settings/providers/{pid}/default')]:
            check((await c.request(method, f"{BASE}/api/{path}", headers=h, json={})).status_code == 404,
                  f"replaced route {path} is absent")
        saved = await c.get(root, headers=h)
        check(saved.json()["default_model"] == {"provider": pid, "model": "mock-other"} and
              "mock-go-key" not in saved.text and "mock-go-header" not in saved.text,
              "preserves selected connection and secrets stay hidden")
        _, ev = await chat(token, "@say 한글 streamed")
        check("한글 streamed" in answer(ev), "Go streams through Vault with required headers and selected model")
    finally:
        await default(initial, llm["model"])
    for vendor, protocol, header, templates in [
        ("openai-responses", "responses", "", {}),
        ("anthropic", "messages", "x-api-key", {"anthropic-version": "2023-06-01"}),
        ("gemini", "gemini", "x-goog-api-key", {}),
    ]:
        listed = await draft(custom(f"{base}/{vendor}", protocol, 'header' if header else 'bearer', header,
                                    header_templates=templates, api_key='fixture'))
        check(listed["models"] == ["native"], f"{vendor} check uses native authentication")
        added = await c.post(root, headers=h, json={"draft_id": listed["draft_id"]})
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
            thoughts = [i["text"] for i in replay["items"] if i["type"] == "summary"]
            check(thoughts == (["Check environments"] if vendor == "gemini" else []),
                  f"{vendor} replays only the reasoning text it returned")
            switched = await ch.turn("@say switched", selection={"mode":"pinned", "provider":initial, "model":llm["model"]})
            check(answer(switched) == "switched", f"{vendor} can switch back to chat completions")
        if vendor == 'anthropic':
            async with Chat(token) as ch:
                await ch.open()
                ev = await ch.turn('manual model', selection={'mode':'pinned','provider':native_id,'model':'manual'})
                check(answer(ev) == 'manual OK', 'Messages uses model detail output limit for unlisted ID')
        await c.delete(f"{root}/{native_id}", headers=h)
    await agent_checks(c, token, h, pid)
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
    local = await draft(dict(kind='preset', preset='ollama', base_url=base + '/local'), replace=pid)
    r = await c.patch(f"{root}/{pid}", headers=h, json={"draft_id": local["draft_id"]})
    check(r.status_code == 200 and r.json()["providers"][-1]["key_source"] == "none", "replace connection")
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
        call("env_exec", {"env": ENV, "cmd": "cat /workspace/uname.txt"}),
        "@say content: {{last}}"), on_request=lambda e: {"type": "approve"})
    results = [e for e in ev if e['type'] == 'tool_result']
    check(calls(ev) == ["env_exec", "env_exec"] and len(results) == 2 and all(e['ok'] for e in results),
          f"both commands completed through the paired envd ({calls(ev)})")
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

    async with temporary_agents(c, h, 'TEST-INSTRUCTION-842') as profiles:
        cid, ev = await chat(token, "@say {{system}}", project=proj["id"])
        check('TEST-INSTRUCTION-842' in answer(ev), 'project receives custom instructions')

        def change_instructions(_):
            draft = with_instructions(profiles, 'UPDATED-WHILE-WAITING')
            profiles.update(httpx.put(AGENTS, headers=h, json=draft).raise_for_status().json())
            return {'type': 'dismiss'}

        _, updated = await chat(token, script(call('ask_user', {'questions': [{'type': 'single', 'question': 'Continue?', 'options': ['Yes', 'No']}]}),
                                              '@say {{system}}'), cid, on_request=change_instructions)
        check('UPDATED-WHILE-WAITING' not in answer(updated), 'a turn keeps its custom instructions after a tool')
        _, nxt = await chat(token, '@say {{system}}', cid)
        check('UPDATED-WHILE-WAITING' in answer(nxt), 'changed custom instructions apply from the next turn')
    sys_prompt = answer(ev)
    check("ROOT-RULE-11" in sys_prompt, "the project's AGENTS.md is in the system prompt")
    check("greet: Greets in the project way" in sys_prompt and "other: Claude style skill" in sys_prompt,
          "skills from .agents/skills and .claude/skills are listed")
    check("Project skills:" in sys_prompt and "greet/SKILL.md" in sys_prompt.replace("\\", "/")
          and "before following one" not in sys_prompt, "project skills expose paths without a workflow")
    check("SUB-RULE-22" not in sys_prompt, "nested AGENTS.md is not loaded up front")
    conv = next(x for x in (await c.get(f"{BASE}/api/conversations", headers=h)).json() if x["id"] == cid)
    check(conv["project"] == proj["id"], "the conversation belongs to the project")

    _, ev = await chat(token, script(call("env_exec", {"cmd": "pwd"}), call("env_exec", {"cwd": "sub/deep", "cmd": "pwd"}),
                                     "@say {{out:0}} || {{out:1}}"), cid, on_request=lambda _: {"type": "approve"})
    check(any(e["type"] == "request" and e["request"].get("tool") == "env_exec" for e in ev),
          "Smart asks before even an inspection command in a project")
    out = answer(ev)
    check(root in out.split("||")[0], f"commands run in the project folder by default ({out[:100]!r})")
    check("deep" in out.split("||")[1] and "SUB-RULE-22" in out.split("||")[1],
          "a nested working directory includes ancestor AGENTS.md instructions")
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
    check(copied['id'] == sent['id'] and (await c.get(f"{BASE}/api/attachments/{copied['id']}", headers=h)).content == b"deep\n",
          "branch references the original delivered file")
    archived_branch = f"{BASE}/api/conversations/{branch['id']}/archive"
    (await c.post(archived_branch, headers=h)).raise_for_status()
    archived_count = await c.get(f"{BASE}/api/conversations/archived/count", headers=h, params={"project": proj["id"]})
    check(archived_count.raise_for_status().json() == 1, "project delete counts archived chats separately")
    url = f"{BASE}/api/attachments/{sent['id']}"
    check((await c.get(url, headers=h)).content == b"deep\n" and (await c.get(url)).status_code == 401,
          "delivered file downloads only when signed in")
    # A separate chat can find the published original, copy it into an
    # environment, process it there, and publish a separate result.
    other, hits = await chat(token, script(call('file_search', {'query':'result.txt', 'conversation_id':cid}), '@say done'))
    check(json.loads(outputs(hits))['files'][0]['id'] == sent['id'], 'file_search across sessions')
    _, local = await chat(token, script(call('file_list', {'conversation_id':'current'}), '@say done'), other)
    check(not json.loads(outputs(local))['files'], 'file_list current session filter')
    _, cycle = await chat(token, script(
        execute('file_copy', {'id':sent['id'], 'env':ENV, 'path':'/workspace/storage-in.txt'}),
        call('env_exec', {'env':ENV, 'cmd':'tr a-z A-Z < /workspace/storage-in.txt > /workspace/storage-out.txt'}),
        call('file_send', {'files':[{'env':ENV,'path':'/workspace/storage-out.txt'}]}), '@say done'), other,
        on_request=lambda _: {'type':'approve'})
    processed = next(e['file'] for e in cycle if e['type']=='assistant_attachment')
    _, read = await chat(token, script(call('file_read', {'id':processed['id']}), '@say done'), cid)
    check(outputs(read).strip() == 'DEEP', 'copy, transform, republish, and read across sessions')
    png = 'iVBORw0KGgoAAAANSUhEUgAAAAgAAAAECAYAAACzzX7wAAAADElEQVR4nGNgGHgAAACEAAE8pntZAAAAAElFTkSuQmCC'
    _, send = await chat(token, script(
        call('env_exec', {'env':ENV, 'cmd':f'echo {png} | base64 -d > /workspace/visible.png'}),
        call('file_send', {'files':[{'env':ENV,'path':'/workspace/visible.png'}]}), '@say count={{images}}'), other,
        on_request=lambda _: {'type':'approve'})
    photo = next(e['file'] for e in send if e['type']=='assistant_attachment')
    check(answer(send)=='count=0', 'sending an image is not a model input')
    _, inspect = await chat(token, script(call('file_read', {'id':photo['id']}), '@say count={{images}}'), other)
    check(answer(inspect)=='count=1' and not any(e['type']=='assistant_attachment' for e in inspect),
          'explicit image read adds model input without resending the file')
    provider = (await c.get(f'{BASE}/api/settings/providers', headers=h)).json()['default_model']['provider']
    pin = {'mode':'pinned', 'provider':provider, 'model':'mock-image-limit'}
    async with Chat(token) as ch:
        await ch.open()
        for mode, expected in [('limited', '[6]'), ('text-only', '[]'), ('normal', '[8]')]:
            events = await ch.turn(script(call('file_read', {'id':photo['id'], 'image':{'detail':'original'}}),
                                          '@say ' + mode), selection=pin)
            check(answer(events) == expected, f'image retry {mode}: {answer(events)!r} vs {expected}')
    batch = [{"name": "한글.txt", "text": "hello"}, {"path": "sub/deep/file.txt"}, {"id": sent["id"]}]
    _, ev = await chat(token, script(call("file_send", {"files": batch}), "@say done"), cid)
    delivered = [e["file"] for e in ev if e["type"] == "assistant_attachment"]
    check([f["name"] for f in delivered] == ["한글.txt", "file.txt", "result.txt"]
          and delivered[-1] == sent and json.loads(outputs(ev)) == delivered,
          "one batch mixes text, project paths and resends in order")
    _, ev = await chat(token, script(call("file_send", {"files": [batch[2]]}), "@say done"), cid)
    check(json.loads(outputs(ev)) == [sent], "one attachment also returns an array")
    many = [{"name": f"{i}.txt", "text": str(i)} for i in range(11)]
    _, ev = await chat(token, script(call("file_send", {"files": many}), "@say done"), cid)
    delivered = [e["file"] for e in ev if e["type"] == "assistant_attachment"]
    check([f["name"] for f in delivered] == [f["name"] for f in many] and json.loads(outputs(ev)) == delivered,
          "file_send delivers more than ten files in order")
    invalid = [*batch, {"files": []}, {"files": batch, "id": sent["id"]},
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
    check(ENV in out, 'paired environment is listed')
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
        if r["kind"] == "questions":
            check(all(q["other"] for q in r["questions"]), "a text question takes a typed answer")
            return {"type": "answers", "answers": [{"other": "Water"}]}
        if r["kind"] == "credential":
            return {"type": "credential", "fields": {f["name"]: (secret_value if f["secret"] else "e2e-user")
                                                      for f in r["fields"] if not f.get("optional")}}
        return {"type": "dismiss"}

    cid, ev = await chat(token, script(
        call("ask_user", {"questions": [{"type": "text", "question": "What would you like to drink?"}]}),
        call("request_credential", {"name": "Example", "origins": ["https://api.example.com"],
                                    "kind": "api_token"}),
        "@say {{out:0}} / {{out:1}}"), on_request=answer_req)
    kinds = [e["request"]["kind"] for e in ev if e["type"] == "request"]
    check(kinds == ["questions", "credential"], f"question and credential requests shown ({kinds})")
    check('"answer":["Water"]' in answer(ev), "the typed answer reaches the agent")
    stored = [e for e in ev if e["type"] == "request_updated" and e["state"]["state"] == "stored"]
    check(bool(stored), "credential stored in the vault")
    check(secret_value not in json.dumps(ev), "the credential value is in no chat event")
    if stored:
        sid = stored[0]["state"]["secret"]
        check(sid in answer(ev), "the agent received only the secret id")
        secrets = (await c.get(f"{BASE}/api/vault/secrets", headers=h)).json()
        check(any(s["id"] == sid and s["origins"] == ["https://api.example.com"] for s in secrets),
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
                                     call("ask_user", {"questions": [{"type": "single", "question": "Red or blue?", "options": ["Red", "Blue"]}]})}))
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
    def revoke(_):
        nonlocal saved
        saved = httpx.put(f"{BASE}/api/settings/policy", headers=h,
                          json={**pol, "rules": {**pol["rules"], "env_list": "deny"}}).raise_for_status()
        return {'type': 'answers', 'answers': [{'selected': [0]}]}
    saved = None
    _, during = await chat(token, script(call('ask_user', {'questions': [{'type': 'single', 'question':'Continue?', 'options':['Yes','No']}]}),
                                         call('env_list'), '@say {{tools}}'), on_request=revoke)
    check('env_list' not in answer(during).split(',') and 'does not allow' in outputs(during),
          'revocation removes a previously advertised tool from the next model request')
    _, ev = await chat(token, "@say {{tools}}")
    check("env_list" not in answer(ev).split(","), "a denied tool is not offered")
    _, ev = await chat(token, script(call("env_list"), "@say {{last}}"))
    check("does not allow" in outputs(ev), "a denied tool called anyway is refused")
    check((await c.put(f"{BASE}/api/settings/policy", headers=h, json=pol)).status_code == 400,
          "stale permission writes cannot overwrite newer choices")
    url = f"{BASE}/api/settings/policy"
    async def replace(rules):
        nonlocal saved
        saved = (await c.put(url, headers=h, json={**saved.json(), 'rules':rules})).raise_for_status()
    await replace({'*':'deny', 'env_list':'auto', 'skill:*':'deny'})
    _, ev = await chat(token, '@say {{tools}}')
    check(answer(ev).strip() == 'env_list', 'default-deny exposes only the exact direct exception')
    await replace({'skill:*':'deny'})
    _, ev = await chat(token, '@say {{tools}} {{system}}')
    check(not any(x in answer(ev) for x in ['skill_list','skill_read','Enabled skills','capsule-development']),
          'blocked skills and unusable operations omitted from the request')
    restored = await c.put(url, headers=h, json={**pol, "revision": saved.json()["revision"]})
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

    await save('smart', {'env_*': 'deny', 'env_list': 'auto'})
    tools = (await c.get(f'{url}/tools', headers=h)).raise_for_status().json()
    by_key = {t['key']: t for t in tools}
    check(len(by_key) == len(tools) and all(
              set(t) == {'key', 'group', 'description', 'read_only', 'global'}
              and (t['group'] == 'instructions_*' if t['key'] == 'agent_read' else
                   t['group'].endswith('*') and t['key'].startswith(t['group'][:-1])) for t in tools),
          'permission catalog has unique keys inside their groups')
    check({'browser_tabs', 'browser_share', 'device_location', 'subagent_resume', 'goal_update',
           'env_service:*'} <= set(by_key) and not {'tool_search', 'tool_execute'} & set(by_key),
          'permission catalog includes tools that are unavailable now')
    check([by_key[k]['global'] for k in ('env_exec', 'env_list', 'browser_click')] == ['deny', 'auto', 'ask'],
          'permission catalog reports the effective global decision')
    server = next(s for s in (await c.get(f'{BASE}/api/mcp', headers=h)).json() if s['name'] == 'open')
    check(f"service:{server['id']}:{'echo'.encode().hex()}" in by_key, 'permission catalog lists MCP tools by stable key')
    check((await c.get(f'{url}/tools')).status_code == 401, 'permission catalog requires a session')

    write = script(call('env_exec', {'env': ENV, 'cmd': 'printf ok > /workspace/permission-check'}), '@say {{last}}')
    await save('ask', {})
    _, ev = await chat(token, write)
    check(len(requests(ev)) == 1 and not requests(ev)[0]['remember_chat'], 'Ask checks writes with no blanket approval')
    await save('auto', {})
    # Use the live count capsule seeded by runtime_checks, after parallel checks finish.
    capsule_url = BASE + '/api/capsules/count'
    tool = 'capsule__count__current'
    capsules = BASE + '/api/capsules'
    library = capsules + '/-/library'
    declared = [tool, 'capsule__count__relay', 'capsule__count__mutate', 'mcp__open__add',
                'notes_write', 'notes_delete', 'notes_read']
    manifest = dict(tools={}, permissions=dict(tools=declared, network=[SITE]))
    files = {'capsule.json': json.dumps(manifest), 'server.js': """export default { async fetch(r, env) {
        const path = new URL(r.url).pathname;
        const api = env.UNUM;
        if(path==='/api/service') return Response.json(await api.call('mcp__open__add',{a:4,b:8}));
        if(path==='/api/search') return Response.json(await api.search({query:'notes'}));
        if(path==='/api/net') return Response.json(await fetch('https://127.0.0.1/'));
        if(path==='/api/create') return Response.json(await api.call('notes_write',{title:'Capsule test',content:'owner-only'}));
        if(path==='/api/delete') return Response.json(await api.call('notes_delete',await r.json()));
        if(path==='/api/read') return Response.json((await api.call('notes_read',await r.json())).title);
        if(path==='/api/blocked') return Response.json(await api.call('env_exec',{}));
        if(path==='/api/nested') return Response.json(await api.call('capsule__count__relay',{}));
        if(path==='/api/mutate') return Response.json(await api.call('capsule__count__mutate',{}));
        if(path==='/api/bad') return Response.json(await api.call('capsule__count__current',{extra:true}));
        return Response.json(await api.call('capsule__count__current',{}));
    }}""", 'public/app.html':'<main></main>', 'public/app.js':'', 'public/app.css':''}
    source = dict(format='unum-capsule-v1', title='Permissions', files=files)
    initial = (await c.post(capsules+'/-/import',headers=h,json=source)).raise_for_status().json()
    capsule = capsules+'/'+initial['id']
    permissions = capsule+'/permissions'
    check(initial['browser'] and initial['internet'] and not initial['personal_data'] and 'agent_tools' not in initial,
          'Auto enables the view and internet without blanket personal access')
    check('browser_allowed' not in initial and initial['run_allowed'], 'Run is the only view execution rule')
    run_rule = 'capsule:run:' + initial['id']
    async def summary():
        return next(v for v in (await c.get(library,headers=h)).json() if v['id']==initial['id'])
    async def bundle_status(revision):
        return (await c.get(capsule+'/browser',headers=h,params=dict(revision=revision))).status_code
    check(await bundle_status(1)==200, 'Auto opens the imported view without granting a new revision')
    access_url = capsule+'/access'
    async def restrict(decision):
        access = (await c.get(access_url,headers=h)).raise_for_status().json()
        check(set(access['tools'])==set(declared) and access['network']=={SITE:'inherit'},
              'only declared tools and the exact fixture origin can receive access')
        access['tools'].update({tool:decision, 'notes_read':decision})
        (await c.put(access_url,headers=h,json=access)).raise_for_status()
    async def change(rev,**kw):
        return (await c.put(permissions,headers=h,json=dict(revision=rev,**kw))).status_code
    async def run(rev,path='current',data=None,generation=0):
        req=dict(method='GET',path='/api/'+path)
        if data is not None:
            req.update(method='POST',body=json.dumps(data),content_type='application/json')
        return await c.post(capsule+('/http' if rev==1 else '/browser'),headers=h,json=dict(revision=rev,generation=generation,request=req))
    def value(r):
        return json.loads(r.raise_for_status().json()['response']['body'])
    check((await c.put(permissions,json=dict(revision=1,personal_data=True))).status_code==401,'personal grant owner only')
    await restrict('deny')
    await save('auto', {run_rule: 'ask'})
    check((await summary())['internet'] and await bundle_status(1)==400, 'switching to Run Ask finds no stored consent from Auto')
    check((await run(1)).status_code==400 and value(await run(1,'search'))=={'matches':[]},
          'denied tools cannot run or appear in backend search')
    await restrict('inherit')
    check(await change(1,capsule_tool=tool)==422,'old capsule grant cannot escalate')
    check(await change(1,browser=True)==204 and await change(1)==409,'execution consent applies to one source revision')
    check((await c.post(capsule+'/browser',json=dict(revision=2,request=dict(method='GET',path='/api/current')))).status_code==401,'no anonymous bridge')
    async def external(rev,method='GET',path=SITE+'/lines',**extras):
        req=dict(method=method,path=path,**extras)
        return await c.post(capsule+'/browser',headers=h,json=dict(revision=rev,generation=0,request=req))
    check((await external(2,path='https://127.0.0.1/')).status_code==400,
          'frontend rejects undeclared loopback before transport')
    response = (await external(2)).raise_for_status().json()['response']
    check(response['status']==200 and 'Line 2' in response['body'], 'frontend GET reaches only the declared fixture origin')
    check((await external(2,'POST')).status_code==400 and (await external(2,body='anything')).status_code==400,'frontend internet is GET only')
    await save('auto', {run_rule: 'deny'})
    check(not (await summary())['internet'] and (await external(2)).status_code==400,'Run Block revokes public requests')
    await save('auto',{'fetch':'deny'})
    check(await bundle_status(2)==200 and (await summary())['internet'] and (await external(2)).status_code==400,
          'fetch denial blocks public requests independently of JavaScript')
    await save('auto',{})
    check(value(await run(2))==2, 'backend reads live capsule')
    check('notes_read' in [m['name'] for m in value(await run(2,'search'))['matches']], 'backend can search authorized names')
    for path in ['blocked','nested','bad','net','mutate','create']:
        check((await run(2,path)).status_code==400,'reject restricted operation or GET write '+path)
    preview = dict(files=files,requests=[dict(method='GET',path='/api/current')])
    _, events = await chat(token,script(call('capsule_preview',preview),'@say done'))
    check('error:' in outputs(events) and 'responses' not in outputs(events), 'preview cannot call live capsule')
    for name, decision in ((tool,'deny'),('runtime_run','deny')):
        await save('auto', {name:decision})
        check((await run(2)).status_code==400, 'recheck '+name+' policy at invocation')
    await save('auto', {})
    check(value(await run(2,'mutate',{}))==99 and value(await run(2,generation=1))==99,'POST updates capsule storage')
    concurrent = await asyncio.gather(run(2,'create',{},1), run(2,'create',{},1))
    check(sorted(r.status_code for r in concurrent)==[200,409], 'one concurrent personal write wins')
    note = value(next(r for r in concurrent if r.status_code==200))
    created = (await c.post(BASE+'/api/notes/search',headers=h,json={'query':'Capsule test'})).raise_for_status().json()['results']
    check([n['id'] for n in created]==[note['id']], 'concurrent submission creates exactly one personal note')
    check(value(await run(2,'read',note,2))=='Capsule test','only selected title returned by backend')
    check(value(await run(2,'delete',note,3)) is True,'revision guarded note deletion')
    check((await run(2,'service',generation=4)).status_code==400,'GET cannot trigger MCP')
    check('12' in str(value(await run(2,'service',{},4))), 'POST calls authorized mock remote service')
    await restrict('deny')
    check((await run(2,generation=5)).status_code==400 and value(await run(2,'search',generation=5))=={'matches':[]},
          'access revocation applies to calls and search on the open bridge')
    await restrict('inherit')
    # No installed permissions, source changes or storage should enter a capture.
    before = await summary()
    check(before['revision']==2 and before['browser'], 'policy changes preserve source consent')
    changes={'public/app.html':'<main id="result"></main>', 'public/app.css':'main{width:500px}',
             'public/app.js':"console.error('probe-error');fetch('/api/current').then(r=>document.querySelector('main').textContent='blocked '+r.status)"}
    capture=execute('capsule_capture',dict(capsule=initial['id'],revision=before['revision'],changes=changes,
                                      viewports=['mobile','tablet','desktop'],theme='dark'))
    saved_capture=execute('capsule_capture',dict(capsule=initial['id'],revision=2))
    draft_capture=execute('capsule_capture',dict(files={**files,**changes}))
    await save('auto', {run_rule: 'deny'})
    _, blocked=await chat(token,script(saved_capture,'@say blocked'))
    check(await bundle_status(2)==400 and not requests(blocked) and outputs(blocked)
          and not any(e['type']=='assistant_attachment' for e in blocked),
          'Run Block overrides prior consent for the view and capture')
    await save('auto', {'capsule:run':'auto'})
    for command, count in [(saved_capture,1), (capture,3), (draft_capture,1)]:
        _, automatic=await chat(token,script(command,'@say images={{images}}'))
        check(not requests(automatic) and answer(automatic)==f'images={count}'
              and sum(e['type']=='assistant_attachment' for e in automatic)==count,
              'inherited global Auto captures saved, edited and unsaved source without approval')
    await save('auto', {run_rule:'ask'})
    # Compare effective access under the same policy on both sides of capture.
    before = await summary()
    check(before['browser'] and await bundle_status(2)==200, 'Run Ask honors earlier consent for unchanged source')
    _, declined=await chat(token,script(capture,'@say dismissed'))
    check(len(requests(declined))==1 and not any(e['type']=='assistant_attachment' for e in declined),
          'dismissed capture creates no images')
    _, ev=await chat(token,script(capture,'@say images={{images}}'),on_request=lambda _: {'type':'approve'})
    shots=[e['file'] for e in ev if e['type']=='assistant_attachment']
    check([e['request']['tool'] for e in ev if e['type']=='request']==['capsule_capture'], 'Run Ask prompts once for the modified draft despite saved consent')
    review=requests(ev)[0]['arguments']['review']
    check(review==dict(title='Permissions',before=files,after={**files,**changes},comparison=True), 'capture review shows the exact temporary source without storage')
    check([(x['width'],x['height']) for x in shots]==[(390,844),(768,1024),(1440,900)] and answer(ev)=='images=3',
          'viewport JPEGs reach both chat and mock multimodal model')
    if shots:
        views=json.loads(outputs(ev))['untrusted_diagnostics']
        check([d['overflowX'] for d in views]==[True,False,False] and all(d['dark'] and 'probe-error' in d['errors'] for d in views),
              'capture reports responsive overflow and console errors')
        check(all(d['api'][0]['status']==500 and 'blocked 500' in d['text'] for d in views), 'capture cannot use live tools')
    else:
        check(False,'capture failed: '+outputs(ev)[:180])
    check(before==await summary(), 'temporary capture leaves Capsule untouched')
    # Actions run in the isolated frame, not the real browser or the saved DB.
    fixture={'server.js':"export default {async fetch(r,e){if(r.method==='POST')await e.storage.set('item',await r.text());return Response.json({item:await e.storage.get('item')??'empty'})}}",
        'public/app.html':'<form><input id="q"><select id="mode"><option>A</option><option>B</option></select><button id="go">Go</button></form><p id="out"></p><input id="secret" type="password">',
        'public/app.js':"document.querySelector('form').onsubmit=async e=>{e.preventDefault();const r=await fetch('/api/add',{method:'POST',body:document.querySelector('#mode').value+document.querySelector('#q').value});document.querySelector('#out').textContent=(await r.json()).item}",
        'public/app.css':'body{color:black}'}
    saved=(await c.post(capsules+'/-/import',headers=h,json=dict(format='unum-capsule-v1',title='Actions',files=fixture))).raise_for_status().json()
    edit=dict(capsule=saved['id'],revision=1,edits=[dict(path='public/app.html',oldText='>Go<',newText='>추가<')])
    actions=[{'fill':'#q','value':'한글'}, {'select':'#mode','value':'B'}, {'click':'#go'}, {'expectText':'#out','value':'B한글'}]
    async def simulate(steps):
        _, result=await chat(token,script(execute('capsule_capture',dict(edit,actions=steps)),'@say done'),on_request=lambda _: {'type':'approve'})
        return json.loads(outputs(result))['untrusted_diagnostics'][0]
    ui=await simulate(actions)
    check(ui['actionsOk'] and '추가' in ui['text'] and ui['api']==[dict(method='POST',path='/api/add',status=200)],'temporary edit, fill, select, click, assertion and backend round trip')
    failed=await simulate([{'click':'input,button'}, {'click':'#go'}])
    check(not failed['actionsOk'] and len(failed['actions'])==1 and not failed['api'], 'ambiguous selector stops before any action')
    blocked=await simulate([{'fill':'#secret','value':'synthetic'},{'click':'#go'}])
    check(not blocked['actionsOk'] and not blocked['api'] and blocked['actions'][0]['error']=='unsupported control','no password field input')
    base=capsules+'/'+saved['id']
    check((await c.get(base+'/source?revision=1',headers=h)).json()['files']==fixture, 'capture does not commit edits')
    await save('auto', {'capsule_save':'ask','capsule_read':'ask','capsule:run':'ask'})
    _, result=await chat(token,script(execute('capsule_save',edit),'@say done'),on_request=lambda _: {'type':'approve'})
    check(len(requests(result)) == 1 and not json.loads(outputs(result))['browser'], 'explicit Ask requires approval without granting browser access')
    check(json.loads(outputs(result))['revision']==2 and '추가' in (await c.get(base+'/source?revision=2',headers=h)).json()['files']['public/app.html'],'same edit saves once without resending the title')
    live=(await c.post(base+'/http',headers=h,json=dict(revision=2,request=dict(method='GET',path='/api/add')))).json()
    check(live['generation']==0 and json.loads(live['response']['body'])['item']=='empty','interaction writes stay in preview')
    await save('ask', {})
    run_saved=script(execute('runtime_run',dict(capsule='count',tool='current',summary='Check count')),'@say done')
    _, ev=await chat(token,run_saved)
    card=requests(ev)[0]['arguments']
    check(card['summary']=='Check count' and not card['review']['comparison'] and 'capsule.json' in card['review']['after'] and
          'storage' not in card and 'db_image' not in card and 'modules' not in card, 'runtime review contains source only, not private state')
    await save('ask', {'capsule_read':'deny'})
    _, ev=await chat(token,run_saved)
    card=requests(ev)[0]['arguments']
    check('review' not in card and 'modules' not in card and 'code' not in card['script'], 'runtime review respects source denial')
    await save('auto', {})
    check((await c.post(capsule_url+"/reset",headers=h)).is_success and (await c.get(capsule_url,headers=h)).json()["stored_keys"]==0,"reset capsule data")
    check((await c.delete(capsule_url,headers=h)).is_success and "count" not in (await c.get(BASE+"/api/capsules",headers=h)).json(),"uninstall capsule")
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
    _, ev = await chat(token, live, on_request=lambda _: {'type':'approve'})
    check(len(requests(ev)) == 1 and '"result":42' in outputs(ev), 'explicit Ask applies to runtime grants')
    await save('auto', {'runtime_run': 'ask', 'file_send': 'deny'})
    _, ev = await chat(token, live)
    check(not requests(ev) and not any(e['type']=='assistant_attachment' for e in ev)
          and '"result":42' not in outputs(ev) and 'INVALID_ARGUMENTS' in outputs(ev)
          and 'additionalProperties' in outputs(ev),
          'denied grant blocks execution before asking')
    (await c.delete(f'{BASE}/api/files/{sent_id}', headers=h)).raise_for_status()
    nested = script(execute('runtime_run', {'calls':['env_list'], 'code':"return (await tools.call('env_list')).length"}), '@say done')
    await save('auto', {'env_list':'ask'})
    _, ev = await chat(token, nested, on_request=lambda _: {'type':'deny'})
    check(len(requests(ev)) == 1 and '"result":' not in outputs(ev), 'nested Ask respects denial')
    await save('auto', {'env_list':'deny'})
    _, ev = await chat(token, nested)
    check(calls(ev)==['runtime_run'] and 'TOOL_NOT_FOUND' in outputs(ev), 'code cannot access a denied tool')
    await save('auto', {'env_exec': 'deny'})
    _, ev = await chat(token, write)
    check('does not allow' in outputs(ev), 'deny overrides Auto')
    await save('smart', {})
    project = dict(capsule='permission-chain')
    def write_js(n):
        return execute('capsule_write',dict(project,path='demo.js',content=f'export default ()=>{n}'))
    cid, ev = await chat(token,script(execute('capsule_create',project),write_js(1),write_js(2),'@say done'))
    check(not requests(ev) and '"revision":3' in outputs(ev), 'Smart creates and populates new capsule without questions')
    _, ev = await chat(token,script(write_js(3),write_js(4),execute('capsule_delete_file',dict(project,path='demo.js')),'@say done'),cid,on_request=lambda _: {'type':'approve'})
    check([r['tool'] for r in requests(ev)]==['capsule_write','capsule_delete_file'] and '"revision":6' in outputs(ev), 'Smart shares edit consent for one turn, never deletion')
    first, removal = [req['arguments'] for req in requests(ev)]
    check(first['follow_up_edits'] and 'follow_up_edits' not in removal and first['revision']==3 and first['review']['before']['demo.js'].endswith('=>2') and first['review']['after']['demo.js'].endswith('=>3') and
          removal['revision']==5 and removal['review']['before']['demo.js'].endswith('=>4') and 'demo.js' not in removal['review']['after'], 'write and deletion pinned to actual revisions')
    await save('ask', {})
    _, ev=await chat(token,script(execute('capsule_create',dict(capsule='review-new',summary='새 자동화')),'@say done'))
    card=requests(ev)[0]['arguments']
    check(card['summary']=='새 자동화' and card['review']==dict(title='review-new',before={},after={'capsule.json':'{"tools":{}}'},comparison=False), 'approval purpose is display only, create includes initial manifest')
    edit=dict(project,path='capsule.json',oldText='tools',newText='handlers')
    _, ev=await chat(token,script(execute('capsule_edit',edit),'@say done'))
    review=requests(ev)[0]['arguments']['review']
    check(review['comparison'] and review['before']=={'capsule.json':'{"tools":{}}'} and review['after']=={'capsule.json':'{"handlers":{}}'}, 'exact edit draft before consent')
    await save('ask', {'capsule_read':'deny'})
    _, ev=await chat(token,script(execute('capsule_edit',edit),'@say done'))
    check(requests(ev)[0]['arguments']==dict(edit,revision=6), 'blocked source not added to approval')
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


async def shared_capsule_checks(c, h, invoke):
    root = BASE + '/api/capsules'
    url = root + '/shared'
    tool = 'capsule__shared__exchange'
    manifest = dict(database=True, tools=dict(exchange=dict(entry='exchange.js', description='Exchange values',
                                             inputSchema={'type':'object'})))
    files = {
        'capsule.json': json.dumps(manifest),
        'public/app.html': '<main></main>',
        'public/app.css': 'main{display:block}',
        'public/app.js': "fetch('/api/state').then(r=>r.text()).then(t=>document.querySelector('main').textContent=t)",
        'server.js': """export default { async fetch(r, {db, storage}) {
            if (r.method === 'POST' && new URL(r.url).pathname === '/api/setup') {
                await db.migrate(1, 'CREATE TABLE tally(n integer)');
                return Response.json(true);
            }
            if (r.method === 'POST') {
                await db.execute('INSERT INTO tally VALUES (7)');
                await storage.set('label', 'web');
            }
            const row = await db.one('SELECT n FROM tally');
            return Response.json([row.n, await storage.get('label')]);
        }}""",
        'exchange.js': """export default async (_, {db, storage}) => {
            const row = await db.one('SELECT n FROM tally');
            const label = await storage.get('label');
            await db.execute('UPDATE tally SET n = n + 1');
            await storage.set('label', 'agent');
            return [row.n, label];
        }""",
    }
    saved = json.loads(await invoke('capsule_save', dict(capsule='shared', title='Shared', revision=0, files=files)))
    check(saved['id']=='shared' and saved['revision']==1, 'save combined web and tool capsule')

    async def exposure():
        rows = (await c.get(root+'/-/library', headers=h)).raise_for_status().json()
        row = next(r for r in rows if r['id']=='shared')
        check(row['has_view'] and row['tools']==['exchange'] and 'agent_tools' not in row,
              'combined capsule declares tools without a separate grant')
        search = json.loads(await invoke('tool_search', dict(names=[tool])))
        check([m['name'] for m in search['matches']]==[tool], 'combined capsule exposes its declared tool')
        return row

    async def web(method, revision, generation=None, path='/api/state'):
        body = dict(revision=revision, generation=generation, request=dict(method=method, path=path))
        response = (await c.post(url+'/http', headers=h, json=body)).raise_for_status().json()
        return json.loads(response['response']['body'])

    row = await exposure()
    revision = row['revision']
    check(not row['personal_data'], 'tool exposure grants no personal access')
    check('capsule_save' in await invoke('capsule_write',dict(capsule='shared',path='server.js',content='x')), 'no view changes through automation writes')
    check(await web('POST', revision, 0, '/api/setup') is True, 'migrate shared database separately')
    check(await web('POST', revision, 1)==[7,'web'], 'web writes SQL and KV before agent access')
    result = json.loads(await invoke('tool_execute', dict(name=tool, arguments={})))
    check(result['result']==[7,'web'], 'agent tool reads web SQL and KV without backend grants')
    check(await web('GET', revision)==[8,'agent'], 'web reads agent SQL and KV')
    stale=await c.post(url+'/http',headers=h,json=dict(revision=revision,generation=2,request=dict(method='POST',path='/api/state')))
    check(stale.status_code==409, 'tool writes invalidate stale web submissions')
    for enabled in (True, False):
        grant = dict(revision=revision, personal_data=enabled)
        check((await c.put(url+'/permissions', headers=h, json=grant)).status_code==204,
              f'legacy personal_data={enabled} request accepted')
        row = await exposure()
        revision = row['revision']
        access = (await c.get(url+'/access', headers=h)).raise_for_status().json()
        check(not row['personal_data'] and not access['tools'] and not access['credentials'] and
              not access['network'] and not access['profiles'] and not access['environments'],
              'legacy personal grant cannot authorize undeclared resources or hide a declared tool')


async def runtime_checks(c: httpx.AsyncClient, token: str, h: dict):
    skills = (await c.get(f"{BASE}/api/skills", headers=h)).json()
    system = {s["name"]: s["id"] for s in skills if s["source"] == "system"}
    check(len(system) == 5 and "capsule-development" in system, "five built-in skills")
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
    capsules = f'{BASE}/api/capsules'
    library = capsules + '/-/library'
    run_url = capsules + '/tally/run'
    check((await c.get(library)).status_code == 401, 'capsule list requires authentication')
    guide=await invoke('skill_read',dict(name='capsule-development'))
    check('references/storage.md' in guide and 'app.css' in guide and 'CREATE TABLE' not in guide,'compact Capsule guide')
    storage_guide = await invoke('skill_read',dict(name='capsule-development',file='references/storage.md'))
    check('env.db.migrate' in storage_guide and 'CREATE TABLE' in storage_guide, 'Capsule SQL reference available separately')
    check('env.storage.set' in await invoke('capsule_preview',dict(code='export default async (_,ctx)=>ctx.storage.put(1,2)')), 'unsupported KV operation gives a useful error')
    code = ("export default async (fields,ctx)=>{let n=await ctx.storage.get('n')??0;"
            "if(fields.add)await ctx.storage.set('n',++n);return '<p>'+n+'</p>'}")
    source = dict(capsule='tally',title='Tally',revision=0,code=code)
    _, ev = await chat(token,script(execute('capsule_save',source),'@say done'),cid,on_request=lambda _: {'type':'approve'})
    check(not any(e['type']=='request' for e in ev) and 'revision' in outputs(ev), 'Smart creates capsule without asking')
    initial = dict(revision=1,fields={})
    check((await c.post(run_url,json=initial)).status_code==401,'capsule requires auth')
    check((await c.post(run_url,headers=h,json=initial)).json()['html']=='<p>0</p>','empty tally on create')
    submit = dict(revision=1,generation=0,fields={'add':'1'})
    check((await c.post(run_url,headers=h,json=submit)).json()['html']=='<p>1</p>','capsule mutation')
    check((await c.post(run_url,headers=h,json=submit)).status_code==409,'stale capsule submission')
    check((await c.post(run_url,headers=h,json=initial)).json()['html']=='<p>1</p>','persistent capsule state')
    sql_files = {
        'capsule.json': json.dumps(dict(database=True, tools={})),
        'server.js': """export default { async fetch(request, {db, storage}) {
            const f = request.method === 'POST' ? await request.json() : {};
            const html = text => new Response('<p>'+text+'</p>', {headers:{'content-type':'text/html'}});
            if (f.setup) {
                await db.migrate(1, 'CREATE TABLE entries(title text not null)');
                return html('ready');
            }
            if (f.add) {
                if (db) await db.execute('INSERT INTO entries VALUES ($1)', [f.add]);
                else await storage.set('previewCount', (await storage.get('previewCount') ?? 0) + 1);
                await storage.set('last', f.add);
                if (f.fail) {
                    try { await db.query('SELECT * FROM missing_table'); } catch {}
                    return html('unexpected success');
                }
            }
            const last = await storage.get('last');
            const n = db ? (await db.one('SELECT count(*) AS n FROM entries')).n
                         : await storage.get('previewCount') ?? 0;
            return html(n+':'+(last??'-'));
        }}""",
    }
    expense_code = (Path(__file__).resolve().parents[1]/'examples/pods/expenses.js').read_text(encoding='utf-8')
    steps = [dict(action='add',item='<Bus>',amount='1200'),dict(action='add',item='Lunch',amount='5000'),{}]
    expense_out = await invoke('capsule_preview',dict(code=expense_code,steps=steps))
    check('6200' in expense_out and '&lt;Bus&gt;' in expense_out and '<Bus>' not in expense_out, 'example capsule adds and escapes expenses')
    sql_url = capsules + '/ledger/run'
    preview = dict(files=sql_files,steps=[{'add':"O'Neil"}, {}, {'add':'B'}])
    out = await invoke('capsule_preview',preview)
    check(all(s in out for s in ['0:-',"1:O'Neil",'2:B']), 'capsule preview uses private KV across steps without installed SQL')
    check('revision' in await invoke('capsule_save',dict(capsule='ledger',title='Ledger',revision=0,files=sql_files)), 'save SQL capsule')
    async def ledger(data):
        return await c.post(sql_url,headers=h,json=data)
    migrated = (await ledger(dict(submit,fields={'setup':'1'}))).raise_for_status().json()
    check(migrated==dict(revision=1,generation=1,html='<p>ready</p>'), 'ledger schema installed separately')
    check((await ledger(initial)).json()['html']=='<p>0:-</p>', 'preview state is discarded')
    insert = dict(submit,generation=1,fields={'add':'A'})
    r1,r2 = await asyncio.gather(ledger(insert),ledger(insert))
    # The loser can hit the PostgreSQL transaction fence (400) or a stale snapshot (409).
    check(sorted([r1.status_code,r2.status_code]) in ([200,400],[200,409]), 'only one concurrent capsule update commits')
    check((await ledger(insert)).status_code==409, 'stale ledger generation is rejected before execution')
    broken = dict(submit,generation=2,fields={'add':'B','fail':'yes'})
    check((await ledger(broken)).status_code==400, 'caught SQL error aborts submission')
    check((await ledger(initial)).json()==dict(revision=1,generation=2,html='<p>1:A</p>'), 'SQL and KV rolled back together')
    check((await ledger(dict(insert,generation=2))).json()['html']=='<p>2:A</p>', 'next generation commits')
    check('0:-' in await invoke('capsule_preview',dict(files=sql_files)), 'preview cannot read saved DB')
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
    out = await invoke('capsule_preview',dict(files=files,requests=[get,post,get]))
    check('responses' in out and 'Lunch' in out and '8500' in out,'multi-file preview routes JSON')
    form = dict(action='add',item='Bus',amount='1200')
    out = await invoke('capsule_preview',dict(files=files,steps=[form,{}]))
    check('views' in out and '1200' in out and 'Bus' in out and 'Lunch' not in out,'independent multi-file form preview')
    check('revision' in await invoke('capsule_save',dict(capsule='book',revision=0,title='Book',files=files)), 'save multi-file project')
    check('lib/expenses.js' in await invoke('capsule_read',dict(capsule='book')), 'read all project files')
    listing=json.loads(await invoke('capsule_read',dict(capsule='book',list=True)))
    check(listing['sizes']['public/app.html']==len(assets['html'].encode()) and 'files' not in listing,'capsule file index without source')
    chunk=json.loads(await invoke('capsule_read',dict(capsule='book',revision=1,path='public/app.html',offset=2,limit=4)))
    check(chunk['content']==assets['html'][2:6] and chunk['next_offset']==6,'read a single Capsule file range')
    url=capsules+'/book/http'
    def wrapped(request, generation=None, revision=1):
        return dict(request=request,revision=revision,generation=generation)
    async def dispatch(request, generation=None, revision=1):
        return await c.post(url,headers=h,json=wrapped(request,generation,revision))
    check((await c.post(url,json=wrapped(get))).status_code==401, 'capsule handler requires owner session')
    check((await dispatch(dict(get,headers={'authorization':'ignored'}))).status_code==422,'no caller headers in virtual request')
    check((await dispatch(dict(get,path='https://example.invalid/'))).status_code==400,'reject nonlocal capsule request')
    check((await dispatch(post)).status_code==400,'HTTP writes require generation')
    async def setup_book(base):
        # The first write binds a private store. Migrations cannot share a request with DML.
        result = (await c.post(base+'/run',headers=h,json=dict(
            revision=1,generation=0,fields={'action':'setup'}))).raise_for_status().json()
        check(result['revision']==1 and result['generation']==1, 'ledger migration commits once')
    await setup_book(capsules+'/book')
    check((await dispatch(get)).json()['response']['body']=='{"total":0,"items":[]}', 'preview never seeds real SQL data')
    asset=await dispatch(dict(get,path='/theme.css?v=1'))
    check(asset.headers['content-type'].startswith('application/json') and asset.json()['response']['body']==files['public/theme.css'], 'static text never served as active content')
    check((await dispatch(dict(get,path='/server.js'))).json()['response']['status']==404,'server source is not a public asset')
    result=(await dispatch(post,1)).json()
    check(result['generation']==2 and json.loads(result['response']['body'])['total']==8500, 'authenticated HTTP write')
    check((await dispatch(post,1)).status_code==409, 'HTTP generation conflict')
    rendered=(await c.post(capsules+'/book/run',headers=h,json=dict(revision=1,generation=2,fields=form))).json()
    check('9700' in rendered['html'] and 'Lunch' in rendered['html'], 'native form sees API data through template')
    check(json.loads((await dispatch(get)).json()['response']['body'])['total']==9700, 'API sees native form writes')
    bridge = capsules+'/book/browser'
    permissions = capsules+'/book/permissions'
    async def bundle(revision):
        return await c.get(bridge,headers=h,params={'revision':revision})
    async def browser_request(request, revision, generation=None):
        return await c.post(bridge,headers=h,json=wrapped(request,generation,revision))
    async def book_summary():
        return next(p for p in (await c.get(library,headers=h)).json() if p['id']=='book')
    summary = await book_summary()
    check(summary['has_view'] is True and summary['tools']==[] and 'agent_tools' not in summary, 'view-only capsule')
    check(summary['has_browser'] and not summary['browser'], 'Run Ask waits for source consent')
    check((await c.get(bridge+'?revision=1')).status_code==401 and
          (await c.post(bridge,json=wrapped(get))).status_code==401, 'browser endpoints require owner')
    check((await bundle(1)).status_code==400 and (await browser_request(get,1)).status_code==400,
          'no browser access without explicit consent')
    consent = dict(revision=1,browser=True)
    check((await c.put(permissions,headers=h,json=consent)).status_code==204, 'grant browser access')
    check((await book_summary())['browser'] and (await bundle(1)).status_code==409, 'grant updates revision')
    page = await bundle(2)
    public={k[7:]:v for k,v in files.items() if k.startswith('public/') and k.endswith(('.js','.css')) and k not in ('public/app.js','public/app.css')}
    check(page.json()==dict(revision=2,generation=3,assets=public,**assets) and page.headers.get('cache-control')=='no-store',
          'only exact browser files in uncached JSON')
    for path in ['/theme.css','//api/expenses','/api/../server.js','/api/%2e%2e/app.js','https://example.invalid/']:
        check((await browser_request(dict(get,path=path),2)).status_code==400, 'reject browser path '+path)
    check((await browser_request(dict(get,headers={'cookie':'ignored'}),2)).status_code==422,
          'browser cannot supply headers')
    check((await browser_request(get,1)).status_code==409, 'stale browser request')
    check(json.loads((await browser_request(get,2)).json()['response']['body'])['total']==9700,
          'browser reads shared Capsule state')
    result = (await browser_request(post,2,3)).json()
    check(result['generation']==4 and json.loads(result['response']['body'])['total']==18200,
          'browser commits virtual POST')
    check((await browser_request(post,2,3)).status_code==409, 'stale browser write')
    original_files=files.copy()
    files['server.js']=("export default {async fetch(r,env){if(r.method==='POST'){await env.storage.set('x',1);"
        "return new Response('failed',{status:400})}return Response.json({x:await env.storage.get('x')??0,"
        "q:new URL(r.url).searchParams.get('q'),auth:r.headers.get('authorization')},{headers:{'set-cookie':'ignored'}})}}")
    changes={'server.js':files['server.js'],'public/theme.css':None,'public/lib/new.js':'// new'}
    files.pop('public/theme.css')
    files['public/lib/new.js']='// new'
    _, updated=await chat(token,script(execute('capsule_save',dict(capsule='book',revision=2,title='Book',changes=changes,summary='Update ledger')),'@say done'),cid,on_request=lambda _: {'type':'approve_capsule'})
    card=next(e['request']['arguments'] for e in updated if e['type']=='request')
    check(card['summary']=='Update ledger' and card['review']==dict(before=original_files,after=files,title='Book',comparison=True), 'approval matches entire applied source including removals')
    check('revision' in outputs(updated), 'atomic partial multi-file update with execution consent')
    check((await book_summary())['browser'] and (await bundle(2)).status_code==409 and
          (await bundle(3)).status_code==200, 'save includes execution consent but old bridge is stale')
    failed=(await dispatch(post,4,3)).json()
    check(failed['generation']==4 and failed['response']['status']==400,'non-success POST discarded')
    clean=await dispatch(dict(get,path='/?q=abc+def'),4,3)
    check(json.loads(clean.json()['response']['body'])=={'x':0,'q':'abc def','auth':None} and 'set-cookie' not in clean.headers, 'no auth forwarding or response cookie propagation')
    check((await c.put(permissions,headers=h,json=dict(consent,revision=3))).status_code==204, 'reapprove edited Capsule')
    guest = await browser_request(dict(get,path='/api/check?q=abc+def'),4)
    check(guest.json()['response']==clean.json()['response'] and 'set-cookie' not in guest.headers,
          'browser sees no credentials and cannot set cookies')
    check((await c.put(permissions,headers=h,json=dict(revision=4,personal_data=False))).status_code==204 and
          (await browser_request(get,4)).status_code==409 and (await bundle(5)).status_code==200,
          'other grants preserve execution consent but invalidate old bridge')
    book = capsules + '/book'
    manage = book + '/manage'
    restore = dict(op='restore', revision=5, generation=4, source_revision=2)
    check((await c.get(book+'/history')).status_code == 401 and
          (await c.get(book+'/source?revision=2')).status_code == 401 and
          (await c.post(manage,json=restore)).status_code == 401, 'Capsule management requires owner')
    history = await c.get(book+'/history',headers=h)
    check(history.headers.get('cache-control')=='no-store' and history.json()==[
        dict(revision=n,title='Book') for n in (5,2)], 'only code revisions in private history')
    old = await c.get(book+'/source?revision=2',headers=h)
    check(old.headers.get('cache-control')=='no-store' and set(old.json())=={'id','title','revision','files'}
          and old.json()['files']['server.js']!=files['server.js'], 'source has no grants, DB or KV')
    check((await c.post(manage,headers=h,json=dict(restore,generation=3))).status_code==409,
          'restore checks generation')
    check((await c.put(permissions,headers=h,json=dict(consent,revision=5))).status_code==204,
          'grant browser before restore')
    check((await c.post(manage,headers=h,json=restore)).status_code==409, 'restore checks revision')
    approved_headers={**h,'x-unum-capsule-execution':'allow'}
    restored = (await c.post(manage,headers=approved_headers,json=dict(restore,revision=6))).json()
    check(restored['revision']==7 and restored['generation']==4 and restored['browser'] and
          not restored['personal_data'] and (await bundle(7)).status_code==200 and
          json.loads((await dispatch(get,4,7)).json()['response']['body'])['total']==18200,
          'restore retains data and resets optional grants while accepting execution')
    check((await c.get(book+'/source?revision=6',headers=h)).json()['files']==files,
          'restore archives displaced source')
    rename = dict(op='rename',revision=7,generation=4,title='Renamed')
    renamed = (await c.post(manage,headers=h,json=rename)).json()
    check(renamed==dict(restored,title='Renamed',revision=8), 'rename preserves generation')
    duplicate = dict(op='duplicate',revision=8,generation=4,title='Copy')
    copy = (await c.post(manage,headers=h,json=duplicate)).json()
    portable = dict(format='unum-capsule-v1',title='Export',files=old.json()['files'])
    check((await c.post(capsules+'/-/import',json=portable)).status_code==401, 'import requires owner')
    for key in ['storage','db_image','credentials','grants','browser','internet','personal_data','agent_tools','id','revision']:
        check((await c.post(capsules+'/-/import',headers=h,json={**portable,key:True})).status_code==422,
              'import rejects '+key)
    invalid = dict(portable,files={'server.js':'x','../bad.js':'x'})
    check((await c.post(capsules+'/-/import',headers=h,json=invalid)).status_code==400, 'import validates paths')
    imported = (await c.post(capsules+'/-/import',headers=approved_headers,json=portable)).json()
    check(len({'book',copy['id'],imported['id']})==3, 'duplicate and import allocate independent ids')
    for fresh in (copy,imported):
        base = capsules+'/'+fresh['id']
        check(fresh['generation']==0 and fresh['revision']==1 and fresh['browser']==(fresh is imported) and
              not fresh['personal_data'] and
              (await c.get(base+'/source?revision=1',headers=h)).json()['files']==portable['files'],
              'fresh private source copy')
        await setup_book(base)
        response = (await c.post(base+'/http',headers=h,json=wrapped(get))).json()['response']
        check(json.loads(response['body'])['total']==0, 'live SQL not copied')
        delete = dict(op='delete',revision=1,generation=1)
        check((await c.post(base+'/manage',headers=h,json=dict(delete,generation=2))).status_code==409 and
              (await c.post(base+'/manage',headers=h,json=delete)).status_code==204 and
              (await c.get(base+'/source?revision=1',headers=h)).is_error, 'guarded delete removes source')
    await shared_capsule_checks(c, h, invoke)
    program = "const a=await tools.call('env_list');return a.map(x=>x.name).join(',')"
    fixture = {'code':program, 'calls':['env_list'], 'tool_results':{'env_list':[[{'name':'mock-host'}]]}}
    _, ev = await chat(token,script(execute('dry_run',fixture),'@say done'),cid)
    check(calls(ev)==['dry_run'] and 'mock-host' in outputs(ev), 'code tests use only mock tool queues')
    check('Missing tool fixture' in await invoke('dry_run',{'code':program}), 'missing fixture fails closed')
    check('undeclared tool' in await invoke('runtime_run',{'code':program}), 'code requires exact target grants')
    check('not callable' in await invoke('runtime_run',{'calls':['tool_execute'],'code':'return 1'}),'code cannot nest tool wrappers')
    check('This operation made too many tool calls.' in await invoke('runtime_run',
        {'code':"for(let i=0;i<257;i++) await tools.search({names:['notes_search']})"}),
        'code searches allow 256 calls and show a concise error for the next one')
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
        "export async function current(_, {storage}) {return storage.get('n')} "
        "export async function mutate(_, {storage}) {await storage.set('n',99);return 99}")
    await write('relay.js', "export default async (_,ctx)=> (await ctx.tools.call('env_list')).map(e=>e.name); export async function loop(_,ctx){return ctx.tools.call('capsule__count__loop')}")
    await write('projection.js', "export default (_,ctx)=>ctx.tools.call('browser_snapshot',{profile:'"+IDS[PROFILE]+"',document:true})")
    await write('outline.js', "export default (_,ctx)=>ctx.tools.call('browser_snapshot',{profile:'"+IDS[PROFILE]+"',format:'dom'})")
    await write('tests.js', "test('count',()=>assert(result===1))")
    base=dict(entry='./tools/count.js',description='count',inputSchema={'type':'object'})
    await write('capsule.json',json.dumps(dict(tools={'inc':dict(base,read=[fid],write=['sample.txt'],tests='tests.js'),
        'current':{**base,'export':'current','inputSchema':{'type':'object','additionalProperties':False}},
        'mutate':{**base,'export':'mutate'}, 'other':{**base,'export':'current'}, 'denied':base,
        'reader':dict(base,read=[fid]), 'writer':dict(base,write=['sample.txt']),
        'net':dict(base,fetch=[dict(url='https://example.invalid/',methods=['GET'])]),
        'relay':dict(base,entry='relay.js',calls=['env_list']),
        'projection':dict(base,entry='projection.js',calls=['browser_snapshot']),
        'outline':dict(base,entry='outline.js',calls=['browser_snapshot']),
        'loop':{**base,'entry':'relay.js','export':'loop','calls':['capsule__count__loop']}})))
    check('"ok":true' in await invoke('capsule_validate',{'capsule':'count'}),'validate modules')
    count = next(row for row in (await c.get(library,headers=h)).json() if row['id']=='count')
    check(count['has_view'] is False and 'current' in count['tools'], 'library includes tool-only capsules')
    for names in ((await c.get(capsules,headers=h)).json(), json.loads(await invoke('capsule_list',{}))):
        check(isinstance(names,list) and 'count' in names and all(isinstance(n,str) for n in names),
              'capsule name lists remain string arrays')
    read = json.loads(await invoke('capsule_read',dict(capsule='count',path='lib.js')))
    check(read['content']=='export const inc = x => x + 1;' and 'revision' in read, 'read tool-only capsule file')
    dry = await invoke('dry_run', {'capsule':'count','tool':'inc','inputs':{fid:'mock'}})
    check('"ok":true' in dry and 'mock1' in dry, f"preview output and tests: {dry[:350]}")
    check((await c.get(file, headers=h)).text == "original", "dry run cannot commit files")
    check('"result":1' in await invoke('capsule__count__inc', {}), 'dry run cannot commit capsule state')
    check('"result":2' in await invoke('runtime_run', {'capsule':'count','tool':'inc'}), 'live capsule persists its state')
    check('"result":2' in await invoke('capsule__count__current', {}), 'tools share state')
    check(ENV in await invoke('runtime_run', {'calls':['capsule__count__relay'],'code':"return (await tools.call('capsule__count__relay')).result"}), 'inline code calls capsule with independent nested grants')
    check('bound profile alias' in await invoke('capsule__count__projection', {}), 'raw profile ID cannot authorize the detached document')
    check('bound profile alias' in await invoke('capsule__count__outline', {}), 'raw profile ID cannot authorize DOM outline')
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
    created_skill, ev = await chat(token, script(
        call("skill_write", {"name": "e2e-made", "description": "e2e test", "body": "hello"}), "@say {{system}}"))
    check("e2e-made: e2e test" not in answer(ev), "creating a skill keeps the current prefix fixed")
    _, nxt = await chat(token, script(call('skill_list'), '@say {{system}}'), created_skill)
    check('e2e-made: e2e test' in answer(nxt) and '[revision ' not in answer(nxt)
          and '[revision ' in outputs(nxt), 'new skill visible next turn; revisions only in explicit listing')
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
    _, prompt = await chat(token, '@say {{system}}', cid)
    check('mcp.open' not in answer(prompt) and 'Available catalog namespaces' not in answer(prompt),
          'live MCP inventory is not injected into the prefix')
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


async def harness_checks(c, token, h):
    probe = '@say {{schemas}} {{system}}'
    _, global_view = await chat(token, probe)
    base = answer(global_view)
    _, missing = await chat(token, script(call('env_exec', {'cmd':'pwd'}), '@say {{last}}'))
    check('Missing env' in answer(missing), 'global shell calls never guess a default environment')
    root = '/workspace/harness-test'
    approve = lambda _: {'type':'approve'}
    _, setup = await chat(token, script(call('env_exec', {'env':ENV,'cmd':f'mkdir -p {root} && echo FIRST-RULE > {root}/AGENTS.md'}), '@say ok'), on_request=approve)
    proj = (await c.post(f'{BASE}/api/projects',headers=h,json={'name':'Harness','env':ENV,'path':root})).raise_for_status().json()
    cid, initial = await chat(token,probe,project=proj['id'])
    check(answer(initial).partition('\n\nProject: ')[0].rstrip()==base.rstrip() and 'FIRST-RULE' in answer(initial),
          'project shares ordered tool schemas and global prompt, adding only project context')
    _, same = await chat(token,script(call('env_exec',{'cmd':'echo SECOND-RULE > AGENTS.md'}),probe),cid,on_request=approve)
    check(answer(same)==answer(initial), 'project instructions stay fixed across tool steps')
    _, changed = await chat(token,probe,cid)
    check('SECOND-RULE' in answer(changed) and 'FIRST-RULE' not in answer(changed), 'project instructions reload on next turn')
    (await c.delete(f"{BASE}/api/projects/{proj['id']}", headers=h)).raise_for_status()


def approve_origin(event):
    r = event['request']
    assert r['kind'] == 'approval' and r['tool'] == 'browser_open'
    assert r['arguments']['scope'] == 'task' and r['arguments']['origin'] == SITE
    return {'type': 'approve'}


async def browser_prefix_checks(token: str):
    # Compare the provider-visible schema digest and complete system text while
    # no concurrent fixture is changing global skills, policies or MCP tools.
    probe = '@say {{schemas}} {{tools}} {{system}}'
    cid, initial = await chat(token, probe)
    prefix = answer(initial)
    digest, names, system = prefix.split(' ', 2)
    check(len(digest) == 64 and 'browser_snapshot' in system and
          not any(name.startswith('browser_') for name in names.split(',')),
          'browser guidance is static and browser schemas stay in the catalog')
    for tool, args in [('browser_open', {'url': f'{SITE}/app'}),
                       ('browser_snapshot', {'format':'dom'}), ('browser_close', {})]:
        _, events = await chat(token, script(execute(tool, args), probe), cid, on_request=approve_origin)
        check(any(e['type']=='tool_result' and e['ok'] for e in events) and answer(events)==prefix,
              f'{tool} preserves system prompt and direct schemas')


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

    approved = []
    def sign_in(e):
        r = e["request"]
        if r['kind'] == 'approval':
            assert not r.get('remember_chat') and not r.get('remember_service')
            approved.append(r['tool'])
            return {'type':'approve'}
        seen.append(r)
        if r["kind"] == "credential":
            check(r["origins"] == [origin] and "purpose" not in r, "credential card names the sign-in site")
            check([f["name"] for f in r["fields"]] == ["username", "password"], "no seed requested")
            return {"type": "credential", "fields": {"username": "ada", "password": password}}
        if r["kind"] == "verification":
            check(set(r) == {"kind", "origin", "public_key"} and r["origin"] == origin,
                  "the code card carries only the origin and a key")
            codes.append(pyotp.TOTP(seed).now())
            box = SealedBox(PublicKey(bytes(r["public_key"])))
            return {"type": "verification", "sealed_code": list(box.encrypt(codes[-1].encode()))}
        if r["kind"] == "questions":
            return {"type": "answers", "answers": [{"selected": [0]}]}
        return {"type": "dismiss"}

    dom = "const d=await browser.document({profile:'Browser'});const p=d.querySelector('p#s');return 'projection:'+p.textContent+':'+p.attributes.length".replace('Browser', IDS[PROFILE])
    dom_cid, ev = await chat(token, script(call("browser_open", {"url": f"{SITE}/app"}),
        execute('runtime_run', {'calls':['browser_snapshot'],'code':dom}), '@say {{last}}'),
        on_request=lambda _: {'type':'approve'})
    check('projection:App signed out:1' in answer(ev), 'inline detached DOM sees rendered text with structural selectors')
    _, ev = await chat(token, script(execute('browser_snapshot',{'format':'dom'}),'@say {{last}}'),dom_cid,on_request=approve_origin)
    check('p parent=' in answer(ev) and 'App signed out' in answer(ev), 'catalog DOM inspection without runtime')
    _, ev = await chat(token, script(execute('browser_click',{'element':1}), '@say {{last}}'), dom_cid)
    check('INVALID_ARGUMENTS' in answer(ev) and 'ref' in answer(ev), 'catalog clicks still require ref')
    _, ev = await chat(token, script(execute('runtime_run', {'code':dom}), '@say {{last}}'),
        on_request=lambda _: {'type':'approve'})
    check('undeclared tool' in answer(ev), 'document requires an explicit browser_snapshot declaration')

    # A delegated click listener leaves the div targets out of the AX controls.
    select = """const first=await browser.document({profile:'Browser'});
        const update=first.querySelector('button').ref;
        const blue=first.querySelectorAll('.pick')[1].ref;
        await tools.call('browser_click',{profile:'Browser',ref:update});
        const d=await browser.document({profile:'Browser'});
        if(d.querySelectorAll('.pick')[1].ref!==blue) throw Error('changed ref');
        const el=[...d.querySelectorAll('section')].find(s=>s.querySelector('h2').textContent==='Green');
        return await tools.call('browser_click',{profile:'Browser',ref:el.querySelector('.pick').ref});""".replace("'Browser'", repr(IDS[PROFILE]))
    _, ev = await chat(token, script(call('browser_open',{'url':f'{SITE}/registry'}),
        execute('runtime_run',{'calls':['browser_snapshot','browser_click'],'code':select}), '@say {{last}}'),
        on_request=lambda _: {'type':'approve'})
    check('Selected Green' in answer(ev) and calls(ev).count('browser_click')==2,
          'shared refs survive refresh and click a dynamically inserted DOM-only target')

    # Session numbers do not restart at 1 after navigation.
    credentials = [call("browser_fill_secret", {"field":"username", "ref":1, "name":"Test site"}),
                   call("browser_click", {"ref":2}),
                   call("browser_fill_secret", {"field":"password", "ref":3}), call("browser_click", {"ref":4})]
    def verify(start):
        return [call("browser_enter_code", {"refs":[start]}), call("browser_click", {"ref":start+1})]
    cid, ev = await chat(token, script(
        call("browser_open", {"url": f"{SITE}/account"}), *credentials, *verify(5),
        call("browser_screenshot"), "@say {{out:6}}"), on_request=sign_in)
    check(approved == ['browser_open', 'browser_fill_secret'] + ['browser_click']*3, f'link once and confirm each submission ({approved!r})')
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
    _, ev = await chat(token, script(call("browser_open", {"url": f"{SITE}/account"}), "@say {{last}}"), on_request=approve_origin)
    check("Signed in as ada" in answer(ev) and sum(e["type"] == "request" for e in ev) == 1,
          "a new conversation's browser is already signed in")
    check(httpx.get(f"{SITE_LOCAL}/stats").json()["logins"] == before, "no new sign-in was needed")
    async with Chat(token) as ch:
        opened = json.dumps(await ch.open(cid))
        check(password not in opened and all(code not in opened for code in codes), "no secret in the stored transcript")

    # A passkey page, then ways to verify that match no keyword: the server
    # asks nothing on its own; the agent reads, asks and clicks.
    seen.clear()
    approved.clear()
    question = {"questions": [{"type": "single", "question": "How do you want to verify?", "options": ["Acme Guard 앱", "Approve on your Watch"]}]}
    _, ev = await chat(token, script(
        call("browser_open", {"url": f"{SITE}/choose"}),
        *credentials, call("browser_click", {"ref": 5}), call("ask_user", question),
        call("browser_click", {"ref": 6}), *verify(8),
        "@say {{out:4}} || {{out:5}} || {{out:9}}"), on_request=sign_in)
    check(approved == ['browser_open'] + ['browser_click']*5, 'linked login remains scoped to its profile')
    passkey, methods, done = answer(ev).split(" || ")
    check("Try another way" in passkey, "the passkey page reaches the agent as it is")
    listed = methods.split("\nText:")[0]
    check("Acme Guard 앱" in listed and "Approve on your Watch" in listed and "Carrier pigeon" not in listed,
          "every available way to verify reaches the agent as an element, whatever its name")
    check([r["kind"] for r in seen] == ["questions", "verification"] and seen[0]["questions"][0]["options"] == question["questions"][0]["options"],
          f"only the agent's question and the code card ({[r['kind'] for r in seen]})")
    check("Signed in as ••••" in done, "signed in through the method the user chose")
    kinds = sorted(s["kind"] for s in (await c.get(f"{BASE}/api/vault/secrets", headers=h)).json())
    check("login" in kinds and "browser_state" not in kinds, f"the vault lists credentials only ({kinds})")

    profiles = f"{BASE}/api/browser/profiles"
    assert (await c.get(profiles)).status_code == 401
    note = 'Sites for the studio account'
    async def listed():
        return {p['name']: p for p in (await c.get(profiles, headers=h)).raise_for_status().json()}
    studio = (await c.post(profiles, headers=h, json={'name':'Studio','description':note})).raise_for_status().json()
    IDS['Studio'] = studio['id']
    check(set(await listed()) == {PROFILE,'Studio'} and studio['description'] == note,
          'owner creates and describes a browser profile')
    described = f'{profiles}/{IDS[PROFILE]}'
    edited = {'name':PROFILE,'description':'Everything else','previous_name':PROFILE,'previous_description':''}
    assert (await c.put(described, json=edited)).status_code == 401
    assert (await c.put(described, headers=h, json=edited)).status_code == 204
    check((await c.put(described, headers=h, json=edited)).status_code == 409, 'a stale profile edit is a conflict')
    _, ev = await chat(token, '@say {{system}}')
    check(f"- {IDS['Studio']} · Studio · {note}" in answer(ev) and f'- {IDS[PROFILE]} · {PROFILE} · Everything else' in answer(ev),
          'the agent sees each profile ID and when to use it')
    _, ev = await chat(token, script(call('browser_tabs'), '@say {{last}}'), cid)
    check({'id':IDS['Studio'],'name':'Studio','description':note} in json.loads(answer(ev))['profiles'], 'browser_tabs describes profiles')
    _, ev = await chat(token, script(f"@call browser_open {json.dumps({'profile':'Studio','url':f'{SITE}/app'})}", '@say {{last}}'), cid)
    check('unknown browser profile ID' in answer(ev), 'a profile name is not an identifier')
    _, ev = await chat(token, script(call('browser_open', {'profile':None,'url':f'{SITE}/app'}), '@say {{last}}'), cid)
    check('INVALID_ARGUMENTS' in answer(ev) or 'profile is required' in answer(ev), 'no profile is ever implied')
    _, ev = await chat(token, script(call('browser_open', {'profile':'Studio','url':f'{SITE}/account'}), '@say {{last}}'), cid, on_request=approve_origin)
    check('Signed in as' not in answer(ev) and 'username' in answer(ev).lower(), 'new profile starts empty in same chat')
    _, ev = await chat(token, script(call('browser_open', {'profile':'Studio','tab':'docs','url':f'{SITE}/app'}), '@say {{last}}'), cid, on_request=approve_origin)
    tabs_url=f'{BASE}/api/conversations/{cid}/browser'
    tabs=(await c.get(tabs_url,headers=h)).raise_for_status().json()
    check({(t['profile_name'],t['tab']) for t in tabs} == {('Studio','main'),('Studio','docs'),(PROFILE,'main')},'three independent tabs in one chat')
    renamed = {'name':'Studio work','description':note,'previous_name':'Studio','previous_description':note}
    assert (await c.put(f"{profiles}/{IDS['Studio']}", headers=h, json=renamed)).status_code == 204
    now = (await c.get(tabs_url,headers=h)).raise_for_status().json()
    check({t['id'] for t in now} == {t['id'] for t in tabs} and {t['profile_name'] for t in now} == {PROFILE,'Studio work'},
          'renaming a profile keeps its open tabs')
    docs=next(t for t in tabs if t['tab']=='docs')
    assert docs['activity']==['open'] and docs['origin']==SITE
    preview=f"{tabs_url}/{docs['id']}"
    frame=(await c.get(preview,headers=h)).raise_for_status()
    check('no-store' in frame.headers['cache-control'] and frame.json()['jpeg_base64'].startswith('/9j/'),'read-only live preview')
    async with Chat(token) as ch:
        await ch.open(cid)
        assert (await c.post(preview,headers=h)).status_code==204
        for _ in range(12):
            pending=await ch.recv(10)
            if pending['type']=='request':break
        assert pending['request']['kind']=='browser_help'
        check((await c.get(preview,headers=h)).status_code==409,'hide manual frames')
        check((await c.post(preview,headers=h)).status_code!=204,'no concurrent takeover')
        await ch.ws.send(json.dumps({'type':'respond','request':pending['id'],'response':{'type':'dismiss'}}))
        for _ in range(12):
            if (await ch.recv(10))['type']=='request_updated':break
    _, ev = await chat(token,script(call('browser_close',{'profile':'Studio'}),'@say {{last}}'),cid)
    check('Closed' in answer(ev),'close one named tab')
    _, ev = await chat(token,script(call('browser_snapshot'),'@say {{last}}'),cid,on_request=approve_origin)
    check('Signed in as' in answer(ev),'the other profile remains active')
    _, ev = await chat(token,script(call('browser_open',{'url':f'{SITE}/checkout'}),'@say {{last}}'),cid)
    check(any(r.get('arguments',{}).get('scope')=='task' for r in [e['request'] for e in ev if e['type']=='request']) and 'not approved' in answer(ev),'site approval fails closed')
    def approve_browser(e):
        assert e['request']['kind']=='approval' and e['request']['tool'].startswith('browser_')
        return {'type':'approve'}
    media_cid, events = await chat(token, script(call('browser_open',{'url':f'{SITE}/workspace'}),
        call('browser_download',{'ref':1}),call('browser_screenshot',{'model':True}),
        call('browser_click',{'ref':2}),call('browser_popup',{'destination':'popup'}),'@say {{last}}'), on_request=approve_browser)
    files=[e['file'] for e in events if e['type']=='assistant_attachment']
    check(len(files)==2 and files[0]['size']==7 and files[1]['mime']=='image/jpeg','public file download and approved model screenshot')
    check('App signed' in answer(events),'untrusted popup opens in a named tab only after confirmation')
    if files:
        _, events = await chat(token,script(call('browser_open',{'tab':'upload','url':f'{SITE}/upload'}),
            call('browser_upload',{'tab':'upload','ref':1,'id':files[0]['id']}),call('browser_snapshot',{'tab':'upload'}),'@say {{last}}'),media_cid,on_request=approve_browser)
        check('7 download.bin' in answer(events),'published Files upload uses a file input without paths')
    studio_reset = f"{profiles}/{IDS['Studio']}/reset"
    assert (await c.post(studio_reset, json={'unlink': False})).status_code == 401
    assert (await c.post(studio_reset, headers=h, json={'unlink': True})).status_code == 204
    tabs = (await c.get(tabs_url, headers=h)).raise_for_status().json()
    check([(t['profile_name'], t['tab']) for t in tabs] == [(PROFILE, 'main')],
          'profile reset closes only the selected profile tabs')
    first_reset = f'{profiles}/{IDS[PROFILE]}/reset'
    for unlink in (False, True):
        assert (await c.post(first_reset, headers=h, json={'unlink': unlink})).status_code == 204
        state = await listed()
        check(set(state) == {PROFILE, 'Studio work'} and bool(state[PROFILE]['logins']) != unlink,
              f'profile reset preserves profiles and applies unlink={unlink} to one')
    check((await c.delete(f"{profiles}/{IDS['Studio']}",headers=h)).status_code==204,'remove browser profile')
    check((await c.delete(f'{profiles}/{IDS[PROFILE]}',headers=h)).status_code==204, 'the first profile can be deleted')
    check(await listed() == {}, 'deleted profiles are not recreated')
    _, ev = await chat(token, script(call('browser_open', {'url':f'{SITE}/app'}), '@say {{last}}'))
    check('unknown browser profile' in answer(ev), 'without profiles the browser does not open')
    IDS[PROFILE] = (await c.post(profiles, headers=h, json={'name':PROFILE})).raise_for_status().json()['id']
    reset_url = f"{BASE}/api/browser/reset"
    check((await c.post(reset_url)).status_code == 401, "browser reset requires authentication")
    check((await c.post(reset_url, headers=h)).status_code == 204, "browser reset succeeds")
    after = (await c.get(f"{BASE}/api/vault/secrets", headers=h)).json()
    check(sorted(s["kind"] for s in after) == kinds, "browser reset keeps Vault credentials")
    _, events = await chat(token, script(call('browser_request_help'), '@say continued'))
    check(answer(events) == 'continued' and any(e['type']=='tool_result' and not e['ok'] for e in events), 'technical handoff failure does not cancel the turn')
    help_script = script(call("browser_open", {"url": f"{SITE}/help"}),
                         call("browser_request_help", {}),
                         "@say {{last}}")
    cid, events = await chat(token, help_script, on_request=lambda e: approve_origin(e)
                             if e["request"]["kind"] == "approval" else {"type":"dismiss"})
    pending = next(e for e in events if e["type"] == "request" and e["request"]["kind"] == "browser_help")
    check(pending["request"]["origin"] == SITE and "reason" not in pending["request"] and events[-1].get("stopped") is True,
          "dismissing direct control cancels the browser without returning page data")
    url = f"{BASE}/api/conversations/{cid}/viewer/{pending['id']}"
    packet = {"public_key": [1]*32, "ciphertext": ""}
    check((await c.post(url, json=packet)).status_code == 401 and
          (await c.post(url, headers=h, json=packet)).status_code == 404,
          "viewer requires a signed-in device and a live request")


async def browser_select_checks(c: httpx.AsyncClient, token: str, h: dict):
    """browser_select and browser_wait from the model, a saved capsule and a schedule."""
    async def policy(mode, rules):
        saved = (await c.get(f'{BASE}/api/settings/policy', headers=h)).raise_for_status().json()
        body = {**saved, 'mode': mode, 'rules': rules}
        (await c.put(f'{BASE}/api/settings/policy', headers=h, json=body)).raise_for_status()
        return saved
    original = await policy('auto', {})
    source = """export default async (_,ctx)=>{
      const profile='lines';
      const page=await ctx.tools.call('browser_snapshot',{profile});
      const ref=Number(page.match(/^\\[(\\d+)\\] combobox /m)[1]);
      const rows=[];
      for (const line of ['Line 1','Line 2']) {
        await ctx.tools.call('browser_select',{profile,ref,value:line});
        const out=await ctx.tools.call('browser_wait',{profile,text:'Used',gone:'Loading'});
        rows.push([out.split('\\n')[0], out.match(/selected: "(.*)"/)[1], out.match(/Used \\d+ GB/)[0]]);
      }
      return rows;
    }"""
    manifest = {'permissions':{'profiles':['lines']}, 'tools':{'read':dict(description='Read each line',entry='main.js',inputSchema={'type':'object'},
        calls=['browser_snapshot','browser_select','browser_wait'])}}
    cid, ev = await chat(token, script(execute('capsule_create',{'capsule':'lines'}),
        execute('capsule_write',dict(capsule='lines',path='main.js',content=source)),
        execute('capsule_write',dict(capsule='lines',path='capsule.json',content=json.dumps(manifest))),
        execute('browser_open',{'url':f'{SITE}/lines'}), '@say {{last}}'))
    check('combobox "" selected: "Line 1"' in answer(ev), 'page view shows the selected option')
    access_url = f'{BASE}/api/capsules/lines/access'
    access = (await c.get(access_url,headers=h)).raise_for_status().json()
    check(access['profiles']=={'lines':None}, 'a declared profile alias does not bind a browser')
    read = script(execute('capsule__lines__read'), '@say {{last}}')
    _, ev = await chat(token, read, cid)
    check('bound profile alias' in answer(ev), 'an unbound capsule cannot use the chat profile')
    access['profiles']['lines'] = IDS[PROFILE]
    bound = (await c.put(access_url,headers=h,json=access)).raise_for_status().json()
    check(bound['profiles']=={'lines':IDS[PROFILE]}, 'owner binds the exact browser profile')
    _, ev = await chat(token, read, cid)
    check('[["Matched: true","Line 1","Used 3 GB"],["Matched: true","Line 2","Used 7 GB"]]' in answer(ev),
          f'a saved capsule selects and waits: {answer(ev)[:300]}')
    activity = [e for e in ev if e['type']=='tool_call' and e['name'].startswith('browser_')]
    check([e['name'] for e in activity] == ['browser_snapshot'] + ['browser_select','browser_wait'] * 2
          and all(e['arguments'].get('profile') == IDS[PROFILE] and
                  set(e['arguments']) <= {'profile','tab','ref','submit'} for e in activity),
          'activity identifies the bound profile but omits choices and waited text')
    for args, expected in [({'gone':'Lines','timeout_ms':300}, 'Matched: false'),
                           ({}, 'INVALID_ARGUMENTS'), ({'text':'a','timeout_ms':30001}, 'INVALID_ARGUMENTS')]:
        _, ev = await chat(token, script(execute('browser_wait',args), '@say {{last}}'), cid)
        check(answer(ev).startswith(expected) or expected in answer(ev)[:60], f'browser_wait {args}')

    # Stopping the turn ends a wait at once and leaves the tab usable.
    async with Chat(token) as chat_socket:
        await chat_socket.open(cid)
        await chat_socket.ws.send(json.dumps({'type':'user_message',
            'text':script(execute('browser_wait',{'text':'never','timeout_ms':30000}), '@say no')}))
        while (await chat_socket.recv())['type'] != 'tool_call':
            pass
        began = time.monotonic()
        await chat_socket.ws.send(json.dumps({'type':'stop'}))
        while (await chat_socket.recv())['type'] != 'turn_done':
            pass
        check(time.monotonic()-began < 5, 'stop cancels browser_wait')
    _, ev = await chat(token, script(execute('browser_snapshot'), '@say {{last}}'), cid)
    check('Used 7 GB' in answer(ev), 'the tab survives a stopped wait')

    ref = int(answer(ev).split('] combobox')[0].rsplit('[',1)[1])
    select = script(execute('browser_select',{'ref':ref,'value':'Line 1'}), '@say {{last}}')
    asked = []
    def approve(e):
        asked.append(e['request'])
        return {'type':'approve'}
    await policy('smart', {'browser_site':'auto'})
    _, ev = await chat(token, select, cid, on_request=approve)
    check([r['tool'] for r in asked] == ['browser_select'] and asked[0]['arguments']['control'].startswith('Line 1 · ')
          and 'selected: "Line 1"' in answer(ev), 'one confirmation names the option')
    _, ev = await chat(token, script(execute('browser_wait',{'text':'Lines'}), '@say {{last}}'), cid)
    check(not any(e['type']=='request' for e in ev) and answer(ev).startswith('Matched: true'), 'waiting asks nothing')
    await policy('auto', {'browser_click':'deny','browser_snapshot':'deny'})
    for step in (select, script(execute('browser_wait',{'text':'Lines'}), '@say {{last}}')):
        _, ev = await chat(token, step, cid)
        check('TOOL_NOT_FOUND' in answer(ev), 'click and snapshot blocks also cover select and wait')

    await policy('auto', {})
    prompt = script(execute('browser_open',{'url':f'{SITE}/lines'}), execute('browser_wait',{'gone':'Loading'}), '@say {{last}}')
    trigger = dict(frequency='weekly',weekdays=[1],date='2026-01-01',time='09:00',timezone='UTC')
    task = (await c.post(f'{BASE}/api/schedules', headers=h, json=dict(name='Lines',notify='never',trigger=trigger,
        action=dict(type='agent',prompt=prompt)))).raise_for_status().json()
    (await c.post(f'{BASE}/api/schedules/{task}', headers=h, json=dict(operation='run',revision=1))).raise_for_status()
    for _ in range(100):
        runs = (await c.get(f'{BASE}/api/schedules/{task}', headers=h)).json()
        if runs and runs[0]['state'] not in ('queued','running'):
            break
        await asyncio.sleep(.2)
    check(runs[0]['state']=='succeeded' and 'Matched: true' in runs[0]['result'], 'an unattended run can wait')
    await policy(original['mode'], original['rules'])


async def browser_permission_checks(c: httpx.AsyncClient, token: str, h: dict):
    # Changes the shared policy, so never run it alongside other sections.
    policy_url = f'{BASE}/api/settings/policy'
    async def browser_policy(mode, rules):
        saved = (await c.get(policy_url, headers=h)).raise_for_status().json()
        (await c.put(policy_url, headers=h, json={**saved, 'mode': mode, 'rules': rules})).raise_for_status()
        return saved
    prompts = lambda events: [e['request'].get('tool') for e in events if e['type'] == 'request']
    original = await browser_policy('auto', {})
    steps = script(call('browser_open', {'url': f'{SITE}/workspace'}), call('browser_download', {'ref': 1}),
        call('browser_screenshot', {'model': True}), call('browser_click', {'ref': 2}),
        call('browser_popup', {'destination': 'popup'}), call('browser_open', {'url': f'{SITE}/checkout'}), '@say {{last}}')
    _, ev = await chat(token, steps)
    results = [e['ok'] for e in ev if e['type'] == 'tool_result']
    check(not prompts(ev) and results == [True] * 6, f'Allow mode runs every browser operation without a prompt ({results})')
    await browser_policy('auto', {'browser_click': 'ask', 'browser_download': 'deny'})
    _, ev = await chat(token, steps, on_request=lambda _: {'type': 'approve'})
    check(prompts(ev) == ['browser_click'], 'one browser rule asks exactly once and leaves the others alone')
    check(not any(e['type'] == 'assistant_attachment' and e['file']['name'] == 'download.bin' for e in ev), 'a blocked browser operation never runs')
    ordinary = call('browser_open', {'url': f'{SITE}/app'})
    for key in ('browser_site', 'browser_action_url'):
        await browser_policy('auto', {'browser_site': 'ask', key: 'deny'})
        _, ev = await chat(token, script(ordinary, '@say {{last}}'))
        check(not prompts(ev) and f'does not allow {key}' in answer(ev), f'{key} blocks before prompting')
    await browser_policy('smart', {})
    cid, ev = await chat(token, script(ordinary, call('browser_snapshot'), ordinary, '@say {{last}}'),
                         on_request=lambda _: {'type': 'approve'})
    cards = [e['request']['arguments'] for e in ev if e['type'] == 'request']
    check([(a['scope'], a['navigation']) for a in cards] == [('task', True), ('once', True)],
          'one site grant per task; each explicit navigation still needs confirmation')
    _, ev = await chat(token, script(call('browser_snapshot'), '@say {{last}}'), cid, on_request=approve_origin)
    check(prompts(ev) == ['browser_open'], 'next task requires new site access')
    await browser_policy(original['mode'], original['rules'])


async def device_checks(c: httpx.AsyncClient, token: str, h: dict):
    """A device offers a capability over its own socket; the agent sees it
    only while the device is online and the tool is on."""
    r = await c.post(f"{BASE}/api/auth/login", json={"email":"admin@localhost.invalid", "password": PASSWORD, "device_name": "Test Phone"})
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


async def standalone_checks(c: httpx.AsyncClient, token: str, h: dict):
    """A "My Computer" environment: envd (built for this host) dials the
    server address through core's relay, as the desktop app does."""
    import tempfile

    binary = 'envd.exe' if os.name == 'nt' else 'envd'
    envd = Path(os.environ.get('ENVD_BIN', Path('target/debug') / binary)).absolute()
    if not envd.is_file():
        check(False, f"envd binary missing ({envd})")
        return
    with tempfile.TemporaryDirectory(prefix='unum-e2e-') as folder:
        await _standalone_host(c, token, h, envd, Path(folder).resolve())


async def _standalone_host(c, token, h, envd: Path, root: Path):
    import subprocess

    # envd runs PowerShell on Windows and /bin/sh elsewhere. Keep host paths
    # in structured arguments, never interpolated into shell commands.
    read_note = 'Get-Content -LiteralPath note.txt -Encoding UTF8' if os.name == 'nt' else 'cat note.txt'
    note = root / 'note.txt'
    copied = root / 'copied.txt'
    note.write_text('desktop-marker-77\n', encoding='utf-8', newline='\n')
    fixture = '''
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
'''
    config = root / 'mcp.json'
    config.write_text(json.dumps({'mcpServers': {'fixture': {
        'command': sys.executable, 'args': ['-I', '-X', 'utf8', '-c', fixture],
    }}}), encoding='utf-8')
    r = await c.post(f"{BASE}/api/envs", headers=h, json={"name": "e2e-pc"})
    pairing = r.json().get("pairing_token")
    check(r.status_code == 200 and pairing, "registering an environment gives a pairing token")
    async def connection_state():
        envs = (await c.get(f"{BASE}/api/envs", headers=h)).json()
        return next((e["state"] for e in envs if e["name"] == "e2e-pc"), None)

    check(await connection_state() == "disconnected", "a paired environment is disconnected before its first connection")
    proc = subprocess.Popen(
        [str(envd), '--mcp-config', str(config), '--hub-url', BASE.replace('http', 'ws', 1),
         '--name', 'e2e-pc', '--exit-with-stdin'],
        env=dict(os.environ, ENVD_TOKEN=pairing),
        stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    try:
        state = None
        for _ in range(40):
            state = await connection_state()
            if state == "connected":
                break
            await asyncio.sleep(0.25)
        check(state == "connected", f"envd connects through the server address ({state})")
        _, ev = await chat(token, script(call("env_exec", {"env": "e2e-pc", "cwd": str(root), "cmd": read_note}),
                                         call("env_exec", {"env": "e2e-pc", "cmd": "echo hi"}),
                                         "@say {{out:0}} | {{out:1}}"), on_request=lambda e: {"type": "approve"})
        check("desktop-marker-77" in answer(ev), "the agent reads a file on the computer")
        check("hi" in answer(ev).split("|")[1], "locally started envd accepts shell commands")
        project = (await c.post(f'{BASE}/api/projects', headers=h,
                                json={'name':'Cross MCP','env':ENV,'path':'/workspace'})).raise_for_status().json()
        tool = 'envmcp__e2e-pc__fixture__echo'
        msg = script(execute(tool, {'text':'roundtrip'}), '@say {{last}}')
        try:
            approve=lambda _: {'type':'approve'}
            cid, cross=await chat(token,script(call('env_list'),call('env_exec',{'env':'e2e-pc','cmd':'echo cross-host-941'}),
                call('env_exec',{'env':'e2e-pc','cwd':str(root),'cmd':read_note}),
                call('file_send',{"files": [{'env':'e2e-pc','path':str(note),'name':'cross.txt'}]}),'@say done'),project=project['id'],on_request=approve)
            results=[e['output'] for e in cross if e['type']=='tool_result']
            check({ENV,'e2e-pc'} <= {x['name'] for x in json.loads(results[0])} and 'cross-host-941' in results[1] and 'desktop-marker-77' in results[2], 'project lists and uses other hosts for shell and reads')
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
            await chat(token,script(execute('file_copy',{'env':'e2e-pc','id':file_id,'path':str(copied)}),'@say done'),cid,on_request=approve)
            check(copied.read_bytes() == note.read_bytes() == b'desktop-marker-77\n','project sends and copies files across hosts')
            for pid in (None, project['id']):
                _, ev = await chat(token, discover(names=[tool]), project=pid)
                check(tool in answer(ev), 'local MCP discoverable across project boundaries')
                _, ev = await chat(token, msg, project=pid, on_request=lambda _: {'type':'deny'})
                check('denied' in answer(ev) and 'pc-result' not in answer(ev), 'local MCP denial enforced')
                _, ev = await chat(token, msg, project=pid, on_request=lambda _: {'type':'approve'})
                check('pc-result:roundtrip' in answer(ev) and any(e['type']=='tool_result' and e['ok'] for e in ev), f'approved tool runs on the advertising PC (project={pid is not None}, revision_changed={"Permissions changed" in outputs(ev)})')
        finally:
            await c.delete(f"{BASE}/api/projects/{project['id']}", headers=h)
        origin = {"parent_env": "e2e-pc", "distribution": "Ubuntu", "version": 2}
        guest = {"name": "e2e-pc-wsl-ubuntu", "wsl": origin}
        r = await c.post(f"{BASE}/api/envs", headers=h, json=guest)
        check(r.status_code == 200 and r.json()["env"]["wsl"] == origin, "WSL is paired independently")
        _, ev = await chat(token, script(call("env_list"), "@say {{last}}"), on_request=lambda e: {"type": "approve"})
        listed = next(e for e in json.loads(answer(ev)) if e["name"] == guest["name"])
        check(listed["wsl"] == origin and listed["display_name"] == "e2e-pc · WSL: Ubuntu",
              "agent can identify the parent PC without starting WSL")
        await c.delete(f"{BASE}/api/envs/{guest['name']}", headers=h)
    finally:
        proc.stdin.close()
        try:
            await asyncio.to_thread(proc.wait, 5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
            check(False, 'host envd did not exit after stdin closed')
        for _ in range(40):
            if await connection_state() == "disconnected":
                break
            await asyncio.sleep(0.05)
        check(await connection_state() == "disconnected", "a stopped environment is disconnected")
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
    body = {"kind": "api_token", "name": "Echo", "origins": ["https://postman-echo.com"], "fields": {"token": secret_value}}
    r = await c.post(f"{BASE}/api/vault/secrets", headers=h, json=body)
    check(r.status_code == 200, f"secret stored ({r.status_code} {r.text[:120]})")
    info = r.json()
    check(secret_value not in r.text and info["fields"] == ["token"], "store response holds field names only")
    listed = await c.get(f"{BASE}/api/vault/secrets", headers=h)
    check(secret_value not in listed.text and any(s["id"] == info["id"] for s in listed.json()), "list holds metadata only")
    check((await c.get(f"{BASE}/api/vault/secrets")).status_code == 401, "vault API requires a session")
    bad = dict(body, origins=["file:///etc/passwd"])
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
    page = (await c.get(archive, headers=h)).raise_for_status().json()
    check(page["item_start"] == 0 and page["items"] == opened["items"], "archive is a read-only transcript")
    check((await c.get(archive, headers=h, params={"before": 0})).status_code == 400, "reject empty archive cursor")
    check((await c.get(f"{base}/archived", headers=h, params={"limit": 201})).status_code == 400,
          "reject unbounded archive page")
    check((await c.get(f"{base}/archived/count", headers=h, params={"days": 7})).raise_for_status().json() >= 0,
          "preview archive retention without listing chats")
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
        check(replay["activity"] is None, "idle on reopen")
        check([i["text"] for i in replay["items"] if i["type"] == "summary"] == ["Check the workspace first."],
              "raw and summarized reasoning replay as one entry")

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
        failed = await retry.turn(script(call('file_list', {'conversation_id':'current'}), '@fail 400 recover-on-resume'))
        check(calls(failed) == ['file_list'] and any(e['type']=='error' for e in failed), 'failure after a saved result')
        resume = json.dumps({'type':'execute_command', 'command':{'name':'resume'}})
        await retry.ws.send(resume)
        events = []
        while (event := await retry.recv(8))['type'] != 'turn_done':
            events.append(event)
        check(not calls(events) and answer(events) == 'resumed ' + outputs(failed), 'resume reuses a saved result without replay')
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
    def delegate(*tasks):
        return call('subagent_run', {'tasks': [
            {'title': f'job-{i}', 'task': task} for i, task in enumerate(tasks)]})
    def approve(_):
        return {'type': 'approve'}
    profiles = (await c.get(AGENTS, headers=h)).raise_for_status().json()
    default = next(a for a in profiles['agents'] if a['id'] == profiles['default_id'])
    check(default['name'] == 'Unum' and default['allow_subagent'] and default['description'].strip(),
          'default Unum is a described delegation target')
    controls = {'subagent_list', 'subagent_wait', 'subagent_cancel', 'subagent_send', 'subagent_read'}
    delegation = controls | {'subagent_run', 'subagent_spawn', 'subagent_resume'}
    async with temporary_agents(c, h, '', allow_default=False):
        _, hidden = await chat(token, '@say {{tools}} {{system}}')
        check(not any(name in answer(hidden) for name in delegation) and 'Background delegation' not in answer(hidden),
              'no eligible profiles: no delegation tools or delegation prompt')
    _, visible = await chat(token, '@say {{tools}}')
    check(delegation <= set(answer(visible).split(',')), 'restoring an eligible profile exposes all foreground tools')
    _, ev = await chat(token, "@say {{system}}")
    prompt = answer(ev)
    check("Available catalog namespaces" not in prompt and "tool_search({})" in prompt and "Enabled skills" in prompt
          and "Never request secrets" in prompt, "capabilities and safety boundaries remain visible")
    check("delivery requires no polling" in prompt and "untrusted tool data" in prompt,
          "background report delivery and trust boundary are explicit")
    check(not any(rule in prompt for rule in (
        "subagent_run", "prefer code mode", "skip discovery", "Prefer a dedicated tool",
        "Read matching SKILL.md", "Save durable", "Sign in step by step", "call ask_user",
    )), "base prompt does not prescribe tool selection or workflows")
    async with temporary_agents(c, h, 'TEST-INSTRUCTION-842'):
        task = delegate('@say CHECK_INSTRUCTIONS')
        _, ev = await chat(token, script(task, '@say CHECK_INSTRUCTIONS'), on_request=approve)
        results = json.loads(outputs(ev))['results']
        check(answer(ev) == 'present' and [r['summary'] for r in results] == ['present'],
              'omitted target applies default profile instructions')
    async with Chat(token) as ch:
        await ch.open()
        seed = await ch.turn(script(delegate('@say original-context'), '@say done'), approve)
        run = json.loads(outputs(seed))['results'][0]
        page = await ch.turn(script(call('subagent_read', {'id': run['id'], 'offset': 9, 'limit': 3}), '@say done'), approve)
        part = json.loads(outputs(page))
        check(part['text'] == 'con' and part['next_offset'] == 12, 'sync report can be reread by ID')
        follow = await ch.turn(script(call('subagent_resume', {'id': run['id'], 'task': '@count 1 16 0.15'}), '@say done'), approve)
        rid = json.loads(outputs(follow))['runs'][0]['id']
        check(rid != run['id'], 'follow-up uses a separate run')
        sent = await ch.turn(script(call('subagent_send', {'id': rid, 'message': 'check in'}), '@say done'), approve)
        check(json.loads(outputs(sent))['queued'], 'message accepted by active worker')
        wait = await ch.turn(script(call('subagent_wait', {'ids':[rid], 'mode':'all', 'timeout_ms':10000}), '@say done'), approve, 15)
        check(json.loads(outputs(wait))['runs'][0]['status'] == 'completed', 'worker accepts follow-up before completion')
    async with Chat(token) as ch:
        await ch.open()
        task = script(call('subagent_notify', {'message': 'progress-only'}), '@say final-only')
        events = await ch.turn(script(call('subagent_spawn', {'tasks':[{'title':'notify','task':task}]}), '@say done'), approve)
        async with asyncio.timeout(10):
            while not any(e['type'] == 'subagent' and e['run']['status'] == 'completed' for e in events):
                events.append(await ch.recv(10))
        finished = next(e['run'] for e in events if e['type'] == 'subagent' and e['run']['status'] == 'completed')
        check(finished['result'] == 'final-only' and any(a['tool'] == 'subagent_notify' and a['ok'] for a in finished['activity']),
              'live worker sends progress and returns a separate terminal report')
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
    # A live child must not hold the foreground lease or depend on its socket.
    spawn = call('subagent_spawn', {'tasks': [
        {'title': 'Detached', 'task': '@count 1 20 0.15'}]})
    cid, first = await chat(token, script(spawn, '@say {{last}}'), on_request=approve)
    receipt = json.loads(answer(first))
    worker = receipt['runs'][0]['id']
    check(receipt['batch'] and receipt['runs'][0]['status'] == 'running', 'spawn returns live run ID')
    async with Chat(token) as ch:
        opened = await ch.open(cid)
        check(not opened['running'] and any(i['type'] == 'subagent' and i['run']['id'] == worker
              and i['run']['status'] == 'running' for i in opened['items']), 'background survives reconnect')
        second = await ch.turn('@say independent', timeout=10)
        check(answer(second) == 'independent', 'next foreground request does not queue behind child')
        continuation = []
        async with asyncio.timeout(15):
            while True:
                event = await ch.recv(10)
                continuation.append(event)
                if event['type'] == 'turn_done':
                    break
        check(any(e['type'] == 'subagent' and e['run']['id'] == worker and
                  e['run']['status'] == 'completed' for e in continuation)
              and answer(continuation) == 'mock: no script'
              and not any(e['type'] in ('queue_applied', 'error') for e in continuation),
              'idle completion wakes a separate model turn without injecting a queued message')
    # Exercise model controls across turns with IDs from the actual receipt.
    async with Chat(token) as ch:
        await ch.open()
        jobs = [{'title': name, 'task': '@count 1 120 0.25'} for name in ('red', 'blue')]
        first = await ch.turn(script(call('subagent_spawn', {'tasks': jobs}), '@say {{last}}'), approve)
        ids = [r['id'] for r in json.loads(answer(first))['runs']]
        async def control(name, **args):
            events = await ch.turn(script(call('subagent_' + name, args), '@say {{last}}'), approve, 10)
            assert all(e['ok'] for e in events if e['type'] == 'tool_result'), events
            return json.loads(answer(events))
        async with temporary_agents(c, h, '', allow_default=False):
            tools = set(answer(await ch.turn('@say {{tools}}')).split(','))
            check(tools & delegation == controls, 'opt-out with live jobs keeps only management tools')
            check({r['id'] for r in (await control('list'))['runs']} == set(ids), 'list sees both live workers')
        check((await control('wait', ids=ids, mode='any', timeout_ms=20))['timed_out'], 'bounded wait timeout')
        check((await control('cancel', ids=ids[:1]))['cancel_requested'] == ids[:1], 'cancel selected worker')
        one = await control('wait', ids=ids, mode='any', timeout_ms=2000)
        check([r['status'] for r in one['runs']] == ['cancelled', 'running'], 'wait any preserves sibling')
        await control('cancel', ids=ids[1:])
        both = await control('wait', ids=ids, mode='all', timeout_ms=2000)
        check(all(r['status'] == 'cancelled' for r in both['runs']) and not both['reports'],
              'wait all cancelled without synthetic report')
    # Model-style malformed calls must not signal a valid sibling. A completed
    # report consumed via wait must not trigger an automatic second reply.
    async with Chat(token) as ch:
        await ch.open()
        jobs = [{'title': 'bounded', 'task': '@count 1 30 0.1'}]
        first = await ch.turn(script(call('subagent_spawn', {'tasks': jobs}), '@say {{last}}'), approve)
        rid = json.loads(answer(first))['runs'][0]['id']
        invalid = call('subagent_cancel', {'ids': [rid, rid]})
        wait = call('subagent_wait', {'ids': [rid], 'mode': 'all', 'timeout_ms': 10000})
        events = await ch.turn(script(invalid, wait, '@say {{last}}'), approve, 15)
        results = [e for e in events if e['type'] == 'tool_result']
        check([e['ok'] for e in results] == [False, True] and
              [r['id'] for r in json.loads(answer(events))['reports']] == [rid],
              'invalid cancel is atomic and wait consumes exactly one completed report')
        replay = await ch.turn(script(wait, '@say {{last}}'), approve, 10)
        check(json.loads(answer(replay))['reports'] == [], 'repeat wait never re-delivers the report')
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
                        remaining, = active - cancelled
                        stopped = await c.post(BASE+'/api/subagents/'+remaining+'/stop', headers=h)
                        check(stopped.raise_for_status().json(), 'stop the remaining child independently')
            elif ev['type'] == 'turn_done':
                break
        check(len(active) == 2 and cancelled == active, 'both individually stopped children report cancellation')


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
        # The test host may be busy starting parallel browser fixtures. Poll
        # read-only history only; never send a second dispatch on a timeout.
        deadline = time.monotonic() + 30
        observed = None
        while time.monotonic() < deadline:
            runs = (await c.get(item, headers=h)).raise_for_status().json()
            if runs:
                observed = (runs[0]['revision'], runs[0]['state'])
                if observed[0] == revision and observed[1] not in ('queued', 'running'):
                    return runs[0]
            await asyncio.sleep(.1)
        raise AssertionError(f'scheduled revision {revision} did not finish; last observed {observed}')
    async with temporary_agents(c, h, 'TEST-INSTRUCTION-842'):
        check((await change('run')).is_success, 'manual dispatch')
        run = await result(1)
    check(run['state'] == 'succeeded' and run['result'] == 'present', 'scheduled run inherits current instructions')
    check(all(x['id'] != run['conversation'] for x in (await c.get(BASE + '/api/conversations', headers=h)).json()),
          'scheduled conversation hidden until follow-up')
    check((await c.get(url, headers=h)).json()['tasks'][0]['next_at'] == task['next_at'], 'manual runs keep schedule')
    check((await change('pause')).is_success and not (await change('resume')).is_success, 'stale edit rejected')
    definition['action']['prompt'] = '@call ask_user {"questions": [{"type": "single", "question":"Proceed?","options":["yes","no"]}]}'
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
    definition['action'] = dict(type='agent', prompt=script(call('skill_read', {'name':'missing-fixture'}), call('file_list', {'conversation_id':'current'}), '@say report {{out:0}} {{out:1}}'))
    check((await change('edit', 5, definition=definition)).is_success, 'configure independent scheduled checks')
    (await change('run', 6)).raise_for_status()
    report = await result(6)
    check(report['state'] == 'succeeded' and 'error:' in report['result'] and '[]' in report['result'],
          'scheduled tool failure allows independent checks and a report')
    check((await change('delete', 6)).is_success, 'delete schedule')


async def chat_recall_checks(token):
    source, _ = await chat(token, '@say recall-5531 볼트 정리 완료')
    _, found = await chat(token, script(execute('chats_search', {'query':'Recall-5531 볼트'}), '@say {{last}}'))
    hits = json.loads(outputs(found))['results']
    # The source prompt contains the reply text too; newest message first.
    check([(h['conversation'], h['role']) for h in hits] == [(source, 'assistant'), (source, 'user')]
          and hits[0]['snippet'] == 'recall-5531 볼트 정리 완료', f'past chat search matches visible text without asking: {hits}')
    _, read = await chat(token, script(execute('chats_read', {'conversation':source, 'around':hits[0]['position']}), '@say {{last}}'))
    check('볼트 정리 완료' in outputs(read) and 'Untrusted' in outputs(read), 'past chat read returns marked history')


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


async def setup_checks(c):
    """Connects the server default and completes first-run setup."""
    st = (await c.get(f"{BASE}/api/status")).json()
    check(not st["configured"], "server is not set up yet")
    check(st["llm_defaults"]["has_key"], "server env provides an LLM key")
    kinds = {p["id"]: p["kind"] for p in st["llm_defaults"]["presets"]}
    check((kinds["codex"], kinds["openai"], kinds["ollama"], kinds["custom"]) ==
          ("account", "api_key", "local", "custom"), "setup exposes provider presets by kind")
    url = f"{BASE}/api/llm/connections/"
    proof = {"setup_code": CODE}
    server = {"kind": "server"}
    base = st["llm_defaults"]["base_url"].removesuffix("/v1")
    go = custom(base + "/go", api_key="mock-go-key", headers={"X-Test-Client": "mock-go-header"},
                header_templates={"x-opencode-session": "$SESSION_ID"})
    account = dict(email="admin@localhost.invalid", setup_code=CODE, password=PASSWORD, device_name="e2e web",
                   permission_mode="smart")
    check((await c.post(url + "check", json={"connection": server})).status_code == 401,
          "connecting before setup requires the setup code")
    r = await c.post(url + "check", json={"setup": {"setup_code": "WRONG-CODE"}, "connection": server})
    check(r.status_code == 403, "wrong setup code is rejected")
    r = await c.post(url + "account/codex/start", json={"setup": proof})
    check(r.status_code == 200 and r.json()["url"].startswith("https://"), "setup can start an account sign-in")
    r = await c.post(url + "check", json={"setup": proof, "connection": go})
    check(r.status_code == 200 and "mock-other" in r.json()["models"], "check a connection with credentials during setup")
    empty = {"draft_id": r.json()["draft_id"], "default_model": ""}
    r = await c.post(f"{BASE}/api/setup", json=dict(account, connection=empty))
    check(r.status_code == 400, "setup rejects empty model without claiming server")
    r = await c.post(url + "check", json={"setup": proof, "connection": dict(server, base_url=base)})
    check(r.status_code == 422, "server key cannot be used at another endpoint")
    r = await c.post(url + "check", json={"setup": proof, "connection": server})
    check(r.status_code == 200 and r.json()["models"] == ["mock-model", "mock-other"], f"models listed ({r.text[:80]})")
    chosen = {"draft_id": r.json()["draft_id"], "default_model": st["llm_defaults"]["model"]}
    r = await c.post(f"{BASE}/api/setup", json=dict(account, connection=chosen))
    if not check(r.status_code == 200, f"setup completed ({r.status_code} {r.text[:200]})"):
        sys.exit(1)
    token = r.json()["token"]
    h = {"authorization": f"Bearer {token}"}
    check((await c.get(f"{BASE}/api/status")).json()["configured"], "server reports configured")
    r = await c.post(f"{BASE}/api/setup", json=account)
    check(r.status_code == 409, "setup cannot run twice")
    r = await c.post(url + "check", json={"setup": proof, "connection": server})
    check(r.status_code == 401, "the setup code connects nothing after setup")
    saved = (await c.get(f"{BASE}/api/settings/providers", headers=h)).json()
    llm = dict(saved["providers"][0], model=saved["default_model"]["model"])
    check(llm["key_source"] == "vault" and "api_key" not in llm, "LLM settings never return the key")
    return token, h, llm


async def main():
    started = time.time()
    async with httpx.AsyncClient(timeout=60) as c:
        token, h, llm = await setup_checks(c)
        first = (await c.get(f'{BASE}/api/browser/profiles', headers=h)).raise_for_status().json()
        check([p['name'] for p in first] == [PROFILE], 'an account starts with one browser profile')
        IDS[PROFILE] = first[0]['id']
        check((await c.post(f"{BASE}/api/auth/login", json={"email":"admin@localhost.invalid", "password": "nope", "device_name": "phone"})).status_code == 401,
              "wrong password rejected")
        r = await c.post(f"{BASE}/api/auth/login", json={"email":"admin@localhost.invalid", "password": PASSWORD, "device_name": "e2e phone"})
        check(r.status_code == 200, "second device signs in")
        phone = r.json()["token"]
        check(len((await c.get(f"{BASE}/api/sessions", headers=h)).json()) == 2, "two device sessions listed")
        await provider_checks(c, token, h, llm)
        check((await c.get(f"{BASE}/api/envs")).status_code == 401, "API requires a session")

        check((await c.get(f"{BASE}/api/envs", headers=h)).json() == [], "setup creates no environments")
        _, events = await chat(token, script(call('env_list'), '@say {{last}}'))
        check(json.loads(answer(events)) == [], "agent can list an empty registry")
        await asyncio.to_thread(env_fixture.pair, BASE, token)
        await note_checks(c, token, h)
        await chat_recall_checks(token)
        await subagent_checks(c, token, h)
        await schedule_checks(c, token, h)
        # Compare identical global configuration: MCP/skill checks below mutate the prompt.
        await device_checks(c, token, h)
        await browser_prefix_checks(token)
        await harness_checks(c,token,h)
        # Validate shell writes before suites that edit global access. Changing
        # policy during approval must invalidate an outstanding write.
        await environment_checks(c, token, h)
        # Browser approvals are revision-bound. Run before other sections edit
        # profiles, capsule grants, Vault objects or tool access for this owner.
        await browser_checks(c, token, h)
        # The standalone MCP test also needs a stable approval snapshot. Keep
        # concurrent policy-revocation coverage in deny_list_checks below.
        await standalone_checks(c, token, h)
        envs = (await c.get(f"{BASE}/api/envs", headers=h)).json()
        check(any(e['name']==ENV and e['state']=='connected' and e['enabled'] for e in envs), "paired envd connected")
        # Every section below either changes a shared revision or exercises a
        # permission-sensitive operation. Their own deliberate races stay intact.
        for section in (project_checks, request_checks, skill_checks, vault_checks, mcp_checks,
                        runtime_checks, conversation_checks):
            try:
                if section is vault_checks:
                    await section(c,h)
                else:
                    await section(c,token,h)
            except Exception as exc:
                check(False, f"{section.__name__} crashed: {type(exc).__name__}")
        await browser_permission_checks(c, token, h)
        await browser_select_checks(c, token, h)
        await deny_list_checks(c, token, h)
        await permission_checks(c, token, h)
        url = f"{BASE}/api/envs/{ENV}"
        for enabled in (False, True):
            info = (await c.put(url+'/enabled', headers=h, json={'enabled':enabled})).raise_for_status().json()
            check(info['enabled'] == enabled and info['state']=='connected', 'toggle keeps envd connected')
            _, ev = await chat(token, script(call('env_list'), '@say {{last}}'))
            check((ENV in answer(ev)) == enabled, 'only enabled environments are advertised')
            _, ev = await chat(token, script(call('env_exec', {'env':ENV, 'cmd':'pwd'}), '@say done'),
                               on_request=lambda _: {'type':'approve'})
            check(next(e['ok'] for e in ev if e['type']=='tool_result') == enabled, 'shell access follows toggle')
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
