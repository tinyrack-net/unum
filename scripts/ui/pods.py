# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright", "httpx"]
# ///
"""Isolated real-server capsule walkthrough. Run from repository root after web and server builds."""

import json
import os
import re
import sqlite3
import subprocess
import tempfile
from pathlib import Path

import httpx
from playwright.sync_api import expect, sync_playwright

OUT = Path("out/pod-browser")
OUT.mkdir(parents=True, exist_ok=True)
ROOT = Path("examples/pods/ledger")
FILES = {
    str(p.relative_to(ROOT)): p.read_text() for p in ROOT.rglob("*") if p.is_file()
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
    page.add_script_tag(path="app/web/pod_host.js")
    for online, wrong_type in [(False, False), (True, False), (True, True)]:
        page.evaluate(
            """([internet,wrong])=>{
              window.closePod?.(); document.body.replaceChildren();
              const frame=document.createElement('iframe');
              const assets={internet,html:'<link rel="stylesheet" href="./app.css"><script src="/app.js"></script><script src="app.js"></script><script src="https://cdn.example.org/a.js"></script><link rel="stylesheet" href="https://cdn.example.org/b.css"><main></main>',
                css:'main{margin:9px}',js:`document.querySelector('main').textContent+=window.marker||'offline'`};
              window.paths=[];
              window.closePod=unumMountPod(frame,JSON.stringify(assets),async data=>{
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
    with sqlite3.connect(db) as con:
        con.execute("INSERT INTO capsule_ids(owner_id,id) VALUES ('00000000-0000-4000-8000-000000000001',?)", (key,))
        con.execute(
            "INSERT INTO capsule_projects(owner_id,id,title,code,files) VALUES ('00000000-0000-4000-8000-000000000001',?,?,?,?)",
            (key, title, "", json.dumps(FILES)),
        )
        con.execute(
            "INSERT INTO capsule_history(owner_id,id,revision,title,code,files) VALUES('00000000-0000-4000-8000-000000000001',?,1,?,?,'{}')",
            (key, "모아 · 이전 버전", "export default async () => '<p>이전 버전</p>'"),
        )
        con.execute("UPDATE capsule_projects SET revision=2 WHERE id=?", (key,))
    api = "/api/capsules/" + key
    total = 0
    for generation, (item, amount) in enumerate(SEED):
        client.post(
            api + "/run",
            json={
                "revision": 2,
                "generation": generation,
                "fields": {"action": "add", "item": item, "amount": str(amount)},
            },
        ).raise_for_status()
        total += amount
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
        page.goto(base + "/settings/capsules/" + key)
        page.locator("flt-semantics-placeholder").evaluate("el=>el.click()")

    def btn(label):
        return page.locator("flt-semantics-host").get_by_role(
            "button", name=label, exact=True
        )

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
        net = page.get_by_role("switch", name=re.compile("인터넷"))
        net.click()
        allow = btn("위험을 이해하고 허용")
        allow.wait_for()
        shot("internet-warning")
        btn("취소").click()
        expect(allow).to_have_count(0)
        launch.click()
        confirm = btn("허용하고 열기")
        confirm.wait_for()
        shot("02-warning")
        btn("취소").click()
        expect(confirm).to_have_count(0)
        assert not page.locator("iframe").count()
        launch.click()
        confirm.click()
        pod = page.frame_locator("iframe")
        expect(pod.locator("#total")).to_have_text(f"{total:,}원")
        frame = next(f for f in page.frames if f.url == "about:srcdoc")
        assert frame.evaluate(
            """()=>{try{parent.document.title;return false}catch{}try{localStorage.length;return false}catch{}return self.origin==='null' && document.documentElement.scrollWidth<=innerWidth}"""
        )
        assert frame.evaluate(
            """async()=>{try{await fetch('https://cdn.example.org/test.js');return false}catch{return true}}"""
        )
        shot("04-home")
        pod.locator("#filters").get_by_text("교통", exact=True).click()
        expect(pod.locator("#list li")).to_have_count(2)
        shot("05-filter")
        pod.locator("#filters").get_by_text("전체", exact=True).click()
        pod.locator("#sort").select_option(label="높은 금액순")
        expect(pod.locator("#list li").first).to_contain_text("마트")
        shot("06-sort")
        pod.locator("#summary").click()
        expect(pod.locator("#insights")).to_be_visible()
        shot("07-insights")
        if w < 600:
            frame.evaluate("window.scrollTo(0,document.body.scrollHeight)")
            shot("08-breakdown")
        pod.locator("#add").click()
        pod.locator("#item").fill("저녁 식사")
        pod.locator("#amount").fill("18500")
        shot("09-add")
        pod.locator("#save").click()
        total += 18500
        expect(pod.locator("#total")).to_have_text(f"{total:,}원")
        expect(pod.locator("#list li").first).to_contain_text("저녁")
        shot("10-saved")
        visit()
        btn("캡슐 열기").click()
        expect(pod.locator("#total")).to_have_text(f"{total:,}원")
        page.get_by_role("button", name=re.compile("뒤로|돌아")).first.click()
        expect(page.locator("iframe")).to_have_count(0)
        expect(launch).to_be_enabled()
        shot("03-approved")
        if mode == "desktop":
            # Another client revokes while the viewer is open. The next request must fail closed.
            launch.click()
            expect(pod.locator("#total")).to_have_text(f"{total:,}원")
            summary = next(v for v in client.get("/api/capsules/-/library").json() if v["id"] == key)
            client.put(
                api + "/permissions",
                json={
                    "revision": summary["revision"],
                    "browser": True,
                    "internet": False,
                    "personal_data": False,
                },
            ).raise_for_status()
            page.frames[-1].evaluate("void fetch('/api/expenses')")
            expect(page.locator("iframe")).to_have_count(0)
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
        btn("권한").click()
        expect(page.get_by_role("switch")).to_have_count(2)
        expect(page.locator("iframe")).to_have_count(0)
        btn("뒤로").last.click()
        btn(name).click()
        expect(pod.locator("#total")).to_have_text(f"{total:,}원")
        shot("direct-launch")
        btn("뒤로").last.click()
        options.wait_for()
        expect(page.locator("iframe")).to_have_count(0)
        options.click()
        shot("menu")
        btn("버전 기록").click()
        btn("소스 파일 server.js").wait_for()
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
            and row["generation"] == 0
            and row["browser"]
            and not row["internet"]
            and row["personal_data"] is False
            and row["has_view"] is True
            and row["tools"] == []
            and "agent_tools" not in row
            for row in copies
        )
        assert not page.locator("iframe").count()
        # Keep permission revisions independent of the walkthrough above.
        visit()
        personal = page.get_by_role("switch", name=re.compile("^개인 데이터 액세스"))
        expect(personal).not_to_be_checked()
        expect(switch).to_have_count(0)
        net.click()
        allow.click()
        expect(net).to_be_checked()
        personal.click()
        allow.wait_for()
        shot("personal-data-warning")
        btn("취소").click()
        expect(allow).to_have_count(0)
        expect(personal).not_to_be_checked()
        personal.click()
        allow.click()
        expect(personal).to_be_checked()
        expect(switch).to_have_count(0)
        expect(net).to_be_checked()
        expect(launch).to_be_enabled()
        summary = next(v for v in client.get("/api/capsules/-/library").json() if v["id"] == key)
        assert (
            summary["personal_data"] is True
            and summary["browser"]
            and summary["internet"]
        )
        shot("personal-data-approved")
        launch.click()
        expect(pod.locator("#total")).to_have_text(f"{total:,}원")
        frame = next(f for f in page.frames if f.url == "about:srcdoc")
        assert frame.evaluate("""async () => typeof env === 'undefined' && typeof UNUM === 'undefined'
            && typeof tools === 'undefined' && (await fetch('/api/notes')).status === 404""")
        assert frame.evaluate(
            "async()=> (await fetch('https://127.0.0.1/')).status===502"
        )
        page.get_by_role("button", name=re.compile("뒤로|돌아")).first.click()
        expect(page.locator("iframe")).to_have_count(0)
        personal.click()
        expect(personal).not_to_be_checked()
        expect(switch).to_have_count(0)
        expect(net).to_be_checked()
        print(key, "PASS", total)
    except Exception:
        print(page.locator("body").aria_snapshot()[-850:])
        print([f.url.split("?")[0] for f in page.frames])
        shot("failure")
        raise
    finally:
        page.close()


def run():
    with tempfile.TemporaryDirectory() as tmp:
        env = {
            "PATH": os.environ["PATH"],
            "CORE_LISTEN": "127.0.0.1:0",
            "CORE_DATA_DIR": tmp,
            "CORE_WEB_DIR": "app/build/web",
            "CORE_SETUP_CODE": "TEST-ONLY",
            "RUST_LOG": "unum_server=info",
        }
        proc = subprocess.Popen(
            ["target/debug/unum-server"],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
        )
        try:
            for line in proc.stdout:
                m = re.search("127[.]0[.]0[.]1:[0-9]+", line)
                if m and "listening" in line:
                    break
            else:
                raise RuntimeError("No server")
            base = "http://" + m[0]
            with (
                httpx.Client(base_url=base, trust_env=False) as client,
                sync_playwright() as pw,
            ):
                token = (
                    client.post(
                        "/api/setup",
                        json={
                            "email":"admin@localhost.invalid", "setup_code": "TEST-ONLY",
                            "password": "00000000",
                            "device_name": "pod-test",
                            "provider": {
                                "name": "Test",
                                "preset": "custom",
                                "base_url": "https://invalid.example/v1",
                                "model": "test",
                            },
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
                            Path(tmp) / "core.db",
                            mode,
                            w,
                            h,
                            theme,
                        )
                browser.close()
        finally:
            proc.terminate()
            proc.wait(timeout=10)


if __name__ == "__main__":
    run()
