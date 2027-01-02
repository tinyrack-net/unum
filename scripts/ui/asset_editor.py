# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright", "pillow"]
# ///
"""Korean settings screenshots with local fixtures; never writes to the live server.

uv run scripts/ui/asset_editor.py http://127.0.0.1:38493 out/editor
"""

import asyncio
import io
import json
import pathlib
import re
import sys
import zipfile
from urllib.parse import parse_qs, urlsplit

from account_fixture import account as fixture_account, status as fixture_status
from PIL import Image, ImageChops
from playwright.async_api import async_playwright

BASE, OUT = sys.argv[1], pathlib.Path(sys.argv[2])
OUT.mkdir(exist_ok=True, parents=True)


def fixtures():
    skill = {
        "id": "writing",
        "name": "document-writing",
        "description": "회의록, 보고서, 안내문을 작성하거나 다듬을 때 사용합니다.",
        "enabled": True,
        "source": "agent",
        "directories": ["samples"],
        "metadata": "license: MIT\n",
        "revision": "v1",
        "updated_at": 1779000000,
        "body": "# 문서 작성\n\n먼저 **누가 읽을 문서인지** 확인합니다.\n\n## 작성 원칙\n\n- 핵심 내용을 첫 문단에 적습니다.\n- 낯선 용어는 쉬운 말로 풀어 씁니다.\n- 날짜와 수치를 원본과 대조합니다.\n\n## 참고 자료\n\n회의록은 `templates/meeting.md` 형식을 따릅니다.",
        "files": [
            {
                "path": "references/style.md",
                "content": "# 문체 가이드\n\n한 문장에 한 가지 내용만 담습니다.",
            },
            {"path": "references/examples/brief.md", "content": "# 요약"},
            {"path": "references/examples/report.md", "content": "# 보고서"},
            {
                "path": "templates/meeting.md",
                "content": "# 회의록\n\n## 결정 사항\n\n- \n\n## 다음 할 일\n\n담당자와 기한을 함께 기록합니다.",
            },
        ],
    }
    tools = {
        "weekly": {
            "entry": "src/report.js",
            "description": "이번 주 지출을 항목별로 정리합니다.",
            "inputSchema": {"type": "object"},
            "read": ["expenses/"],
        },
        "total": {
            "entry": "src/total.js",
            "description": "선택한 기간의 지출 합계를 계산합니다.",
            "inputSchema": {"type": "object"},
        },
    }
    files = {
        "capsule.json": json.dumps({"tools": tools}, ensure_ascii=False, indent=2),
        "src/report.js": "import total from './total.js';\n\n// 항목별 주간 지출 요약\nexport default function report({ items }) {\n  const categories = new Set(items.map(item => item.category));\n\n  return [...categories].map(category => {\n    const rows = items.filter(item => item.category === category);\n    return { category, amount: total({ items: rows }) };\n  });\n}\n",
        "src/total.js": "export default function total({ items }) {\n  return items.reduce((sum, item) => sum + item.amount, 0);\n}",
        "tests/total.js": "// 합계 확인\nassert(total({ items: [] }) === 0);",
    }
    return {
        "/api/status": fixture_status(),
        "/api/me": fixture_account(),
        "/api/projects": {"items": []},
        "/api/conversations/page": {"items": []},
        "/api/schedules/unread": 0,
        "/api/settings/features": {},
        "/api/settings/providers": {"providers": [], "presets": []},
        "/api/settings/skills": {"access": "read_write"},
        "/api/skills/writing": skill,
        "/api/skills": [
            skill,
            dict(
                skill,
                id="search",
                name="web-research",
                description="웹에서 정보를 찾고 출처를 확인합니다.",
                files=[],
            ),
            dict(
                skill,
                id="mail",
                name="email",
                description="이메일을 정리하고 답장을 작성합니다.",
                enabled=False,
                files=[],
            ),
        ],
        "/api/capsules": ["expenses", "calendar", "bookmarks"],
        "/api/capsules/-/library": [
            dict(
                id=name, title=name, revision=5 if name == "expenses" else 1,
                generation=0, has_view=False, has_browser=False, browser=False,
                internet=False, personal_data=False,
                tools=sorted(tools) if name == "expenses" else [],
            )
            for name in ("expenses", "calendar", "bookmarks")
        ],
        "/api/capsules/expenses": {
            "name": "expenses",
            "stored_keys": 3,
            "manifest": {"tools": tools},
            "files": files,
            "revision": 5,
            "source_id": "sample",
        },
    }


async def run(browser, mobile):
    size = "mobile" if mobile else "desktop"
    page = await browser.new_page(
        locale="ko-KR",
        viewport={"width": 390 if mobile else 1440, "height": 844 if mobile else 960},
    )
    data = fixtures()
    skill_body = data["/api/skills/writing"]["body"]
    errors = []
    writes = {}
    page.on("pageerror", lambda err: errors.append(str(err)))
    page.on(
        "console", lambda m: errors.append(m.text[:500]) if m.type == "error" else None
    )

    async def mock(route):
        key = urlsplit(route.request.url).path
        if key == "/api/capsules/-/library":
            params = parse_qs(urlsplit(route.request.url).query)
            if 'tools' not in params:
                rows = [c for c in data[key] if 'id' not in params or c['id'] in params['id']]
                await route.fulfill(json={"items": rows})
                return
        if key == "/api/skills/writing/export":
            buffer = io.BytesIO()
            with zipfile.ZipFile(buffer, "w") as archive:
                for f in data["/api/skills/writing"]["files"]:
                    archive.writestr("document-writing/" + f["path"], f["content"])
            await route.fulfill(body=buffer.getvalue(), content_type="application/zip")
            return
        if route.request.method == "PUT":
            body = route.request.post_data_json
            writes[key] = body
            if key.endswith("/sources"):
                assert "capsule.json" not in body["files"] and body["revision"] == 5
                await route.fulfill(status=204)
                return
            data[key].update(body)
        await route.fulfill(json=data.get(key, []))

    await page.route("**/api/**", mock)
    await page.route_web_socket(re.compile(".*"), lambda ws: None)
    await page.add_init_script(
        "localStorage.setItem('flutter.core.url', JSON.stringify(location.origin));localStorage.setItem('flutter.core.token', JSON.stringify('fixture'));"
    )
    root = page.locator("flt-semantics-host")

    async def goto(path):
        await page.goto(BASE + ("/" if path.startswith("capsules") else "/settings/") + path)
        await page.wait_for_selector(
            "flt-semantics-placeholder", state="attached", timeout=12000
        )
        await page.evaluate(
            "document.querySelector('flt-semantics-placeholder').click()"
        )
        await page.wait_for_timeout(700)

    async def click(name):
        await root.get_by_role(
            "button", name=re.compile("^" + re.escape(name) + "(?:$|\\s)")
        ).first.click(timeout=3500)
        await page.wait_for_timeout(400)

    async def shot(name):
        await page.mouse.move(1, 1)
        for scheme in ("light", "dark"):
            await page.emulate_media(color_scheme=scheme)
            await page.wait_for_timeout(330)
            await page.screenshot(path=OUT / f"{name}-{size}-{scheme}.png")
        print(size, name, flush=True)

    try:
        if not mobile:
            # Flutter semantics moves DOM focus away from the IME proxy.
            await page.goto(BASE + "/settings/skills/new")
            await page.emulate_media(color_scheme="dark")
            await page.wait_for_selector("flt-semantics-placeholder", state="attached")
            await page.wait_for_timeout(1100)
            await page.mouse.click(850, 320)
            await page.wait_for_function("document.activeElement.value !== undefined")
            await page.keyboard.insert_text("# ")
            await page.keyboard.insert_text("안")
            ime = await page.context.new_cdp_session(page)

            async def compose(text):
                await ime.send("Input.imeSetComposition", dict(text=text, selectionStart=1, selectionEnd=1))
                await page.evaluate("new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)))")
                assert (await page.evaluate("document.activeElement.value")).endswith("안" + text)
                return Image.open(io.BytesIO(await page.screenshot())).convert("RGB")

            first = await compose("ㄷ")
            second = await compose("ㄴ")
            second.save(OUT / "05-composing.png")
            # Ignore a blinking vertical caret. Two letters must differ in width as well as height of ink.
            bounds = ImageChops.difference(first, second).getbbox()
            assert bounds and bounds[2] - bounds[0] > 3, "indistinguishable Hangul glyphs"
            await compose("녀")
            await compose("녕")
            await ime.send("Input.insertText", dict(text="녕"))
            await page.keyboard.insert_text("하세요")
            assert (await page.evaluate("document.activeElement.value")).endswith("# 안녕하세요")
        await goto("skills")
        await shot("01-skills")
        assert "ZIP 가져오기" in await root.aria_snapshot()
        await click("새 스킬")
        await page.wait_for_url("**/settings/skills/new",timeout=4000)
        await shot("05-new-skill")
        assert not await root.get_by_role("button", name="더 보기", exact=True).count()
        assert "SKILL.md" not in await root.aria_snapshot()
        await click("참고 파일 추가")
        await shot("05-reference")
        await click("취소")
        await goto("skills/writing")
        await shot("02-skill")
        await click("더 보기")
        await shot("02-options")
        menu = await root.get_by_role("dialog").aria_snapshot()
        assert "SKILL.md" not in menu and "저장된 스킬 ZIP 다운로드" in menu and "스킬 삭제" in menu
        await page.keyboard.press("Escape")
        await page.wait_for_timeout(400)
        snapshot = await root.aria_snapshot()
        assert "언제 사용하나요?" in snapshot and "SKILL.md" not in snapshot
        await click("참고 파일")
        await shot("03-files")
        await root.get_by_role("button", name="references/style.md", exact=True).click(timeout=3500)
        await root.get_by_role("dialog").wait_for()
        await shot("04-reference")
        field = root.get_by_role("textbox").last
        await field.click(timeout=3500)
        await page.keyboard.press("ControlOrMeta+a")
        await page.keyboard.insert_text("짧고 명확한 문장으로 작성합니다.")
        await click("완료")
        assert not writes
        await click("저장")
        saved = writes["/api/skills/writing"]
        assert saved["body"] == skill_body and saved["directories"] == ["samples"]
        assert "metadata" not in saved and saved["revision"] == "v1" and saved["enabled"]
        files = {f["path"]: f["content"] for f in saved["files"]}
        assert len(files) == 4 and files["references/style.md"] == "짧고 명확한 문장으로 작성합니다."
        if not mobile:
            await click("더 보기")
            async with page.expect_download(timeout=6500) as exported:
                await click("저장된 스킬 ZIP 다운로드")
            archive = await exported.value
            assert archive.suggested_filename == "document-writing.zip"
            with zipfile.ZipFile(await archive.path()) as z:
                assert z.read("document-writing/references/style.md").decode() == files["references/style.md"]
        await goto("capsules")
        await shot("06-capsules")
        await goto("capsules/expenses/manage")
        await shot("07-capsule")
        source = root.get_by_role("button", name=re.compile("^소스 파일"))
        await source.first.click(timeout=3500)
        await page.wait_for_timeout(500)
        assert "report.js" in await root.aria_snapshot()
        await shot("08-source")
        if mobile:
            await click("report.js")
            await shot("09-tree")
        else:
            await click("파일 작업")
            await shot("08-actions")
            await page.keyboard.press("Escape")
            await click("검색")
            await shot("10-find")
            await click("닫기")
            await click("파일 추가")
            field = root.get_by_role("textbox").last
            await field.click(timeout=2500)
            await page.keyboard.insert_text("src/extra.js")
            await page.keyboard.press("Enter")
            await page.wait_for_timeout(400)
            await click("저장")
            assert "src/extra.js" in writes["/api/capsules/expenses/sources"]["files"]
        assert not errors, errors
    except Exception:
        print(size, errors, (await root.aria_snapshot())[-2000:], flush=True)
        raise
    finally:
        await page.close()


async def main():
    async with async_playwright() as p:
        browser = await p.chromium.launch()
        await asyncio.gather(run(browser, False), run(browser, True))
        await browser.close()


asyncio.run(main())
