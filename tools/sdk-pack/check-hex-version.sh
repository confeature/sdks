#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -euo pipefail

if [[ ! ${HEX_VERSION:-} =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "Expected an exact Hex version" >&2
  exit 1
fi

mix local.hex "$HEX_VERSION" --force
actual=$(mix run --no-mix-exs -e 'IO.puts(Hex.version())')
if [[ "$actual" != "$HEX_VERSION" ]]; then
  echo "Mix did not load the pinned Hex version" >&2
  exit 1
fi
printf 'Hex %s verified\n' "$actual"
