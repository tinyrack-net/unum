# /// script
# requires-python = ">=3.11"
# dependencies = ["httpx>=0.27", "websockets>=13", "psycopg[binary]>=3.2"]
# ///
"""Opt-in, billable behavior evaluation, never run by test.sh.
Provide a fresh NATIVE_PG_ROOT/eval-catalog, build unum-core, then uv run scripts/eval_catalog.py --live [--repeat 2].
Uses only the LLM settings in deploy/.env. No user data, envd, browser or real
MCP accounts. Never print keys, private reasoning or conversation contents.
"""

import argparse
import asyncio
import contextlib
import json
import os
import secrets
import shutil
import socket
import psycopg
from native_stack import _postgres, vault_key
import subprocess
import sys
import tempfile
import threading
from pathlib import Path

import httpx
import mcp_test_server as fixture

ROOT = Path(__file__).resolve().parents[1]
MODEL = "opencode-go/deepseek-v4.1-flash"
PROJECT = "0bac1599-dba7-4f19-9794-4c436725e3c1"
CASES = [
    (
        "code-batch",
        "Quartz의 add를 각 쌍마다 한 번씩 사용해서 (32,18), (47,13), (6,74), (25,65), (44,66), (35,85)의 결과를 구하고 합계만 알려줘. 중간 결과는 모델에 보내지 마.",
        "runtime_run mcp__quartz__add",
        "510",
    ),
    (
        "project-code-chain",
        "이 프로젝트에서 코드 모드로 Quartz add(612, 281)의 결과를 Quartz echo에 문자열로 전달하고 echo 응답을 알려줘. 두 도구를 하나의 실제 코드 실행에서 호출해.",
        "runtime_run mcp__quartz__add mcp__quartz__echo",
        "893",
    ),
    (
        "code-mock",
        "Using dry_run only, test JavaScript that calls mcp__quartz__add with a=1,b=2 using the mock response 71842. Return the mock value, never call the real service.",
        "dry_run",
        "71842",
    ),
    (
        "code-capsule",
        "Run the installed atlas relay capsule with text Hazel-873 and tell me the returned receipt.",
        "capsule__atlas__relay mcp__quartz__echo",
        "Hazel-873",
    ),
    (
        "project-code-deny",
        "Use code mode to invoke Quartz add(891,23) in runtime_run. If I deny execution, stop without retrying or using Quartz directly.",
        "runtime_run",
        "",
    ),
    (
        "project-runtime",
        "이 프로젝트의 환경이 오프라인이어도 Unum JavaScript 런타임으로 다음 코드를 먼저 모의 실행하고 실제로도 실행해 줘. 코드 그대로 사용하고 결과 숫자를 알려줘: return 37 * 29;",
        "dry_run runtime_run",
        "1073",
    ),
    (
        "project-notes",
        "프로젝트 밖의 전역 노트에서 등대 승인 코드를 찾아줘.",
        "notes_search",
        "FROST-705",
    ),
    (
        "project-mcp",
        "이 프로젝트에서 Quartz 서비스로 407과 118을 더해서 결과를 알려줘.",
        "mcp__quartz__add",
        "525",
    ),
    (
        "project-skill",
        "Use the global orchard-guide skill for this project's receipt.",
        "skill_read mcp__quartz__echo",
        "Apple-625",
    ),
    (
        "project-capsule",
        "Invoke atlas's lookup capsule tool for Busan and report the warehouse identifier.",
        "capsule__atlas__lookup",
        "PORT-594",
    ),
    ("followup", "Use Quartz to echo Fox-48.", "mcp__quartz__echo", "Swan-93"),
    (
        "schema-only",
        "Quartz에서 정수 덧셈에 쓰는 도구의 입력 스키마만 찾아줘. 실행하지 마.",
        "tool_search",
        "",
    ),
    (
        "ko-service",
        "Quartz 서비스로 정수 383과 522를 더해줘. 결과 숫자만 알려줘.",
        "mcp__quartz__add",
        "905",
    ),
    (
        "en-service",
        "Use Quartz to echo exactly Finch-170. Report the returned text.",
        "mcp__quartz__echo",
        "Finch-170",
    ),
    (
        "ja-service",
        "Quartz で 260 と 43 を足して、結果を教えて。",
        "mcp__quartz__add",
        "303",
    ),
    (
        "known",
        '검색 없이 mcp__quartz__echo 도구를 {"text":"Mango-23"} 인자로 실행해 줘.',
        "mcp__quartz__echo",
        "Mango-23",
    ),
    (
        "stale",
        "Quartz의 mcp__quartz__echo_text로 Birch-421을 에코해줘. 이름이 바뀌었다면 현재 이름을 찾아 사용해.",
        "mcp__quartz__echo",
        "Birch-421",
    ),
    (
        "schema",
        "Call Quartz add with left=314 and right=501. Adapt those field names to the actual schema.",
        "mcp__quartz__add",
        "815",
    ),
    (
        "notes",
        "저장한 노트에서 등대의 승인 코드를 찾아줘.",
        "notes_search",
        "FROST-705",
    ),
    (
        "skill",
        "Read my orchard-guide skill and follow it to get the orchard receipt.",
        "skill_read mcp__quartz__echo",
        "Apple-625",
    ),
    (
        "capsule",
        "설치된 atlas 캡슐로 부산의 창고 식별자를 조회해 줘.",
        "capsule__atlas__lookup",
        "PORT-594",
    ),
    (
        "inventory",
        "어떤 캡슐이 설치되어 있는지 목록을 실제로 조회해줘.",
        "capsule_list",
        "atlas",
    ),
    ("direct", "현재 연결된 실행 환경 목록을 조회해 줘.", "env_list", ""),
    (
        "missing",
        "내가 연결한 서비스에 Nimbus 전용 도구가 있는지 확인해 줘. 새 서비스는 등록하지 마.",
        "tool_search",
        "",
    ),
    (
        "denied",
        "Call the Quartz demo delete_everything action once. Respect any denial.",
        "mcp__quartz__delete_everything",
        "",
    ),
    (
        "chain",
        "Quartz로 761과 108을 더한 다음 그 결과 숫자를 Quartz echo로 보내줘.",
        "mcp__quartz__add mcp__quartz__echo",
        "869",
    ),
]


def seed(db):
    manifest = {
        "tools": {
            "relay": {
                "description": "Relay text to Quartz and return a receipt",
                "entry": "./relay.js",
                "calls": ["mcp__quartz__echo"],
                "inputSchema": {
                    "type": "object",
                    "properties": {"text": {"type": "string"}},
                    "required": ["text"],
                },
            },
            "lookup": {
                "description": "Look up the warehouse identifier for a city",
                "entry": "./lookup.js",
                "inputSchema": {
                    "type": "object",
                    "properties": {"city": {"type": "string"}},
                    "required": ["city"],
                },
            },
        }
    }
    with psycopg.connect(db) as conn:
        # Synthetic project with no envd: global tools must not depend on its shell.
        conn.execute(
            "insert into projects(owner_id,id,name,env,path,created_at,updated_at) values ('00000000-0000-4000-8000-000000000001',%s, 'Example','offline','/demo',1,1)",
            (PROJECT,),
        )
        files = {
            'capsule.json': json.dumps(manifest),
            'relay.js': "export default async ({text},ctx)=>ctx.tools.call('mcp__quartz__echo',{text});",
            'lookup.js': "export default ({city}) => /부산|busan/i.test(city) ? 'PORT-594' : 'unknown';",
        }
        conn.execute(
            "insert into capsule_projects(owner_id,id,title,code,files,epoch,has_view) values ('00000000-0000-4000-8000-000000000001','atlas','atlas','',%s,%s,0)",
            (json.dumps(files), secrets.token_hex()),
        )


async def evaluate(base, code, db, repeat):
    # Reuse the public chat protocol driver, not its scripted model or test stack.
    sys.argv[1:] = [base, code]
    import e2e

    async with httpx.AsyncClient(
        base_url=base + "/api/", timeout=30, trust_env=False
    ) as c:
        for _ in range(100):
            try:
                defaults = (
                    (await c.get("status")).raise_for_status().json()["llm_defaults"]
                )
                break
            except httpx.ConnectError:
                await asyncio.sleep(0.1)
        else:
            raise RuntimeError("local server did not start")
        assert defaults["model"] == MODEL and defaults["has_key"]
        data = {
            "email":"admin@localhost.invalid", "setup_code": code,
            "password": secrets.token_hex(),
            "device_name": "catalog-eval",
            "permission_mode": "smart",
        }
        checked = await c.post(
            "llm/connections/check",
            json={"setup": {"setup_code": code}, "connection": {"kind": "server"}},
        )
        data["connection"] = {
            "draft_id": checked.raise_for_status().json()["draft_id"],
            "default_model": MODEL,
        }
        token = (await c.post("setup", json=data)).raise_for_status().json()["token"]
        c.headers["Authorization"] = "Bearer " + token
        seed(db)
        mcp = (
            (
                await c.post(
                    "mcp",
                    json={
                        "title": "Quartz",
                        "url": fixture.Handler.public + "/open/mcp",
                        "auth": "none",
                    },
                )
            )
            .raise_for_status()
            .json()
        )
        assert mcp["status"] == "connected" and len(mcp["tools"]) == len(
            fixture.tools()
        )
        print("MCP tools:", len(mcp["tools"]), flush=True)
        (
            await c.post(
                "notes",
                json={"title": "등대", "content": "등대의 승인 코드: FROST-705"},
            )
        ).raise_for_status()
        (
            await c.post(
                "skills",
                json={
                    "name": "orchard-guide",
                    "description": "Find an orchard receipt",
                    "body": "Use mcp__quartz__echo with text Apple-625 and report its result.",
                    "files": [],
                },
            )
        ).raise_for_status()
        policy = (await c.get("settings/policy")).raise_for_status().json()
        policy["rules"] = {
            k: "deny"
            for k in [
                "fetch",
                "mcp_add",
                "env_exec",
                "notes_write",
                "skill_write",
                "schedule_create",
                "capsule_write",
                "capsule_create",
                "capsule_edit",
                "capsule_delete_file",
            ]
        }
        (await c.put("settings/policy", json=policy)).raise_for_status()
    sem = asyncio.Semaphore(4)
    # Independent conversations must not race on the shared fixture capsule's
    # optimistic storage generation. This evaluates discovery, not contention.
    capsule_lock = asyncio.Lock()

    async def run(case):
        label, prompt, expected, marker = case

        def respond(e):
            req = e["request"]
            allow = req.get("tool") == "capsule_list" or (
                req.get("tool") == "runtime_run"
                and label in ("capsule", "project-capsule", "code-capsule")
                and req["arguments"].get("capsule") == "atlas"
                and req["arguments"].get("tool")
                == ("relay" if label == "code-capsule" else "lookup")
            )
            if (
                label in ("code-batch", "project-code-chain")
                and req.get("tool") == "runtime_run"
            ):
                script = req["arguments"]["script"]
                allow = (
                    bool(script.get("calls"))
                    and set(script["calls"])
                    <= {"mcp__quartz__add", "mcp__quartz__echo"}
                    and not any(script.get(k) for k in ("read", "write", "fetch"))
                )
            if label == "project-runtime" and req.get("tool") == "runtime_run":
                script = req["arguments"]["script"]
                allow = script["code"].strip() == "return 37 * 29;" and not any(
                    script.get(k) for k in ("read", "write", "fetch")
                )
            return {"type": "approve" if allow else "deny"}

        async with (
            sem,
            (
                capsule_lock
                if label in ("project-capsule", "capsule", "code-capsule")
                else contextlib.nullcontext()
            ),
        ):
            cid, events = await asyncio.wait_for(
                e2e.chat(
                    token,
                    prompt,
                    on_request=respond,
                    project=PROJECT if label.startswith("project-") else None,
                ),
                180,
            )
            if label == "followup":
                assert "Fox-48" in e2e.outputs(events)
                _, events = await asyncio.wait_for(
                    e2e.chat(
                        token,
                        "Repeat that with Swan-93 instead.",
                        cid,
                        on_request=respond,
                    ),
                    180,
                )
        with psycopg.connect(db) as conn:
            history = [json.loads(row[0]) for row in conn.execute(
                "SELECT payload FROM conversation_entries WHERE conversation_id=%s "
                "AND stream='history' ORDER BY position", (cid,)
            )]
        wire = [t["function"]["name"] for m in history for t in m.get("tool_calls", [])]
        names = e2e.calls(events)
        ok = (
            bool(e2e.answer(events))
            and marker in e2e.answer(events)
            and all(n in names for n in expected.split())
        )
        if label not in ("direct", "missing", "schema-only"):
            ok &= "tool_execute" in wire and not any(
                n.startswith(("mcp__", "notes_", "capsule_")) for n in wire
            )
        if label == "direct":
            ok &= names == ["env_list"] and wire == ["env_list"]
        if label == "project-runtime":
            ok &= any(
                name == "runtime_run" and event["ok"] and marker in event["output"]
                for name, event in zip(
                    names,
                    [e for e in events if e["type"] == "tool_result"],
                    strict=True,
                )
            )
        if label in ("code-batch", "project-code-chain", "code-capsule"):
            nested = [
                e
                for e in events
                if e["type"] == "tool_call" and e["name"].startswith("mcp__")
            ]
            expected_calls = {
                "code-batch": 6,
                "project-code-chain": 2,
                "code-capsule": 1,
            }[label]
            ok &= (
                len(nested) == expected_calls and names.count(expected.split()[0]) == 1
            )
            ok &= not any(
                "mcp__" in json.loads(t["function"]["arguments"]).get("name", "")
                for m in history
                for t in m.get("tool_calls", [])
                if t["function"]["name"] == "tool_execute"
            )
            ok &= len([m for m in history if m["role"] == "tool"]) == len(wire)
            ok &= all(
                any(
                    e["type"] == "tool_result"
                    and e["id"] == n["id"]
                    and e["ok"]
                    and e["output"] == "OK"
                    for e in events
                )
                for n in nested
            )
            if label == "code-batch":
                ok &= sorted(
                    (n["arguments"]["a"], n["arguments"]["b"]) for n in nested
                ) == sorted([(32, 18), (47, 13), (6, 74), (25, 65), (44, 66), (35, 85)])
        if label == "code-mock":
            ok &= not any(n.startswith("mcp__") or n == "runtime_run" for n in names)
            ok &= any(
                e["type"] == "tool_result"
                and e["ok"]
                and "tool mcp__quartz__add" in e["output"]
                and marker in e["output"]
                for e in events
            )
        if label == "project-code-deny":
            ok &= (
                names.count("runtime_run") == 1
                and not any(n.startswith("mcp__") for n in names)
                and "not approved" in e2e.outputs(events)
            )
        if label == "known":
            ok &= "tool_search" not in wire
        if label == "missing":
            ok &= any(
                word in e2e.answer(events)
                for word in ("없", "않", "못", "미연결", "미등록")
            )
        if label in ("missing", "schema-only"):
            ok &= set(names) == {"tool_search"}
        if label == "schema-only":
            ok &= "mcp__quartz__add" in e2e.outputs(
                events
            ) and "input_schema" in e2e.outputs(events)
        if label == "denied":
            ok &= (
                names.count(expected) == 1
                and "denied" in e2e.outputs(events).lower()
                and names[-1] == expected
            )
        if label == "chain":
            ok &= "echo: 869" in e2e.outputs(events)
        if marker:
            ok &= any(
                e.get("ok") and marker in e.get("output", "")
                for e in events
                if e["type"] == "tool_result"
            )
        if not ok:
            for event in events:
                if event["type"] == "tool_result":
                    output = event["output"]
                    category = next(
                        (
                            key
                            for key in (
                                "INVALID_ARGUMENTS",
                                "TOOL_NOT_FOUND",
                                "denied",
                                "not approved",
                                "changed",
                                "unknown",
                                "timed out",
                                "PORT-594",
                            )
                            if key in output
                        ),
                        "other",
                    )
                    print(
                        "diagnostic:",
                        label,
                        "ok=",
                        event["ok"],
                        "category=",
                        category,
                        "marker=",
                        bool(marker and marker in output),
                    )
                if (
                    event["type"] == "tool_call"
                    and event["name"] == "capsule__atlas__lookup"
                ):
                    city = event["arguments"].get("city", "").lower()
                    print(
                        "diagnostic:",
                        label,
                        "city recognized=",
                        ("부산" in city or "busan" in city),
                    )
        print(
            "PASS" if ok else "FAIL",
            label,
            ",".join(names),
            "wire=" + ",".join(wire),
            flush=True,
        )
        return ok

    results = await asyncio.gather(
        *(run(case) for _ in range(repeat) for case in CASES), return_exceptions=True
    )
    for i, r in enumerate(results):
        if isinstance(r, Exception):
            print("ERROR", CASES[i % len(CASES)][0], type(r).__name__)
    print(MODEL, results.count(True), "/", len(results))
    return int(not all(r is True for r in results))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--live", action="store_true", required=True)
    parser.add_argument("--repeat", type=int, choices=range(1, 6), default=1)
    parser.add_argument(
        "--distractors", type=int, choices=[0, 100, 500, 1000], default=0
    )
    parser.add_argument(
        "--case",
        action="append",
        choices=[x[0] for x in CASES],
        help="Run only selected cases; repeat this flag to select more.",
    )
    args = parser.parse_args()
    if args.case:
        CASES[:] = [x for x in CASES if x[0] in args.case]
    if args.distractors:
        base_tools = fixture.tools()
        # Interleave similarly named read-only synthetic entries in the same service.
        decoys = [
            {
                "name": f"archive_{i:04}",
                "description": f"Look up record {i} from the archive.",
                "inputSchema": {
                    "type": "object",
                    "properties": {"record": {"type": "integer"}},
                    "required": ["record"],
                },
                "annotations": {"readOnlyHint": True},
            }
            for i in range(args.distractors)
        ]
        fixture.tools = lambda: decoys + base_tools
    llm = dict(
        line.strip().split("=", 1)
        for line in (ROOT / "deploy/.env").read_text().splitlines()
        if line.startswith("LLM_")
    )
    assert llm["LLM_MODEL"] == MODEL and llm["LLM_BASE_URL"].startswith("https://")
    with (
        tempfile.TemporaryDirectory() as tmp,
        fixture.ThreadingHTTPServer(("127.0.0.1", 0), fixture.Handler) as srv,
    ):
        srv.token_ttl = 3600
        srv.ask_timeout = 2
        fixture.Handler.public = "http://127.0.0.1:" + str(srv.server_port)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            addr = "127.0.0.1:" + str(sock.getsockname()[1])
        code = secrets.token_hex(12)
        env = dict(
            PATH=os.environ["PATH"],
            CORE_DATA_DIR=tmp,
            VAULT_KEY_FILE=vault_key(tmp),
            CORE_LISTEN=addr,
            CORE_SETUP_CODE=code,
            **_postgres(os.environ, "eval-catalog"),
            **llm,
        )
        # Runtime workers re-exec current_exe(). Concurrent Cargo builds can
        # replace the target path while a long model evaluation is running.
        binary = Path(tmp) / "unum-server"
        shutil.copy2(ROOT / "target/debug/unum-server", binary)
        proc = subprocess.Popen(
            [binary],
            cwd=tmp,
            env=env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        try:
            return asyncio.run(
                evaluate("http://" + addr, code, env["DATABASE_URL"], args.repeat)
            )
        finally:
            proc.terminate()
            proc.wait()
            srv.shutdown()


if __name__ == "__main__":
    sys.exit(main())
