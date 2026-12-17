#!/usr/bin/env bash
# Commit and push a tinyrack_ui change only when its checks pass, then pin
# this app to the pushed commit.
#
#   scripts/design-push.sh "fix(flutter): message"
#
# Runs in ~/Workspaces/tinyrack/design: format, analyze, every Flutter test,
# and the token/script checks. Any failure stops before the commit.
set -euo pipefail
msg=${1:?commit message}
design=${DESIGN_DIR:-$HOME/Workspaces/tinyrack/design}
app="$(cd "$(dirname "$0")/.." && pwd)"

cd "$design/packages/ui_flutter"
dart format lib test example/lib >/dev/null
flutter analyze lib test example/lib 2>&1 | tail -1 | grep -q "No issues found" || {
  flutter analyze lib test example/lib
  exit 1
}
flutter test --reporter failures-only
cd "$design"
pnpm -s scripts:check >/dev/null
pnpm -s tokens:verify >/dev/null

git add -A
git commit -q -m "$msg"
git push -q origin main
sha=$(git rev-parse HEAD)
echo "pushed $sha"
"$app/scripts/bump-tinyrack-ui.sh" "$sha"
