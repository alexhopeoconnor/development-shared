#!/usr/bin/env bash
# Use disposable local remotes, including a nested submodule. No network or push.
set -euo pipefail
check=$(realpath "$(dirname "$0")/../check-shared-source.sh")
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_ALLOW_PROTOCOL=file
cd "$scratch"
fixture() {
  git init -q -b main "$1"
  # Construct fixture history without using or changing the operator's signing setup.
  git -C "$1" fast-import --quiet <<EOF
commit refs/heads/main
committer Fixture <fixture@example.invalid> 1700000000 +0000
data 4
test
$2
done
EOF
}
fixture leaf ''
leaf=$(git -C leaf rev-parse HEAD)
module() {
  local parent=$1 child=$2 object config
  object=$(git -C "$child" rev-parse HEAD)
  config=$(printf '[submodule "%s"]\n path = %s\n url = ../%s\n' "$child" "$child" "$child")
  fixture "$parent" "M 160000 $object $child
M 100644 inline .gitmodules
data ${#config}
$config"
}
module middle leaf
middle=$(git -C middle rev-parse HEAD)
module root middle
git clone -q --recursive root checkout
cd checkout
run() { bash "$check" middle "$middle" middle/leaf "$leaf"; }
reject() {
  if run >"$scratch/result" 2>&1; then echo "Unexpected success: $1" >&2; exit 1; fi
  grep -Fq "$1" "$scratch/result" || { cat "$scratch/result" >&2; exit 1; }
}
run
touch middle/leaf/dirty
reject 'dirty or has incomplete'
rm middle/leaf/dirty
git update-index --cacheinfo "160000,$leaf,middle"
reject 'dirty or has incomplete'
git update-index --cacheinfo "160000,$middle,middle"
git -C middle/leaf fetch -q "$scratch/middle" main
git -C middle/leaf checkout --quiet --detach FETCH_HEAD
reject 'dirty or has incomplete'
git -C middle/leaf checkout --quiet --detach "$leaf"
git -C middle/leaf remote set-url origin "$scratch/missing"
reject 'published main unavailable'
git -C middle/leaf remote set-url origin "$scratch/leaf"
run
