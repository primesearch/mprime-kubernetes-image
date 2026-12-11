#!/usr/bin/env bash
# Print the newest official linux64 mprime build listed on download.mersenne.ca as key=value lines:
#   major=31  minor=31.07  build=p95v3107b02  md5=<from the listing>  url=<tarball>
#
# Environment:
#   MPRIME_MAJOR   only look at this major version, e.g. 31   (default: the newest major)
#   MPRIME_MINOR   only look at this release directory, e.g. 31.07
#   MERSENNE_BASE  default https://download.mersenne.ca
#   MERSENNE_FIXTURES  directory of saved pages (for tests); a page's file name is its path with / as _
#
# The listing is scraped, so everything extracted is validated before it is printed.
set -euo pipefail

BASE=${MERSENNE_BASE:-https://download.mersenne.ca}

fetch() {
    if [ -n "${MERSENNE_FIXTURES:-}" ]; then
        local f; f=$MERSENNE_FIXTURES/$(tr / _ <<< "${1#/}")
        [ -f "$f" ] || return 1
        cat "$f"
    else
        curl -fsSL --retry 3 --retry-delay 2 "$BASE$1"
    fi
}

# "P95v3107b02.linux64.tar.gz" lines and the MD5 that follows each in the listing; best build of a directory
best_in_dir() {
    local page=$1 name="" line best="" best_key=-1 key md5
    declare -A md5_of=()
    # shellcheck disable=SC2001  # a regex substitution, not expressible as a parameter expansion
    while IFS= read -r line; do
        if [[ $line =~ ^p95v[0-9]+(b[0-9]+)?\.linux64\.tar\.gz$ ]]; then name=${line%.linux64.tar.gz}
        elif [ -n "$name" ] && [[ $line =~ ^[0-9a-f]{32}$ ]]; then md5_of[$name]=$line; name=""
        fi
    done < <(sed 's/<[^>]*>/\n/g' <<< "$page")
    for name in "${!md5_of[@]}"; do
        if [[ $name =~ b([0-9]+)$ ]]; then key=$((10#${BASH_REMATCH[1]})); else key=99999; fi   # a final release beats its betas
        if [ "$key" -gt "$best_key" ]; then best_key=$key; best=$name; fi
    done
    [ -n "$best" ] || return 1
    md5=${md5_of[$best]}
    echo "$best $md5"
}

majors=$(fetch /gimps | grep -o 'href="/gimps/v[0-9]*"' | sed 's|.*/v||; s|"||' | sort -rn)
[ -z "${MPRIME_MAJOR:-}" ] || majors=${MPRIME_MAJOR#v}

for major in $majors; do
    [[ $major =~ ^[0-9]+$ ]] || continue
    minors=$(fetch "/gimps/v$major" 2>/dev/null | grep -o "href=\"/gimps/v$major/[0-9]*\.[0-9]*\"" | sed 's|.*/||; s|"||' | sort -rV) || continue
    [ -z "${MPRIME_MINOR:-}" ] || minors=${MPRIME_MINOR}
    for minor in $minors; do
        [[ $minor =~ ^[0-9]+\.[0-9]+$ ]] || continue
        page=$(fetch "/gimps/v$major/$minor" 2>/dev/null) || continue
        found=$(best_in_dir "$page") || continue
        build=${found% *}; md5=${found#* }
        # the file name encodes the version: p95v + major + minor, e.g. 31.07 -> p95v3107
        [[ $build == "p95v${minor//./}"* ]] || { echo "unexpected build name $build in $minor" >&2; continue; }
        printf 'major=%s\nminor=%s\nbuild=%s\nmd5=%s\nurl=%s\n' "$major" "$minor" "$build" "$md5" "$BASE/gimps/v$major/$minor/$build.linux64.tar.gz"
        exit 0
    done
done
echo "no linux64 build found" >&2
exit 1
