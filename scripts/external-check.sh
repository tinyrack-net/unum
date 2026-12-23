#!/usr/bin/env bash
# Disposable PostgreSQL + Moto S3. Only the runner supplies a reserved stack.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ ${1:-} != --reserved ]]; then
  exec scripts/test.sh external
fi
[[ ${STACK:-} =~ ^unum-([0-9a-f]{12}-[0-9a-f]{16})-[0-9]+$ && ${UNUM_IMAGE_TAG:-} == "verify-${BASH_REMATCH[1]}" ]] || exit 2
unset LLM_BASE_URL LLM_MODEL LLM_API_KEY AWS_SESSION_TOKEN
export POSTGRES_PASSWORD=unum DATABASE_URL=postgres://unum:unum@postgres/unum
export HUB_DATABASE_URL=postgres://unum:unum@postgres/hub VAULT_DATABASE_URL=postgres://unum:unum@postgres/vault
export CORE_FILES_S3_BUCKET=test AWS_REGION=us-east-1 AWS_ALLOW_HTTP=true
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test
export HUB_INITIAL_TOKEN="$(openssl rand -hex 32)"
tmp=$(mktemp -d)
export VAULT_KEY_PATH="$tmp/key"
compose=(docker compose --env-file /dev/null -f deploy/compose.yaml -f deploy/compose.test.yaml -f deploy/compose.external.yaml -f "$tmp/test.yaml" --profile postgres)
cleanup() {
  "${compose[@]}" down -t 1 -v >/dev/null 2>&1 || true
  kill "$server" ${mock_pid:+"$mock_pid"} 2>/dev/null || true
  rm -rf "$tmp"
}
# Bind a random port. Moto is test-only and contains no production data.
uv venv -q "$tmp/venv"
uv pip install -q --python "$tmp/venv/bin/python" 'moto[server]==5.2.7' 'websockets>=14' 'httpx>=0.27'
S3_IGNORE_SUBDOMAIN_BUCKETNAME=true "$tmp/venv/bin/python" -u -c 'from moto.server import create_backend_app
from werkzeug.serving import make_server
s=make_server("0.0.0.0",0,create_backend_app("s3"),threaded=True)
print(s.server_port,flush=True)
s.serve_forever()' >"$tmp/port" 2>"$tmp/moto.log" & server=$!
trap cleanup EXIT
python3 scripts/mock_llm.py --port 0 >"$tmp/mock.port" 2>"$tmp/mock.log" & mock_pid=$!
for _ in {1..100}; do test -s "$tmp/mock.port" && break; sleep .03; done
mock_port=$(head -1 "$tmp/mock.port")
[[ $mock_port =~ ^[0-9]+$ ]] || exit 1
for _ in {1..50}; do test -s "$tmp/port" && break; sleep .1; done
test -s "$tmp/port" || { tail "$tmp/moto.log"; exit 1; }
port=$(head -1 "$tmp/port")
export AWS_ENDPOINT="http://host.docker.internal:$port"
curl --max-time 3 -fsS -X PUT "http://127.0.0.1:$port/test" >/dev/null
printf 'services:\n  core:\n    restart: "no"\n    environment:\n      CORE_SETUP_CODE: TEST-ONLY\n' >"$tmp/test.yaml"
openssl rand 32 >"$VAULT_KEY_PATH"
chmod 444 "$VAULT_KEY_PATH"
"${compose[@]}" up -d --wait postgres sandbox
start() {
  "${compose[@]}" up -d --timeout 1 --no-deps --force-recreate core browser
  core=http://$("${compose[@]}" port core 7000)
  for url in "$core/api/status"; do
    for _ in {1..40}; do curl -fs "$url" >/dev/null && break; sleep .1; done
    curl -fsS "$url" >/dev/null
  done
  for service in core; do
    docker inspect "$("${compose[@]}" ps -q "$service")" | python3 -c 'import json,sys
c=json.load(sys.stdin)[0]
assert c["HostConfig"]["ReadonlyRootfs"] and c["State"]["Running"] and not c["RestartCount"]
assert not any(m["Type"] == "volume" for m in c["Mounts"])'
  done
}
start
token=$(curl -fsS --json '{"email":"admin@localhost.invalid", "setup_code":"TEST-ONLY","password":"00000000","device_name":"test","provider":{"name":"Test","preset":"custom","base_url":"http://host.docker.internal:'"$mock_port"'/v1","model":"test"}}' "$core/api/setup" | python3 -c 'import sys,json;print(json.load(sys.stdin)["token"])')
user=(-H "Authorization: Bearer $token")
# Connections are lazy, so compare against the single pool caps, not the
# exact startup count. Exclude the observer itself and background processes.
pg() { "${compose[@]}" exec -T postgres psql -U unum -d "${2:-unum}" -At -v ON_ERROR_STOP=1 -c "$1"; }
resources() {
  local db name schemas count cap
  for db in unum hub vault; do
    name=${1:-}$db
    schemas=$(pg "SELECT string_agg(nspname, ',' ORDER BY nspname) FROM pg_namespace WHERE nspname !~ '^pg_'" "$name")
    count=$(pg "SELECT count(*) FROM pg_stat_activity WHERE datname=current_database()
                AND client_addr IS NOT NULL AND backend_type='client backend'" "$name")
    cap=5
    if [[ $db == unum ]]; then cap=10; fi
    echo "$name: $count/$cap connections; schemas: $schemas" >&2
    (( count >= 1 && count <= cap )) || return 1
    printf '%s:%s\n' "$db" "$schemas"
  done
}
baseline=$(resources)
# Multiple active accounts must share databases, not providers, Vault rows,
# bucket objects or environment registries, including after pg_dump restore.
"$tmp/venv/bin/python" - "$core" 3<<<"$token" <<'PYTEST' >"$tmp/member"
import httpx, os, secrets, sys
with httpx.Client(base_url=sys.argv[1]+"/api/", timeout=20) as c:
    login = dict(email="member@example.test", password=secrets.token_urlsafe())
    admin = {"Authorization": "Bearer "+os.fdopen(3).read().strip()}
    for i in range(9):
        creds = dict(email=f"growth{i}@example.test", password=secrets.token_urlsafe())
        body = dict(**creds, role="user", display_name="Growth")
        owner = c.post("admin/users", headers=admin, json=body).raise_for_status().json()["id"]
        auth = c.post("auth/login", json=dict(**creds, device_name="growth")).raise_for_status().json()
        c.headers["Authorization"] = "Bearer " + auth["token"]
        assert c.get("me").raise_for_status().json()["id"] == owner
        for endpoint in ("envs", "vault/secrets", "conversations"):
            assert c.get(endpoint).raise_for_status().json() == []
    c.post("admin/users", headers=admin, json=dict(**login, role="user", display_name="Member")).raise_for_status()
    token = c.post("auth/login", json=dict(**login, device_name="member")).raise_for_status().json()["token"]
    c.headers["Authorization"] = "Bearer "+token
    assert len(token) == 64 and '.' not in token
    assert c.get("envs").raise_for_status().json()==[]
    assert c.get("settings/providers").raise_for_status().json()["providers"]==[]
    c.post("envs", json=dict(name="member", provider="node")).raise_for_status()
    body=dict(kind="api_token", name="member", origin="https://example.test", fields=dict(token=secrets.token_urlsafe()))
    c.post("vault/secrets", json=body).raise_for_status()
    obj=c.post("attachments?name=probe.txt",content=b"member").raise_for_status().json()["id"]
    assert c.get("attachments/"+obj,headers=admin).status_code==404
    print(token, obj)
PYTEST
read -r member member_obj <"$tmp/member"
other=(-H "Authorization: Bearer $member")
after=$(resources)
[[ $after == "$baseline" ]]
pg 'SELECT count(*) FROM accounts' | grep -Fxq 11
curl -fsS "${user[@]}" --json '{"name":"desktop","provider":"node"}' "$core/api/envs" >/dev/null
curl -fsS "${user[@]}" -X DELETE "$core/api/envs/sandbox-1"
probe=$(curl -fsS "${user[@]}" --data-binary 'round-trip' "$core/api/attachments?name=probe.txt" | python3 -c 'import json,sys;print(json.load(sys.stdin)["id"])')
primary="(SELECT id FROM accounts WHERE is_primary=1)"
pg "INSERT INTO model_catalog(owner_id,key,window_size,output_limit,updated_at) VALUES ($primary,'test-output',200000,53123,1)"
pg "INSERT INTO capsule_ids(owner_id,id) VALUES ($primary,'counter'),($primary,'site')"
pg "INSERT INTO capsule_projects(owner_id,id,title,code,storage) VALUES ($primary,'counter','Counter','export default async (f,c)=>{if(f.add){await c.DB.prepare(''CREATE TABLE tally(n INTEGER)'').run();await c.DB.prepare(''INSERT INTO tally VALUES (?)'').bind(6).run()}return String((await c.storage.get(''n''))+(await c.DB.prepare(''SELECT n FROM tally'').first()).n)}','{\"n\":7}')"
curl -fsS "${user[@]}" --json '{"revision":1,"generation":0,"fields":{"add":"yes"}}' "$core/api/capsules/counter/run" | python3 -c 'import json,sys;assert json.load(sys.stdin)["html"]=="13"'
pg "INSERT INTO capsule_projects(owner_id,id,title,code,files) VALUES ($primary,'site','Site','','{\"server.js\":\"export default {fetch(r,e){return e.ASSETS.fetch(r)}}\",\"public/index.html\":\"<p>Restored</p>\"}')"
# Seed a prior source as an approved edit would, then exercise real owner API writes.
pg "INSERT INTO capsule_history(owner_id,id,revision,title,code,files) SELECT owner_id,id,revision,title,code,files FROM capsule_projects WHERE owner_id=$primary AND id='counter';
    UPDATE capsule_projects SET revision=2,code='export default async ()=>0' WHERE owner_id=$primary AND id='counter'"
curl -fsS "${user[@]}" --json '{"op":"restore","revision":2,"generation":1,"source_revision":1}' "$core/api/capsules/counter/manage" | python3 -c 'import json,sys;p=json.load(sys.stdin);assert p["revision"]==3 and p["generation"]==1'
copy=$(curl -fsS "${user[@]}" --json '{"op":"duplicate","revision":3,"generation":1}' "$core/api/capsules/counter/manage" | python3 -c 'import json,sys,uuid;p=json.load(sys.stdin);assert p["generation"]==0 and p["id"].isalnum();print(p["id"])')
curl -fsS "${user[@]}" --json '{"op":"delete","revision":1,"generation":0}' "$core/api/capsules/$copy/manage"
pg "INSERT INTO conversations(owner_id,id,title,created_at,updated_at,running) VALUES ($primary,'00000000-0000-4000-8000-000000000000','test',1,1,1)"
# Restore the three databases into new databases; retain the external bucket and key.
recovery() {
  printf '%s' "$token" | "$tmp/venv/bin/python" scripts/background_recovery.py "$core" "$1" "$tmp/runs.json"
}
recovery before
victim=$("${compose[@]}" ps -q core)
"${compose[@]}" kill -s SIGKILL core
test "$(docker wait "$victim")" = 137
# Inspect the stopped server's durable state, not just the last WebSocket frame.
# Exactly one detached-only conversation, one live approval and one held report.
pg "SELECT (SELECT count(*) FROM conversations WHERE running=2),
           (SELECT count(*) FROM conversation_entries WHERE stream='items'
              AND payload::jsonb#>>'{state,state}'='pending'),
           (SELECT string_agg(report->>'title', ',') FROM conversations,
              jsonb_array_elements(background_reports::jsonb) report)" | grep -Fxq '1|1|RecoveryKeep'
for db in unum hub vault; do
  pg "CREATE DATABASE restored_$db"
  "${compose[@]}" exec -T postgres pg_dump -U unum "$db" | "${compose[@]}" exec -T postgres psql -U unum -v ON_ERROR_STOP=1 -d "restored_$db" >/dev/null
done
export DATABASE_URL=postgres://unum:unum@postgres/restored_unum HUB_DATABASE_URL=postgres://unum:unum@postgres/restored_hub VAULT_DATABASE_URL=postgres://unum:unum@postgres/restored_vault
start
test "$("${compose[@]}" ps -q core)" != "$victim"
recovery after
restored=$(resources restored_)
[[ $restored == "$baseline" ]]
# Repeat guessed-ID probes against the restored databases and shared bucket.
for path in "attachments/$probe" 'capsules/counter/source?revision=2'; do
  status=$(curl -sS -o /dev/null -w '%{http_code}' "${other[@]}" "$core/api/$path")
  if [[ $path == capsules/* ]]; then
    # Missing revisions use the same Changed response as a stale revision.
    [[ $status == 409 ]]
    missing=$(curl -sS -o /dev/null -w '%{http_code}' "${other[@]}" "$core/api/capsules/absent/source?revision=2")
    [[ $missing == "$status" ]]
  else
    [[ $status == 404 ]]
  fi
done
curl -fsS "${other[@]}" "$core/api/capsules/-/library" | python3 -c 'import json,sys;assert not json.load(sys.stdin)'
test "$(curl -fsS "${other[@]}" "$core/api/attachments/$member_obj")" = member
curl -fsS "${other[@]}" "$core/api/envs" | python3 -c 'import sys,json;assert [r["name"] for r in json.load(sys.stdin)]==["member"]'
curl -fsS "${other[@]}" "$core/api/vault/secrets" | python3 -c 'import sys,json;assert [r["name"] for r in json.load(sys.stdin)]==["member"]'
# Counting replies alone wouldn't detect a duplicate in the same report batch.
"${compose[@]}" exec -T postgres psql -U unum -d restored_unum -Atc "
  SELECT payload::jsonb->>'content' FROM conversation_entries
    WHERE stream='history' AND payload::jsonb->>'role'='subagent_report'" |
  python3 -c 'import json,sys
reports=[r for line in sys.stdin for r in json.loads(line[line.index("["):])]
assert sorted((r["title"],r["status"]) for r in reports)==[("RecoveryFail","failed"),("RecoveryKeep","completed")],reports'
"${compose[@]}" exec -T postgres psql -U unum -d restored_unum -Atc "SELECT output_limit FROM model_catalog WHERE key='test-output'" | grep -Fxq 53123
curl -fsS "${user[@]}" "$core/api/envs" | python3 -c 'import json,sys; names={e["name"] for e in json.load(sys.stdin)}; assert "desktop" in names and "sandbox-1" not in names'
curl -fsS "${user[@]}" --json '{"revision":3,"fields":{}}' "$core/api/capsules/counter/run" | python3 -c 'import json,sys;assert json.load(sys.stdin)["html"]=="13"'
curl -fsS "${user[@]}" --json '{"revision":1,"fields":{}}' "$core/api/capsules/site/run" | python3 -c 'import json,sys;assert json.load(sys.stdin)["html"]=="<p>Restored</p>"'
curl -fsS "${user[@]}" "$core/api/capsules/-/library" | python3 -c '
import json,sys
rows={row["id"]:row for row in json.load(sys.stdin)}
for name in ("counter","site"):
    row=rows[name]
    assert row["has_view"] is True and row["tools"]==[] and "agent_tools" not in row
'
curl -fsS "${user[@]}" "$core/api/capsules/counter/history" | python3 -c 'import json,sys;assert [p["revision"] for p in json.load(sys.stdin)]==[3,2,1]'
curl -fsS "${user[@]}" "$core/api/capsules/counter/source?revision=2" | python3 -c 'import json,sys;assert json.load(sys.stdin)==dict(id="counter",title="Counter",revision=2,code="export default async ()=>0")'
"${compose[@]}" exec -T postgres psql -U unum -d restored_unum -Atc "SELECT id FROM capsule_ids WHERE id='$copy' EXCEPT SELECT id FROM capsule_projects EXCEPT SELECT id FROM capsule_history" | grep -Fxq "$copy"
test -n "$("${compose[@]}" ps -q sandbox)"
test "$(curl -fsS "${user[@]}" "$core/api/attachments/$probe")" = round-trip
"${compose[@]}" exec -T postgres psql -U unum -d restored_unum -Atc "SELECT running,payload FROM conversations JOIN conversation_entries ON conversation_id=id WHERE stream='items' AND id='00000000-0000-4000-8000-000000000000'" | grep -q '^0|.*Server restarted'
echo 'PostgreSQL restore, interrupted turn, S3 round trip and persistent unlink passed.'
