#!/bin/sh
# Run once from the extracted Compose directory. Never replace existing settings.
set -eu
umask 077
if [ -e .env ] || [ -L .env ]; then
  echo 'Refusing to replace .env. Keep it across upgrades.' >&2
  exit 1
fi
tmp=$(mktemp .env.XXXXXX)
trap 'rm -f "$tmp"' EXIT
cat .env.example > "$tmp"
ln "$tmp" .env
