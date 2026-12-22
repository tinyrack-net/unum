#!/usr/bin/env bash
# Snapshot current local sources, including new files but not ignored secrets.
set -euo pipefail
cd "$(dirname "$0")/.."
ps=/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe
[[ $2 =~ ^http://127\.0\.0\.1:[0-9]+$ ]] || exit 2
case $1 in
  android-test) exec 7>"/tmp/unum-$UID-android.lock"; flock -w 600 7; args=(-Port "${2##*:}");;
  desktop-windows)
    args=(-Base "$2")
    # The bundled host uses the same isolated mock as the remote test stack.
    if [[ ${MOCK_LLM_PORT:-} =~ ^[0-9]+$ ]]; then
      export WSLENV="${WSLENV:+$WSLENV:}MOCK_LLM_PORT/w"
    fi;;
  *) exit 2;;
esac
tmp=$(cd /mnt/c && "$ps" -NoProfile -NonInteractive -Command '[IO.Path]::GetTempPath()' | tr -d '\r')
dir=$(mktemp -d "$(wslpath -u "$tmp")/unum-XXXXXXXX")
trap 'rm -rf -- "$dir"' EXIT
git ls-files -co --exclude-standard -z -- app crates Cargo.lock Cargo.toml rustfmt.toml scripts/"$1".ps1 |
  while IFS= read -r -d '' file; do if [[ -f $file && ! -L $file ]]; then printf '%s\0' "$file"; fi; done |
  tar --null -T - -cf - | tar -C "$dir" -xf -
dest=${OUT:-}
if [[ -n $dest ]]; then dest=$(realpath "$dest"); fi
cd /mnt/c
timeout 1200 "$ps" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$(wslpath -w "$dir/scripts/$1.ps1")" "${args[@]}"
if [[ $1 == android-test && -n $dest && -s $dir/pod-android.png ]]; then
  cp "$dir/pod-android.png" "$dest/"
fi
