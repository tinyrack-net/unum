#!/usr/bin/env bash
# Snapshot current local sources, including new files but not ignored secrets,
# into a persistent Windows folder so cargo's target/ and Flutter's build/
# survive between runs. Slots are shared by all worktrees and locked for the
# whole run; only files whose content differs are rewritten (with a fresh
# mtime), so incremental builds see exactly the changed sources.
set -euo pipefail
export LC_ALL=C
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
local_app=$(cd /mnt/c && "$ps" -NoProfile -NonInteractive -Command '$env:LOCALAPPDATA' | tr -d '\r')
pool=$(wslpath -u "$local_app")/unum-test
mkdir -p "$pool"
for ((slot = 0; ; slot = (slot + 1) % ${UNUM_WINDOWS_SLOTS:-3})); do
  exec 6>"/tmp/unum-$UID-windows-slot-$slot.lock"
  flock -n 6 && break
  ((slot + 1 < ${UNUM_WINDOWS_SLOTS:-3})) || sleep 2
done
dir=$pool/slot-$slot
mkdir -p "$dir"
list=$(mktemp)
trap 'rm -f -- "$list"' EXIT
git ls-files -co --exclude-standard -z -- app crates Cargo.lock Cargo.toml rustfmt.toml scripts/"$1".ps1 |
  while IFS= read -r -d '' file; do if [[ -f $file && ! -L $file ]]; then printf '%s\0' "$file"; fi; done >"$list"
# --checksum without --times: unchanged files keep their old mtime, changed
# ones are written now and look newer than every cached artifact.
rsync -r --checksum --from0 --files-from="$list" . "$dir/"
# Remove sources that no longer exist here (deleted, or another worktree's new
# files). Build outputs and generated files are ignored by git and kept.
( cd "$dir" && find app crates scripts -type f -print0 2>/dev/null ) |
  sort -z | comm -z -23 - <(tr '\0' '\n' <"$list" | sort | tr '\n' '\0') |
  { git check-ignore -z --stdin --non-matching -v || :; } |
  python3 -c 'import sys; f=sys.stdin.buffer.read().split(b"\0"); sys.stdout.buffer.write(b"".join(f[i+3]+b"\0" for i in range(0,len(f)-3,4) if not f[i]))' |
  ( cd "$dir" && xargs -0 -r rm -f -- )
echo "windows snapshot: $(wslpath -w "$dir")"
dest=${OUT:-}
if [[ -n $dest ]]; then dest=$(realpath "$dest"); fi
# Slots persist; never copy an artifact left by an earlier run.
rm -f -- "$dir/pod-android.png"
cd /mnt/c
timeout 1200 "$ps" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$(wslpath -w "$dir/scripts/$1.ps1")" "${args[@]}"
if [[ $1 == android-test && -n $dest && -s $dir/pod-android.png ]]; then
  cp "$dir/pod-android.png" "$dest/"
fi
