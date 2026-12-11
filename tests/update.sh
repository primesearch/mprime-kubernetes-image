#!/usr/bin/env bash
# Tests for scripts/latest-mprime.sh and scripts/update-mprime.sh against saved copies of the mirror's pages.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
export MERSENNE_FIXTURES=$HERE/fixtures
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fails=0
expect() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got '$2', want '$3'"; fails=$((fails+1)); fi; }
val() { sed -n "s/^$2=//p" <<< "$1"; }

out=$("$HERE/../scripts/latest-mprime.sh");                           expect "newest overall" "$(val "$out" build)" p95v3107b02
out=$(MPRIME_MAJOR=30 "$HERE/../scripts/latest-mprime.sh");           expect "major 30" "$(val "$out" build)" p95v3019b20
out=$(MPRIME_MAJOR=28 "$HERE/../scripts/latest-mprime.sh");           expect "final release without build number" "$(val "$out" build)" p95v287
out=$(MPRIME_MAJOR=31 MPRIME_MINOR=31.06 "$HERE/../scripts/latest-mprime.sh"); expect "older minor" "$(val "$out" build)" p95v3106b01
if MPRIME_MAJOR=99 "$HERE/../scripts/latest-mprime.sh" >/dev/null 2>&1; then expect "unknown major fails" ok fail; else expect "unknown major fails" ok ok; fi

printf 'ARG MPRIME_MAJOR=31\nARG MPRIME_VERSION=31.06\nARG MPRIME_BUILD=p95v3106b01\nARG MPRIME_SHA256_AMD64=0\n' > "$T/Dockerfile"
out=$(DOCKERFILE=$T/Dockerfile "$HERE/../scripts/update-mprime.sh" --check)
expect "older pin is reported" "$(val "$out" changed)/$(val "$out" tag)/$(val "$out" previous_tag)" true/31.07b02/31.06b01
printf 'ARG MPRIME_MAJOR=31\nARG MPRIME_VERSION=31.07\nARG MPRIME_BUILD=p95v3107b02\n' > "$T/Dockerfile"
out=$(DOCKERFILE=$T/Dockerfile "$HERE/../scripts/update-mprime.sh");  expect "current pin: no change" "$(val "$out" changed)" false
printf 'ARG MPRIME_MAJOR=31\nARG MPRIME_VERSION=31.08\nARG MPRIME_BUILD=p95v3108b01\n' > "$T/Dockerfile"
out=$(DOCKERFILE=$T/Dockerfile "$HERE/../scripts/update-mprime.sh");  expect "never downgrades" "$(val "$out" changed)" false
printf 'ARG MPRIME_MAJOR=31\nARG MPRIME_VERSION=31.06\nARG MPRIME_BUILD=p95v3106b01\nARG MPRIME_SHA256_AMD64=0\n' > "$T/Dockerfile"; echo junk > "$T/bad.tgz"
if DOCKERFILE=$T/Dockerfile MPRIME_TARBALL=$T/bad.tgz "$HERE/../scripts/update-mprime.sh" >/dev/null 2>&1; then expect "corrupt download rejected" ok fail; else expect "corrupt download rejected" ok ok; fi
expect "corrupt download leaves Dockerfile alone" "$(grep -c 'p95v3106b01' "$T/Dockerfile")" 1
if [ $fails = 0 ]; then echo "all passed"; else echo "$fails failed"; exit 1; fi
