#!/usr/bin/env bash
# Pin app/ to a tinyrack_ui commit on tinyrack-net/design.
#
#   scripts/bump-tinyrack-ui.sh            # latest origin/main
#   scripts/bump-tinyrack-ui.sh <sha>      # a specific commit (must be pushed)
set -euo pipefail
cd "$(dirname "$0")/../app"
sha=${1:-$(git ls-remote https://github.com/tinyrack-net/design.git refs/heads/main | cut -f1)}
[[ "$sha" =~ ^[0-9a-f]{40}$ ]] || { echo "not a full commit sha: $sha" >&2; exit 1; }
sed -i -E "/tinyrack_ui:/,/path:/ s|(ref: )[0-9a-f]{40}|\1$sha|" pubspec.yaml
flutter pub get >/dev/null
echo "tinyrack_ui -> $sha"
