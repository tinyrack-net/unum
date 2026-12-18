#!/bin/sh
# Run once from the extracted Compose directory. Never replace a pairing.
set -eu
umask 077
if [ -e .env ] || [ -L .env ]; then
  echo 'Refusing to replace .env. Keep it across upgrades.' >&2
  exit 1
fi
tmp=$(mktemp .env.XXXXXX)
trap 'rm -f "$tmp"' EXIT
while IFS= read -r line; do
  case "$line" in
    HUB_API_TOKEN=|VAULT_API_TOKEN=|BROWSER_HUB_TOKEN=|VAULT_BROWSER_TOKEN=|HUB_INITIAL_TOKEN=)
      token=$(openssl rand -hex 32)
      line="$line$token" ;;
  esac
  printf '%s\n' "$line"
done < .env.example > "$tmp"
ln "$tmp" .env
