#!/usr/bin/env bash
# Print the newest official linux64 mprime build listed on www.mersenne.org as key=value lines:
#   major=31  minor=31.07  build=p95v3107b02  size=<bytes, from the listing>  url=<tarball>
#
# Environment:
#   MPRIME_MAJOR   only look at this major version, e.g. 31   (default: the newest major)
#   MPRIME_MINOR   only look at this release directory, e.g. 31.07
#   MERSENNE_BASE  default https://www.mersenne.org
#   MERSENNE_FIXTURES  directory of saved pages (for tests); a page's file name is its path under
#                      /download/ without the trailing slash, with / as _ (e.g. software_v31_31.07)
#
# The listing (an IIS directory listing) is scraped, so everything extracted is validated before it is printed.
set -euo pipefail

BASE=${MERSENNE_BASE:-https://www.mersenne.org}
ROOT=/download/software

# fetch <path under $ROOT, no slashes at either end, may be empty>
fetch() {
    if [ -n "${MERSENNE_FIXTURES:-}" ]; then
        local f; f=$MERSENNE_FIXTURES/$(tr / _ <<< "software${1:+/$1}")
        [ -f "$f" ] || return 1
        cat "$f"
    else
        curl -fsSL --retry 3 --retry-delay 2 "$BASE$ROOT/${1:+$1/}"
    fi
}

# Listing lines look like:  9/6/2026  6:20 PM      5876658 <A HREF="/download/.../p95v3107b02.linux64.tar.gz">...
# Prints "<build> <size>" for the best linux64 build in a directory: the highest build number, and a
# final release (no bNN suffix) beats its betas.
best_in_dir() {
    local page=$1 dir=$2 line name size best="" best_key=-1 best_size="" key
    local re="([0-9]+) <A HREF=\"$ROOT/$dir/(p95v[0-9]+(b[0-9]+)?)\\.linux64\\.tar\\.gz\""
    while IFS= read -r line; do
        [[ $line =~ $re ]] || continue
        size=${BASH_REMATCH[1]}; name=${BASH_REMATCH[2]}
        if [[ $name =~ b([0-9]+)$ ]]; then key=$((10#${BASH_REMATCH[1]})); else key=99999; fi
        if [ "$key" -gt "$best_key" ]; then best_key=$key; best=$name; best_size=$size; fi
    done <<< "${page//<br>/$'\n'}"
    [ -n "$best" ] || return 1
    echo "$best $best_size"
}

# subdirs <page> <dir under $ROOT> <regex>: the listed subdirectory names matching regex, one per line
subdirs() {
    grep -o "HREF=\"$ROOT/${2:+$2/}[^\"/]*/\"" <<< "$1" | sed 's|/"$||; s|.*/||' | grep -E "^$3\$" || true
}

majors=$(subdirs "$(fetch "")" "" 'v[0-9]+' | sed 's/^v//' | sort -rn)
[ -z "${MPRIME_MAJOR:-}" ] || majors=${MPRIME_MAJOR#v}

for major in $majors; do
    [[ $major =~ ^[0-9]+$ ]] || continue
    page=$(fetch "v$major" 2>/dev/null) || continue
    minors=$(subdirs "$page" "v$major" '[0-9]+\.[0-9]+' | sort -rV)
    [ -z "${MPRIME_MINOR:-}" ] || minors=${MPRIME_MINOR}
    for minor in $minors; do
        [[ $minor =~ ^[0-9]+\.[0-9]+$ ]] || continue
        page=$(fetch "v$major/$minor" 2>/dev/null) || continue
        found=$(best_in_dir "$page" "v$major/$minor") || continue
        build=${found% *}; size=${found#* }
        # the file name encodes the version: p95v + major + minor, e.g. 31.07 -> p95v3107
        [[ $build == "p95v${minor//./}"* ]] || { echo "unexpected build name $build in $minor" >&2; continue; }
        printf 'major=%s\nminor=%s\nbuild=%s\nsize=%s\nurl=%s\n' "$major" "$minor" "$build" "$size" "$BASE$ROOT/v$major/$minor/$build.linux64.tar.gz"
        exit 0
    done
done
echo "no linux64 build found" >&2
exit 1
