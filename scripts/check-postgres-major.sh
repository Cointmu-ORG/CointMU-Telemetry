#!/usr/bin/env bash
# Fails if the postgres major in compose.yml differs from the one at <ref>
# (the PR's base, or the previous commit on main) and compose.yml has no line
#   # postgres-major-change: <old> -> <new>
# for exactly that change. A new major's image refuses the old data directory
# and postgres crash-loops, so a major change must be a planned upgrade
# (backup, then pg_upgrade or dump and restore), never a routine bump.
#
#   scripts/check-postgres-major.sh <ref>
set -euo pipefail
cd "$(dirname "$0")/.."
readonly REF="${1:?usage: scripts/check-postgres-major.sh <git ref to compare with>}"

# "    image: postgres:18.7-alpine@sha256:…" -> 18
major() { sed -n 's/^ *image: postgres:\([0-9][0-9]*\)[.-].*/\1/p'; }

old=$(git show "$REF:compose.yml" | major)
new=$(major < compose.yml)
if [[ -z "$old" || -z "$new" ]]; then
  echo "no postgres image line found (at $REF: '$old', now: '$new')" >&2
  exit 1
fi
if [[ "$old" == "$new" ]]; then
  echo "ok: postgres major unchanged ($new)"
  exit 0
fi
if grep -qE "^ *# postgres-major-change: $old -> $new\$" compose.yml; then
  echo "ok: postgres major $old -> $new, marked as a planned change"
  exit 0
fi
echo "postgres major changed from $old (at $REF) to $new without the marker." >&2
echo "Plan the upgrade (backup, pg_upgrade or dump and restore), then add to compose.yml:" >&2
echo "  # postgres-major-change: $old -> $new" >&2
exit 1
