# Sourced by the verification wrappers. Non-interactive WSL shells inherit the
# Windows PATH without mise activation, so `flutter` resolves to the Windows
# SDK under /mnt/c and fails on CRLF scripts. Put a Linux Flutter SDK (with its
# bundled dart) and cargo first; UNUM_FLUTTER_ROOT selects a specific SDK.
case ":$PATH:" in *":$HOME/.cargo/bin:"*) ;; *) export PATH="$HOME/.cargo/bin:$PATH";; esac
if [[ $(command -v flutter 2>/dev/null) != /mnt/* && -z ${UNUM_FLUTTER_ROOT:-} ]]; then
  :
else
  for root in "${UNUM_FLUTTER_ROOT:-}" "$HOME/.local/share/mise/installs/flutter/latest" "$HOME/flutter" "$HOME/develop/flutter"; do
    [[ -n $root && -x $root/bin/flutter ]] || continue
    export PATH="$(cd "$root/bin" && pwd -P):$PATH"
    break
  done
fi
for tool in flutter cargo; do
  if [[ $(command -v "$tool" 2>/dev/null) == /mnt/* ]]; then
    echo "error: $tool resolves to the Windows SDK; install a Linux $tool or set UNUM_FLUTTER_ROOT" >&2
    exit 1
  fi
done
unset tool root
