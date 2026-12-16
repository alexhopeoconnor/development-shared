#!/usr/bin/env bash
# From the consumer root, pass each submodule path and its approved main commit.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib/release-source.sh"
fail() { printf '%s\n' "$*" >&2; exit 1; }
(( $# >= 2 && $# % 2 == 0 )) || fail 'Usage: check-shared-source.sh PATH SHA [PATH SHA ...]'
[[ -z "$(git rev-parse --show-prefix)" ]] || fail 'Run from the consumer root'
require_clean_release_source .
declare -A checked=()
while (( $# )); do
  path=$1
  target=$2
  shift 2
  [[ "$path" =~ ^[a-zA-Z0-9_-]+(/[a-zA-Z0-9_-]+)*$ && "$target" =~ ^[0-9a-f]{40}$ ]] ||
    fail "Invalid submodule path or target: $path"
  parent=$(dirname "$path")
  name=$(basename "$path")
  recorded=$(git -C "$parent" ls-tree HEAD -- "$name")
  [[ "$recorded" == "160000 commit $target"$'\t'"$name" ]] || fail "$path: unexpected committed pin"
  [[ -z "$(git -C "$parent" diff --cached --name-only --ignore-submodules=none -- "$name")" ]] ||
    fail "$path: staged pin"
  [[ "$(git -C "$path" rev-parse HEAD)" == "$target" ]] || fail "$path: checkout mismatch"
  if git -C "$path" symbolic-ref -q HEAD >/dev/null; then fail "$path: checkout must be detached"; fi
  tip=$(git -C "$path" ls-remote --exit-code origin refs/heads/main) ||
    fail "$path: published main unavailable"
  tip=${tip%%$'\t'*}
  if [[ "$target" != "$tip" ]]; then
    git -C "$path" merge-base --is-ancestor "$target" "$tip" ||
      fail "$path: cannot prove ancestry on published main (fetch full history)"
    printf '%s: main advanced to %s, review drift from %s\n' "$path" "$tip" "$target"
  fi
  printf '%s %s verified\n' "$path" "$target"
  checked[$path]=1
done
actual=$(git submodule status --recursive | wc -l)
[[ "$actual" -eq "${#checked[@]}" ]] || fail 'Expected a target for every recursive submodule'
