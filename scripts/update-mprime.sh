#!/usr/bin/env bash
# Bump the mprime pins in the Dockerfile to the newest official build, if there is a newer one.
#   update-mprime.sh            check, and edit the Dockerfile when newer
#   update-mprime.sh --check    only report
# Prints key=value lines (changed=true|false, version, build, tag, previous_tag) for the workflow.
# Environment: as latest-mprime.sh, plus MPRIME_TARBALL (use this local file instead of downloading, for tests)
# Only the same major version as pinned is followed, so a jump to v32 is always a deliberate edit.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
DOCKERFILE=${DOCKERFILE:-$HERE/../Dockerfile}
check_only=false; [ "${1:-}" = "--check" ] && check_only=true

cur_major=$(sed -n 's/^ARG MPRIME_MAJOR=//p' "$DOCKERFILE" | head -1)
cur_build=$(sed -n 's/^ARG MPRIME_BUILD=//p' "$DOCKERFILE" | head -1)
cur_tag=$(DOCKERFILE=$DOCKERFILE "$HERE/check-tag.sh" expected)

latest=$(MPRIME_MAJOR=$cur_major "$HERE/latest-mprime.sh")
get() { sed -n "s/^$1=//p" <<< "$latest"; }
build=$(get build); minor=$(get minor); url=$(get url); size=$(get size)

# Same build, or an older one: nothing to do (never downgrade if the mirror lags or drops a file).
newer=$(printf '%s\n%s\n' "$cur_build" "$build" | sort -V | tail -1)
if [ "$build" = "$cur_build" ] || [ "$newer" != "$build" ]; then
    printf 'changed=false\nbuild=%s\n' "$cur_build"; exit 0
fi

new_tag=$(printf 'ARG MPRIME_VERSION=%s\nARG MPRIME_BUILD=%s\n' "$minor" "$build" > "${TMPDIR:-/tmp}/.pins.$$"; DOCKERFILE="${TMPDIR:-/tmp}/.pins.$$" "$HERE/check-tag.sh" expected; rm -f "${TMPDIR:-/tmp}/.pins.$$")
if $check_only; then
    printf 'changed=true\nversion=%s\nbuild=%s\ntag=%s\nprevious_tag=%s\n' "$minor" "$build" "$new_tag" "$cur_tag"; exit 0
fi

work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
if [ -n "${MPRIME_TARBALL:-}" ]; then cp "$MPRIME_TARBALL" "$work/m.tgz"; else curl -fsSL --retry 3 -o "$work/m.tgz" "$url"; fi
# The listing's size only catches a truncated or wrong download; the SHA-256 we pin is computed here.
[ "$(stat -c %s "$work/m.tgz")" = "$size" ] || { echo "download does not match the size in the listing" >&2; exit 1; }
listing=$(tar tzf "$work/m.tgz")   # not piped to grep -q: its early exit would trip pipefail
grep -qx 'mprime' <<< "$listing" || { echo "tarball has no mprime binary" >&2; exit 1; }
sha=$(sha256sum "$work/m.tgz" | cut -d' ' -f1)

sed -i -E "s/^ARG MPRIME_VERSION=.*/ARG MPRIME_VERSION=$minor/; s/^ARG MPRIME_BUILD=.*/ARG MPRIME_BUILD=$build/; s/^(ARG MPRIME_SHA256_AMD64=).*/\1$sha/" "$DOCKERFILE"
printf 'changed=true\nversion=%s\nbuild=%s\nsha256=%s\ntag=%s\nprevious_tag=%s\n' "$minor" "$build" "$sha" "$new_tag" "$cur_tag"
