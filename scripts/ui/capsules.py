# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright", "httpx", "psycopg[binary]>=3.2"]
# ///
"""Isolated real-server capsule walkthrough. Run from repository root after web and server builds.

Requires a fresh NATIVE_PG_ROOT/ui-capsules fixture (see scripts/native_stack.py).
Run with uv run scripts/ui/capsules.py. Never reuse a claimed fixture."""

import json
import os
import re
import sys
import tempfile
from contextlib import ExitStack
from pathlib import Path

import httpx
import psycopg
from playwright.sync_api import expect, sync_playwright

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from native_stack import _environment, _postgres, _start, vault_key

OUT = Path("out/capsule-browser")
OUT.mkdir(parents=True, exist_ok=True)
ROOT = Path("examples/capsules/ledger")
FILES = {
    p.relative_to(ROOT).as_posix(): p.read_text(encoding="utf-8") for p in ROOT.rglob("*") if p.is_file()
}
SEED = [
    ("점심 식사", 12500),
    ("지하철", 1550),
    ("아이스 커피", 4800),
    ("마트 장보기", 36500),
    ("영화 관람", 15000),
    ("택시", 9600),
    ("서점", 17800),
]


def dependencies(browser):
    # No live network in the regression suite. Exercise the shared WebView
    # bootstrap with a synthetic bridge, including offline and MIME failures.
    page = browser.new_page()
    # Give the sandbox a real parent origin without resolving or fetching any URL.
    page.route("**/*", lambda route: route.abort())
    page.route("https://capsule.invalid/", lambda route: route.fulfill(body="<body></body>", content_type="text/html"))
    page.goto("https://capsule.invalid/")
    page.add_script_tag(path="app/web/capsule_host.js")
    for online, wrong_type in [(False, False), (True, False), (True, True)]:
        page.evaluate(
            """([internet,wrong])=>{
              window.closeCapsule?.(); document.body.replaceChildren();
              const frame=document.createElement('iframe');
              const assets={internet,html:'<link rel="stylesheet" href="./app.css"><script src="/app.js"></script><script src="app.js"></script><script src="https://cdn.example.org/a.js"></script><link rel="stylesheet" href="https://cdn.example.org/b.css"><main></main>',
                css:'main{margin:9px}',js:`document.querySelector('main').textContent+=window.marker||'offline'`};
              window.paths=[];
              window.closeCapsule=unumMountCapsule(frame,JSON.stringify(assets),async data=>{
                const path=JSON.parse(data)[2]; paths.push(path);
                return JSON.stringify(path.endsWith('.js')?
                  [200,wrong?'text/plain':'text/javascript',"window.marker='ready'"]:
                  [200,'text/css','main{padding:17px}']);
              },()=>{});
              document.body.append(frame);
            }""",
            [online, wrong_type],
        )
        frame = page.frame_locator("iframe")
        if wrong_type:
            expect(frame.locator("body")).to_contain_text("Could not load")
        else:
            expect(frame.locator("main")).to_have_text("ready" if online else "offline")
            expect(frame.locator("main")).to_have_css("margin-top", "9px")
            expect(frame.locator("main")).to_have_css(
                "padding-top", "17px" if online else "0px"
            )
        assert page.evaluate("paths.length") == (
            1 if wrong_type else 2 if online else 0
        )
    page.close()


def test(browser, base, client, token, db, mode, w, h, theme):
    key = mode + "-" + theme
    title = f"모아 · 지출 노트 {len(client.get('/api/capsules/-/library').json()) + 1}"
    with psycopg.connect(db, connect_timeout=5, client_encoding="UTF8") as con:
        account = con.execute(
            "SELECT id FROM public.accounts WHERE is_primary=1 AND email=%s "
            "AND current_database()='unum' AND current_user='unum'",
            ("admin@localhost.invalid",),
        ).fetchone()
        if not account:
            raise RuntimeError("Missing synthetic primary owner in the ui-capsules fixture")
        owner = account[0]
        con.execute("INSERT INTO public.capsule_ids(owner_id,id) VALUES (%s,%s)", (owner, key))
        con.execute(
            "INSERT INTO public.capsule_projects(owner_id,id,title,code,files,revision,epoch) "
            "VALUES (%s,%s,%s,'',%s,2,gen_random_uuid()::text)",
            (owner, key, title, json.dumps(FILES)),
        )
        con.execute(
            "INSERT INTO public.capsule_history(owner_id,id,revision,title,code,files) "
            "VALUES (%s,%s,1,%s,%s,'{}')",
            (owner, key, "모아 · 이전 버전", "export default async () => '<p>이전 버전</p>'"),
        )
    api = "/api/capsules/" + key
    page = browser.new_page(
        viewport={"width": w, "height": h},
        locale="ko-KR",
        color_scheme=theme,
        has_touch=w < 600,
        service_workers="block",
    )
    page.set_default_timeout(9500)
    page.on("pageerror", lambda error: print("page error", str(error)[:130]))

    def shot(name):
        page.wait_for_timeout(340)
        page.screenshot(path=OUT / f"{key}-{name}.png")

    def visit():
        page.goto(base + "/capsules/" + key + "/manage")
        page.locator("flt-semantics-placeholder").evaluate("el=>el.click()")

    def btn(label):
        return page.locator("flt-semantics-host").get_by_role(
            "button", name=label, exact=True
        )

    def summary():
        library = client.get("/api/capsules/-/library").raise_for_status().json()
        return next(row for row in library if row["id"] == key)

    def check_access():
        access = client.get(api + "/access").raise_for_status().json()
        assert access["source_revision"] == summary()["revision"]
        for scope in ("tools", "network", "credentials", "environments", "profiles"):
            assert access[scope] == {}

    try:
        page.goto(base + "/")
        page.evaluate(
            """token=>{localStorage.setItem('flutter.core.url',JSON.stringify(location.origin)); localStorage.setItem('flutter.core.token',JSON.stringify(token))}""",
            token,
        )
        visit()
        switch = page.get_by_role("switch", name=re.compile("JavaScript"))
        launch = btn("캡슐 열기")
        launch.wait_for()
        expect(switch).to_have_count(0)
        assert not page.locator("iframe").count()
        shot("01-default")
        # Run now covers public GET; personal resources require explicit declarations.
        retired = page.get_by_role("switch", name=re.compile("인터넷|개인 데이터 액세스"))
        expect(retired).to_have_count(0)
        original = summary()
        assert original["run_allowed"] and original["internet"] and not original["browser"]
        assert not original["personal_data"] and original["revision"] == 2 and "generation" not in original
        check_access()
        launch.click()
        confirm = btn("허용하고 열기")
        confirm.wait_for()
        expect(page.get_by_text(re.compile("JavaScript.*인터넷"))).to_be_visible()
        shot("02-warning")
        btn("취소").click()
        expect(confirm).to_have_count(0)
        assert summary() == original
        assert not page.locator("iframe").count()
        launch.click()
        confirm.click()
        capsule = page.frame_locator("iframe")
        expect(capsule.locator("#total")).to_have_text("0원")
        frame = next(f for f in page.frames if f.url == "about:srcdoc")
        assert frame.evaluate(
            """()=>{try{parent.document.title;return false}catch{}return self.origin==='null' && localStorage===undefined && indexedDB===undefined && document.documentElement.scrollWidth<=innerWidth}"""
        )
        assert frame.evaluate(
            """async()=>{try{await fetch('https://cdn.example.org/test.js',{method:'POST'});return false}catch{return true}}"""
        )
        # Enter the fixture through the actual view. Only this frame retains rows.
        total = 0
        for item, amount in SEED:
            capsule.locator("#add").click()
            capsule.locator("#item").fill(item)
            capsule.locator("#amount").fill(str(amount))
            capsule.locator("#save").click()
            total += amount
            expect(capsule.locator("#total")).to_have_text(f"{total:,}원")
        shot("04-home")
        capsule.locator("#filters").get_by_text("교통", exact=True).click()
        expect(capsule.locator("#list li")).to_have_count(2)
        shot("05-filter")
        capsule.locator("#filters").get_by_text("전체", exact=True).click()
        capsule.locator("#sort").select_option(label="높은 금액순")
        expect(capsule.locator("#list li").first).to_contain_text("마트")
        shot("06-sort")
        capsule.locator("#summary").click()
        expect(capsule.locator("#insights")).to_be_visible()
        shot("07-insights")
        if w < 600:
            frame.evaluate("window.scrollTo(0,document.body.scrollHeight)")
            shot("08-breakdown")
        capsule.locator("#add").click()
        capsule.locator("#item").fill("저녁 식사")
        capsule.locator("#amount").fill("18500")
        shot("09-add")
        capsule.locator("#save").click()
        total += 18500
        expect(capsule.locator("#total")).to_have_text(f"{total:,}원")
        expect(capsule.locator("#list li").first).to_contain_text("저녁")
        shot("10-calculated")
        assert summary()["revision"] == original["revision"] + 1
        response = client.post(api + "/http", json={
            "revision": summary()["revision"], "request": {"method": "GET", "path": "/api/expenses"}
        }).raise_for_status().json()
        assert json.loads(response["response"]["body"]) == {"total": 0, "items": []}
        total = 0  # All subsequent launches must be empty.
        visit()
        btn("캡슐 열기").click()
        expect(capsule.locator("#total")).to_have_text(f"{total:,}원")
        page.get_by_role("button", name=re.compile("뒤로|돌아")).first.click()
        expect(page.locator("iframe")).to_have_count(0)
        expect(launch).to_be_enabled()
        shot("03-approved")
        if mode == "desktop":
            # Another client revokes while the viewer is open. The next request must fail closed.
            launch.click()
            expect(capsule.locator("#total")).to_have_text(f"{total:,}원")
            approved = summary()
            client.put(
                api + "/permissions",
                json={
                    "revision": approved["revision"],
                    "browser": False,
                    "internet": False,
                    "personal_data": False,
                },
            ).raise_for_status()
            page.frames[-1].evaluate("void fetch('/api/expenses')")
            expect(page.locator("iframe")).to_have_count(0)
            assert not summary()["browser"]
            shot("11-revoked")
        page.goto(base + "/capsules")
        page.locator("flt-semantics-placeholder").evaluate("el=>el.click()")
        name = title
        options = btn(name + " 옵션").first
        options.wait_for()
        shot("list")
        expect(page.locator("iframe")).to_have_count(0)
        # A fresh click is the only launch signal. Management never mounts a frame.
        options.click()
        btn("도구 및 네트워크").click()
        expect(page.get_by_text("요청한 권한이 없습니다.")).to_be_visible()
        expect(page.get_by_role("switch")).to_have_count(0)
        expect(page.locator("iframe")).to_have_count(0)
        btn("뒤로").last.click()
        btn(name).click()
        if mode == "desktop":
            confirm.click()
        expect(capsule.locator("#total")).to_have_text(f"{total:,}원")
        shot("direct-launch")
        btn("뒤로").last.click()
        options.wait_for()
        expect(page.locator("iframe")).to_have_count(0)
        options.click()
        shot("menu")
        btn("버전 기록").click()
        btn("소스 파일 server.js").wait_for()
        btn("소스 검토").wait_for()
        shot("source")
        page.get_by_role("button", name=re.compile("버전 #")).click()
        page.get_by_text(re.compile("#1 · 모아")).last.click()
        btn("버전 복원").wait_for()
        shot("history")
        btn("버전 복원").click()
        btn("취소").last.wait_for()
        shot("restore")
        btn("취소").last.click()
        btn("닫기").last.click()
        options.click()
        btn("소스만 복제").click()
        btn("복제").wait_for()
        shot("copy")
        btn("취소").last.click()
        options.click()
        btn("정보 편집").click()
        btn("취소").last.wait_for()
        shot("rename")
        btn("취소").last.click()
        options.click()
        btn("삭제").click()
        btn("취소").last.wait_for()
        shot("delete")
        btn("취소").last.click()
        options.click()
        export = "소스 내보내기 (.json)"
        btn(export).click()
        btn("취소").last.wait_for()
        shot("export")
        with page.expect_download() as download:
            btn(export).last.click()
        data = download.value.path().read_bytes()
        source = json.loads(data)
        assert source == {"format": "unum-capsule-v1", "title": name, "files": FILES}
        (OUT / f"{key}.json").write_bytes(data)
        label = "캡슐 가져오기 (.json)"
        btn("보기").click()
        with page.expect_file_chooser() as chooser:
            btn(label).click()
        chooser.value.set_files(
            {"name": "moa.json", "mimeType": "application/json", "buffer": data}
        )
        btn("취소").last.wait_for()
        shot("import")
        btn(label).last.click()
        expect(btn(name)).to_have_count(2)
        shot("imported")
        copies = client.get("/api/capsules/-/library").json()
        assert any(
            row["id"] != key
            and row["title"] == name
            and row["revision"] == 1 and "generation" not in row
            and not row["browser"]
            and row["run_allowed"] and row["internet"]
            and row["personal_data"] is False
            and row["has_view"] is True
            and row["tools"] == []
            and "agent_tools" not in row
            for row in copies
        )
        assert not page.locator("iframe").count()
        visit()
        expect(retired).to_have_count(0)
        expect(switch).to_have_count(0)
        btn("연결된 계정").click()
        expect(page.get_by_text("이 캡슐은 계정을 요청하지 않습니다.")).to_be_visible()
        shot("accounts-empty")
        btn("뒤로").last.click()
        check_access()
        approved = summary()
        assert not approved["personal_data"] and approved["browser"] and approved["internet"]
        expect(launch).to_be_enabled()
        launch.click()
        expect(capsule.locator("#total")).to_have_text(f"{total:,}원")
        frame = next(f for f in page.frames if f.url == "about:srcdoc")
        assert frame.evaluate("""async () => typeof env === 'undefined' && typeof UNUM === 'undefined'
            && typeof tools === 'undefined' && (await fetch('/api/notes')).status === 404""")
        # No declared network origin: authorization fails before transport.
        assert frame.evaluate("""async () => {
            const r = await fetch('https://127.0.0.1/');
            return [r.status, await r.json()];
        }""") == [400, {"error": "Capsule request failed"}]
        page.get_by_role("button", name=re.compile("뒤로|돌아")).first.click()
        expect(page.locator("iframe")).to_have_count(0)
        expect(retired).to_have_count(0)
        expect(switch).to_have_count(0)
        assert summary() == approved
        print(key, "PASS", total)
    except Exception:
        print(page.locator("body").aria_snapshot()[-850:])
        print([f.url.split("?")[0] for f in page.frames])
        shot("failure")
        raise
    finally:
        page.close()


def run():
    server = Path("target/debug/unum-server.exe" if os.name == "nt" else "target/debug/unum-server").resolve()
    web = Path("app/build/web").resolve()
    if not server.is_file() or not (web / "index.html").is_file():
        raise RuntimeError("Build the native server and web client first")
    # libpq's PGHOSTADDR or PGSERVICE must not redirect the fixture connection.
    if any(name.upper().startswith("PG") for name in os.environ):
        raise RuntimeError("Run ui-capsules without inherited PG* connection settings")
    with tempfile.TemporaryDirectory() as tmp, ExitStack() as cleanup:
        work = Path(tmp)
        env, _ = _environment(os.environ, work)
        env.update(_postgres(os.environ, "ui-capsules"), VAULT_KEY_FILE=vault_key(work))
        env.update(CORE_SETUP_CODE="TEST-ONLY", BROWSER_BACKEND="disabled", RUST_LOG="unum_server=info")
        port = _start(
            cleanup, work, env, "unum-server",
            [str(server), "--listen", "127.0.0.1:0", "--data-dir", str(work / "data"), "--web-dir", str(web)],
            server=True,
        )
        base = f"http://127.0.0.1:{port}"
        with (
            httpx.Client(base_url=base, trust_env=False) as client,
            sync_playwright() as pw,
        ):
            token = (
                client.post(
                    "/api/setup",
                    json={
                        "email": "admin@localhost.invalid",
                        "setup_code": "TEST-ONLY",
                        "password": "00000000",
                        "device_name": "capsule-test",
                        "permission_mode": "smart",
                    },
                )
                .raise_for_status()
                .json()["token"]
            )
            client.headers["Authorization"] = "Bearer " + token
            browser = pw.chromium.launch()
            dependencies(browser)
            for mode, w, h in [("desktop", 1340, 920), ("mobile", 390, 844)]:
                for theme in ["light", "dark"]:
                    test(
                        browser,
                        base,
                        client,
                        token,
                        env["DATABASE_URL"],
                        mode,
                        w,
                        h,
                        theme,
                    )
            browser.close()


if __name__ == "__main__":
    run()
