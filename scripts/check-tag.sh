#!/usr/bin/env bash
# Image tags are <mprime version>b<build>-<revision>, e.g. 31.07b02-1 for mprime 31.07 build 2. A final
# release has no build: 30.0-1. The revision (-1, -2, ...) counts rebuilds of the same mprime build
# (entrypoint/base image changes).
#
#   check-tag.sh release <git tag>   the tag (v31.07b02-1) must match the mprime version pinned in the
#                                    Dockerfile; prints the image tag
#   check-tag.sh expected            the tag without its revision for the build pinned in the Dockerfile
#   check-tag.sh newest <tag>        reads the existing release tags from stdin; prints true if <tag> is the
#                                    newest of them all (so only then may it move the "latest" tag), else false
#   check-tag.sh custom <tag>        a tag for a custom build; must NOT look like a release tag, so an
#                                    experimental build can never take a release's name
set -euo pipefail

DOCKERFILE=${DOCKERFILE:-$(dirname "$0")/../Dockerfile}
release_re='^[0-9]+\.[0-9]+(b[0-9]+)?-[1-9][0-9]*$'

pinned() {
    local version build
    version=$(sed -n 's/^ARG MPRIME_VERSION=//p' "$DOCKERFILE" | head -1)
    build=$(sed -n 's/^ARG MPRIME_BUILD=//p' "$DOCKERFILE" | head -1)
    [[ $version =~ ^[0-9]+\.[0-9]+$ && $build =~ ^p95v[0-9]+(b[0-9]+)?$ ]] || { echo "cannot read MPRIME_VERSION/MPRIME_BUILD from $DOCKERFILE" >&2; return 1; }
    if [[ $build =~ b([0-9]+)$ ]]; then echo "${version}b${BASH_REMATCH[1]}"; else echo "$version"; fi
}

# Sort key: a final release is newer than its betas; revisions compare numerically.
sortkey() {
    local t=${1#v} ver rev
    ver=${t%-*}; rev=${t##*-}
    [[ $ver == *b* ]] || ver="${ver}b99999"
    printf '%s-%06d\n' "$ver" "$rev"
}

mode=${1:?usage: check-tag.sh release|expected|newest|custom <tag>}

case $mode in
    expected) pinned; exit ;;
esac
tag=${2:?usage: check-tag.sh release|expected|newest|custom <tag>}

case $mode in
    release)
        tag=${tag#v}
        expected=$(pinned)
        [[ $tag =~ $release_re ]] || { echo "tag '$tag' must look like ${expected}-<revision>, e.g. ${expected}-1" >&2; exit 1; }
        [ "${tag%-*}" = "$expected" ] || { echo "tag '$tag' does not match the mprime version pinned in the Dockerfile ($expected)" >&2; exit 1; }
        echo "$tag"
        ;;
    newest)
        mine=$(sortkey "$tag")
        top=$mine
        while IFS= read -r other; do
            other=${other#v}
            [[ $other =~ $release_re ]] || continue
            top=$(printf '%s\n%s\n' "$top" "$(sortkey "$other")" | sort -V | tail -1)
        done
        if [ "$top" = "$mine" ]; then echo true; else echo false; fi
        ;;
    custom)
        if [[ $tag =~ $release_re ]]; then
            echo "custom tag '$tag' looks like a release tag; choose another name (e.g. exp-$tag)" >&2; exit 1
        fi
        [[ $tag =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]] || { echo "'$tag' is not a valid image tag" >&2; exit 1; }
        echo "$tag"
        ;;
    *) echo "unknown mode $mode" >&2; exit 2 ;;
esac
