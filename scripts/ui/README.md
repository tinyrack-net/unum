# UI debugging

The Flutter web build is driven with Playwright through Flutter's semantics
tree, the same tree screen readers use. No screen scraping or desktop
automation: selectors are visible labels, and failures print the tree.

```bash
scripts/ui/dev.sh build    # flutter build web --profile (source maps)
scripts/ui/dev.sh start    # local agent-core on :7002, fresh data, prints setup code
uv run scripts/ui/tour.py http://127.0.0.1:7002 <setup-code> out/ [--chat]
uv run scripts/ui/probe.py http://127.0.0.1:7002 shot.png dark 1280x800
scripts/ui/dev.sh stop
```

`tour.py` walks setup, chat (with `--chat` it sends a real message), the
environments page, the add dialog, settings, the mobile drawer and sign-in.
Every screen is saved at desktop (1280x800) and mobile (390x844), dark and
light. It fails on page errors, console errors, and near-black pixels on a
dark background (invisible text).

`dev.sh start` needs `deploy/.env` and the compose env-hub on `:7100`.

Widget-level behavior (keyboard handling, IME composition) is covered by
`flutter test` in `app/test`.
