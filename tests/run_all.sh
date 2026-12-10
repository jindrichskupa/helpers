#!/usr/bin/env bash
# Runs shellcheck (if installed) and all test suites under both bash and zsh.
set -eu

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd -P)"

if command -v shellcheck >/dev/null 2>&1; then
  echo "==> shellcheck"
  shellcheck "$REPO_ROOT/init.sh" "$REPO_ROOT/config.example.sh" "$REPO_ROOT"/lib/*.sh "$REPO_ROOT"/modules/*.sh
fi

if command -v ruby >/dev/null 2>&1 && [ -f "$REPO_ROOT/packaging/homebrew/helpers.rb" ]; then
  echo "==> ruby -c packaging/homebrew/helpers.rb"
  ruby -c "$REPO_ROOT/packaging/homebrew/helpers.rb"
fi

if command -v zsh >/dev/null 2>&1 && [ -d "$REPO_ROOT/completions" ]; then
  echo "==> zsh -n completions/_*"
  for c in "$REPO_ROOT"/completions/_*; do
    [ -f "$c" ] || continue
    zsh -n "$c"
  done
fi

ISOLATED_CFG="$(mktemp -d)"
trap 'rm -rf -- "$ISOLATED_CFG"' EXIT

for sh_bin in bash zsh; do
  if ! command -v "$sh_bin" >/dev/null 2>&1; then
    echo "Skipping $sh_bin (not installed)"
    continue
  fi
  echo "==> $sh_bin"
  for t in "$SCRIPT_DIR"/test_*.sh; do
    HELPERS_CONFIG_DIR="$ISOLATED_CFG" "$sh_bin" "$t"
  done
done
