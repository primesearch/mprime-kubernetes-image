#!/usr/bin/env bash
# Tests for scripts/check-tag.sh. Run: tests/tag.sh
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
CHECK=$HERE/../scripts/check-tag.sh
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
printf 'ARG MPRIME_VERSION=31.07\nARG MPRIME_BUILD=p95v3107b02\n' > "$T/Dockerfile"
export DOCKERFILE=$T/Dockerfile
fails=0
ok() {
    if ! out=$("$CHECK" "$@" 2>&1); then echo "FAIL $* rejected: $out"; fails=$((fails+1))
    elif [ "$out" = "$EXPECT" ]; then echo "ok   $*"
    else echo "FAIL $* -> '$out' (want '$EXPECT')"; fails=$((fails+1)); fi
}
bad()  { if "$CHECK" "$@" >/dev/null 2>&1; then echo "FAIL $* was accepted"; fails=$((fails+1)); else echo "ok   $* rejected"; fi; }

EXPECT=31.07b02-1  ok release v31.07b02-1
EXPECT=31.07b02-12 ok release v31.07b02-12
EXPECT=31.07b02-1  ok release 31.07b02-1
bad release v31.07b02          # no revision
bad release v31.07b02-0        # revisions start at 1
bad release v31.07b03-1        # not the pinned build
bad release v31.08b02-1        # not the pinned version
bad release v31.07-1
bad release latest
EXPECT=exp-1       ok custom exp-1
EXPECT=george-arm  ok custom george-arm
bad custom 31.07b02-1          # must not impersonate a release
bad custom 99.01b05-3
bad custom ""
bad custom "bad tag"
newest() { local want=$1 tag=$2; shift 2; got=$(printf '%s\n' "$@" | "$CHECK" newest "$tag"); if [ "$got" = "$want" ]; then echo "ok   newest $tag among $*"; else echo "FAIL newest $tag among $* -> $got"; fails=$((fails+1)); fi; }
newest true  v31.07b02-2 v31.06b01-1 v31.07b02-1 v30.19b20-3
newest false v31.07b02-1 v31.07b02-2
newest false v31.07b02-9 v31.07b10-1
newest true  v31.07-1    v31.07b09-1
newest false v31.07b09-4 v31.07-1
newest true  v31.07b02-1                  # nothing else exists yet
if [ $fails = 0 ]; then echo "all passed"; else echo "$fails failed"; exit 1; fi
