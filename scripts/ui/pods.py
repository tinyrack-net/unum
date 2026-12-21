# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright", "httpx"]
# ///
"""Isolated real-server Pod walkthrough. Run from repository root after web and server builds."""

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


def test(browser, base, client, token, db, mode, w, h, theme):
    key = mode + "-" + theme
    with sqlite3.connect(db) as con:
        con.execute(
            "INSERT INTO pods(id,title,code,files) VALUES (?,?,?,?)",
            (key, "모아 · 지출 노트", "", json.dumps(FILES)),
        )
    api = "/api/pods/" + key
    total = 0
    for generation, (item, amount) in enumerate(SEED):
        client.post(
            api + "/run",
            json={
                "revision": 1,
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
        page.goto(base + "/settings/pods/" + key)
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
        switch.wait_for()
        assert not page.locator("iframe").count()
        shot("01-default")
        switch.click()
        confirm = btn("위험을 이해하고 JavaScript 허용")
        confirm.wait_for()
        shot("02-warning")
        btn("취소").click()
        expect(confirm).to_have_count(0)
        assert not page.locator("iframe").count()
        switch.click()
        confirm.click()
        launch = btn("포드 열기")
        expect(launch).to_be_enabled()
        shot("03-approved")
        launch.click()
        pod = page.frame_locator("iframe")
        expect(pod.locator("#total")).to_have_text(f"{total:,}원")
        frame = next(f for f in page.frames if f.url == "about:srcdoc")
        assert frame.evaluate(
            """()=>{try{parent.document.title;return false}catch{}try{localStorage.length;return false}catch{}return self.origin==='null' && document.documentElement.scrollWidth<=innerWidth}"""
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
        btn("포드 열기").click()
        expect(pod.locator("#total")).to_have_text(f"{total:,}원")
        page.get_by_role("button", name=re.compile("뒤로|돌아")).first.click()
        expect(page.locator("iframe")).to_have_count(0)
        switch.click()
        expect(launch).to_be_disabled()
        if mode == "desktop":
            # Another client revokes while the viewer is open. The next request must fail closed.
            switch.click()
            confirm.click()
            launch.click()
            expect(pod.locator("#total")).to_have_text(f"{total:,}원")
            summary = next(v for v in client.get("/api/pods").json() if v["id"] == key)
            client.put(
                api + "/permissions",
                json={
                    "revision": summary["revision"],
                    "browser": False,
                    "capsule_names": False,
                },
            ).raise_for_status()
            page.frames[-1].evaluate("void fetch('/api/expenses')")
            expect(page.locator("iframe")).to_have_count(0)
            shot("11-revoked")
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
                            "setup_code": "TEST-ONLY",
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
