# UI debugging

## Capture first

Use the app's real widgets and in-process demo backend without a live account,
Docker, deploy/.env or localhost:7000. Install Playwright Chromium if needed
(uv run --with playwright playwright install chromium).

```bash
scripts/capture chat.new settings.mcp
scripts/capture chat.streaming --device mobile --theme dark
scripts/capture env.loading env.error settings.mcp.empty
scripts/capture chat.new --before out/captures/<previous-id>
scripts/capture chat.new --watch --device mobile --theme light
scripts/capture chat.new --widget
```

Use IDs from Scenario.all in app/lib/src/demo/demo_panel.dart (including
settings.<category-slug>). For example chat.approval, chat.markdown,
chat.attachments, env.default, auth.setup, settings.scheduled-tasks.
Use a separate argument per scenario; device and theme accept comma lists.
Default: desktop 1280×800 and mobile 390×844 in light and dark. Inspect the
PNGs, then share out/captures/<id>/overview.png. The manifest records dimensions,
mode, elapsed seconds and optional pixel-change bounds. Compare images show
before, after and absolute difference in that order. Compare like-for-like;
animations and dynamic data can differ without a regression.

* Default: a dedicated profile build cached per checkout, served briefly on
  loopback to isolated Playwright Chromium contexts. --rebuild bypasses the
  cache (use after editing external package sources). Cold builds can be slow.
* --watch: hold the debug web compiler in the foreground while editing Dart.
  Enter requests a hot restart and captures again; q or EOF closes it. Restart
  the command after dependency/asset changes. One capture command per checkout
  at a time. Timings exclude initial compiler startup in watch mode.
* --widget: render with Flutter test and bundled fonts for geometry checks.
  Native build hooks can make a cold run slower than cached web rendering.
  Widget screenshots do not verify browser behavior.

## Optional manual server (not a completion step)

The Flutter web build is driven with Playwright through Flutter's semantics
tree, the same tree screen readers use. No screen scraping or desktop
automation: selectors are visible labels, and failures print the tree.

```bash
scripts/ui/dev.sh build    # flutter build web --profile (source maps)
scripts/ui/dev.sh start    # prints dynamic URL and setup code; fresh data
uv run scripts/ui/tour.py <printed-url> <setup-code> out/ [--chat]
uv run scripts/ui/probe.py <printed-url> shot.png dark 1280x800
scripts/ui/dev.sh stop
```

`tour.py` walks setup, chat (with `--chat` it sends a real message), the
environments page, the add dialog, settings, the mobile drawer and sign-in.
Every screen is saved at desktop (1280x800) and mobile (390x844), dark and
light. It fails on page errors, console errors, and near-black pixels on a
dark background (invisible text).

`dev.sh start` needs `deploy/.env`.

Widget-level behavior (keyboard handling, IME composition) is covered by
`flutter test` in `app/test`.

## In-app UI demo

After setup and sign-in, tap **Unum version** five times in Settings → About.
Enable **UI demo mode** in Developer options. Drag the floating button to move
it, or tap it to open the panel. Browse the categories or
search across them. Controls changes list and chat states and can hold or fail
the next API request or chat send. Reopen Controls to resume a held request.
Use the bookmark button to save a named screen and its applied options locally.
Long-press the middle of the right edge to restore hidden controls.

Run `uv run scripts/ui/demo.py http://localhost:7000 out/demo` to exercise
the developer switch, drag, navigation and exit against a mocked signed-in session.

## In the test loop

`scripts/test.sh` runs `flows.py` (desktop and phone parts), `tour.py`
(setup and settings parts), `requests.py`, `mcp.py` and `browser.py`, each on
its own stack with the scripted mock LLM. Chat messages in these scripts are
mock scripts (`@call ...`, `@say ...`).

## Navigation and chat flows

Against a freshly deployed stack:

```bash
uv run scripts/ui/flows.py http://localhost:7000          # setup, routes, history, chat, phone
uv run scripts/ui/motion.py http://localhost:7000 out/motion # phone push/pop transitions animate
```

`flows.py` exits with the number of failed checks. It covers deep links,
reload, browser back/forward, the in-app Back button, settings categories on
desktop and phone, streaming, stop, conversation addresses, restore after a
reload and delete. The ui-motion suite records video with a mock session, because a page
transition is faster than screenshots, and fails when a navigation cuts
instead of animating.

Typing right after a click: Flutter web attaches its text input a few
milliseconds after focus, so keys sent in the same instant are lost. A person
cannot hit that window; scripts wait 200 ms after focusing a field.
