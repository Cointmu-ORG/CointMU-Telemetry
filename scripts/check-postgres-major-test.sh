#!/usr/bin/env bash
# Tests scripts/check-postgres-major.sh in a throwaway git repository: an
# unchanged major passes, a changed one fails unless compose.yml carries the
# marker for exactly that change.
#
#   scripts/check-postgres-major-test.sh
set -euo pipefail
cd "$(dirname "$0")"
readonly SCRIPT="$PWD/check-postgres-major.sh"
readonly IMAGE_18="    image: postgres:18.7-alpine@sha256:0115267ab5a509022df9319c77be365cef335adb71556c75f60f5360ee247e71"
readonly IMAGE_19="    image: postgres:19.0-alpine@sha256:cac45fb483caee3668946088a1c0532db89d5285c28dbfeac889b4068296e06f"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/scripts"
cp "$SCRIPT" "$work/scripts/"
git -C "$work" init -q
printf 'services:\n  postgres:\n%s\n' "$IMAGE_18" > "$work/compose.yml"
git -C "$work" add compose.yml
git -C "$work" -c user.name=check -c user.email=check@invalid commit -qm base

failures=0
# $1 description, $2 expected exit status, $3 the postgres service lines of the new compose.yml
expect() {
  local status=0
  printf 'services:\n  postgres:\n%s\n' "$3" > "$work/compose.yml"
  "$work/scripts/check-postgres-major.sh" HEAD >/dev/null 2>&1 || status=$?
  if [[ "$status" == "$2" ]]; then echo "ok:   $1"; else echo "FAIL: $1 (exit $status, expected $2)" >&2; failures=$((failures + 1)); fi
}

expect "same major" 0 "$IMAGE_18"
expect "new major without marker" 1 "$IMAGE_19"
expect "new major with its marker" 0 "    # postgres-major-change: 18 -> 19
$IMAGE_19"
expect "new major with another change's marker" 1 "    # postgres-major-change: 19 -> 18
$IMAGE_19"
expect "no postgres image line" 1 "    image: busybox:1.37"
exit $((failures > 0))
