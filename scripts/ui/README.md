# UI debugging

The Flutter web build is driven with Playwright through Flutter's semantics
tree, the same tree screen readers use. No screen scraping or desktop
automation: selectors are visible labels, and failures print the tree.

```bash
scripts/ui/dev.sh build    # flutter build web --profile (source maps)
scripts/ui/dev.sh start    # local unum-server on :7002, fresh data, prints setup code
uv run scripts/ui/tour.py http://127.0.0.1:7002 <setup-code> out/ [--chat]
uv run scripts/ui/probe.py http://127.0.0.1:7002 shot.png dark 1280x800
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

## UI demo gallery

Use a local web build from the same checkout as the script. Run `flutter pub get`
in `app/` first. No server setup or token is needed. The script enables developer
options in a disposable browser context and fails on API or WebSocket traffic.

```bash
uv run scripts/ui/demo.py http://localhost:7000 out/demo chat.attachments env.edit chat.context
uv run scripts/ui/demo.py http://localhost:7000 out/demo --all --quick
uv run scripts/ui/demo.py http://localhost:7000 out/demo --all --panels
```

Open `out/demo/index.html` to filter by scenario ID and compare screenshots.
`--all` uses the Flutter registry, `--quick` captures only desktop light, and
`--panels` also saves the controller view. The default matrix covers desktop and
mobile in light and dark. Links to the app require developer options on that origin.

In the app, select **Controls** to combine flags, then **Apply** to recreate the
scenario. The link includes applied flags, not unsaved edits or one-shot failures.
The next API call or chat send can be delayed, held, or failed without resetting
the page. Reopen Controls to resume a held request. To restore hidden controls,
long-press the middle of the right edge or press Ctrl/Command+Shift+D.

## In the test loop

`scripts/test.sh` runs `flows.py` (desktop and phone parts), `tour.py`
(setup and settings parts), `requests.py`, `mcp.py` and `browser.py`, each on
its own stack with the scripted mock LLM. Chat messages in these scripts are
mock scripts (`@call ...`, `@say ...`).

## Navigation and chat flows

Against a freshly deployed stack:

```bash
uv run scripts/ui/flows.py http://localhost:7000          # setup, routes, history, chat, phone
uv run scripts/ui/motion.py http://localhost:7000 <token> # phone push/pop transitions animate
```

`flows.py` exits with the number of failed checks. It covers deep links,
reload, browser back/forward, the in-app Back button, settings categories on
desktop and phone, streaming, stop, conversation addresses, restore after a
reload and delete. `motion.py` records video, because a 180 ms page
transition is faster than screenshots, and fails when a navigation cuts
instead of animating.

Typing right after a click: Flutter web attaches its text input a few
milliseconds after focus, so keys sent in the same instant are lost. A person
cannot hit that window; scripts wait 200 ms after focusing a field.
