#!/usr/bin/env bash
# Work out what the build-all workflow builds: for each PHP branch its commit, the version
# (lsphp: lsphp_versions here, extensions: VERSION.txt on the branch), the distros from
# build-distros.txt and the next build number.
# Prints the plan as JSON on stdout and as a table on stderr. Builds nothing.
#
# Usage: build-plan.sh [package] [branches] [arch]
#   package   lsphp (default) or an extension, e.g. redis
#   branches  all (default) or a list, e.g. "php84 php85"
#   arch      both (default), amd64 or arm64
#
# Build number, per distro: highest one on prod or dev for either architecture, plus 1.
set -euo pipefail

package=${1:-lsphp}
branches=${2:-all}
arch=${3:-both}
conf=$(dirname "$0")/build-distros.txt
servers=(https://rpms.litespeedtech.com https://repo-dev.litespeedtech.com)
cache=$(mktemp -d)
trap 'rm -rf "$cache"' EXIT

die() { echo "ERROR: $*" >&2; exit 1; }

# A listing that cannot be read stops the plan: guessing could reuse a build number.
listing() {
    local file=$cache/${1//[^a-zA-Z0-9]/_}
    [ -e "$file" ] || curl -fsSL --retry 3 --max-time 60 -o "$file" "$1" || die "cannot read $1"
    cat "$file"
}

next_build() { # <distro> <product> <version>
    local server list found max=0
    for server in "${servers[@]}"; do
        list=$(listing "$server/debian/pool/main/$1/") || exit 1
        grep -q '\.deb"' <<<"$list" || die "no packages listed on $server for $1"
        found=$(grep -oE "[\"/]$2_${3//./\\.}-[0-9]+" <<<"$list" | sed -E 's/.*-([0-9]+)$/\1/' | sort -n | tail -n 1) || true
        [ "${found:-0}" -le "$max" ] || max=$found
    done
    echo $((max + 1))
}

skipped() { # <package> <branch> <distro>
    local key name in_branches in_distros
    while read -r key name in_branches in_distros; do
        [ "$key" = skip ] && [ "$name" = "$1" ] || continue
        [ "$in_branches" = '*' ] || [[ ",$in_branches," == *",$2,"* ]] || continue
        [ "$in_distros" = '*' ] || [[ ",$in_distros," == *",$3,"* ]] || continue
        return 0
    done < "$conf"
    return 1
}

[[ $package =~ ^[a-z0-9]+$ ]] || die "invalid package '$package'"
[[ $arch =~ ^(both|amd64|arm64)$ ]] || die "invalid architecture '$arch'"
known=$(awk '/^php/ && !seen[$1]++ { print $1 }' "$conf")
[ "$branches" != all ] || branches=$known

plan=$cache/plan
table=$cache/table
: > "$plan"
printf '| Branch | %s | Distro → build |\n|---|---|---|\n' "$package" > "$table"
for branch in ${branches//,/ }; do
    grep -qx "$branch" <<<"$known" || die "'$branch' is not in build-distros.txt"
    sha=$(git rev-parse --verify --quiet "refs/remotes/origin/$branch") || die "no branch origin/$branch"
    php=${branch#php}
    if [ "$package" = lsphp ]; then
        version=$(sed -n "s/^$branch=//p" "$(dirname "$0")/lsphp_versions" | tr -d '[:space:]')
        [[ $version == "${php:0:1}.${php:1}."* ]] || die "$branch: '$version' in lsphp_versions is not a ${php:0:1}.${php:1} version"
    else
        version=$(git show "$sha:VERSION.txt" | sed -n "s/^$package=//p" | tr -d '[:space:]')
    fi
    if [ -z "$version" ]; then
        echo "| $branch | - | not in VERSION.txt |" >> "$table"
        continue
    fi
    [[ $version =~ ^[0-9][0-9A-Za-z.]*$ ]] || die "$branch: invalid version '$version'"
    product=lsphp$php
    [ "$package" = lsphp ] || product+=-$package

    targets=()
    declare -A builds=() archs=()
    order=()
    while read -r name row_arch distros; do
        [ "$name" = "$branch" ] || continue
        [ "$arch" = both ] || [ "$arch" = "$row_arch" ] || continue
        for distro in $distros; do
            ! skipped "$package" "$branch" "$distro" || continue
            if [ -z "${builds[$distro]:-}" ]; then
                builds[$distro]=$(next_build "$distro" "$product" "$version")
                order+=("$distro")
            fi
            archs[$distro]+=" $row_arch"
            targets+=("$distro:$row_arch:${builds[$distro]}")
        done
    done < "$conf"
    if [ ${#targets[@]} -eq 0 ]; then
        echo "| $branch | $version | not built (build-distros.txt) |" >> "$table"
        continue
    fi

    cells=
    for distro in "${order[@]}"; do
        cells+="${cells:+, }$distro → ${builds[$distro]}"
        [ "$arch" != both ] || [ "${archs[$distro]}" != ' amd64' ] || cells+=' (amd64 only)'
    done
    echo "| $branch | $version | $cells |" >> "$table"
    jq -cn --arg branch "$branch" --arg sha "$sha" --arg version "$version" --arg targets "${targets[*]}" '
        {$branch, $sha, $version, arches: [$targets | split(" ")[] | split(":")
            | {distro: .[0], arch: .[1], build: .[2], runner: {amd64: "x64", arm64: "arm64"}[.[1]]}]
            | group_by(.arch)
            | map({arch: .[0].arch, targets: map("\(.distro):\(.arch):\(.build)") | join(" "), jobs: .})}' >> "$plan"
done
[ -s "$plan" ] || die "nothing to build for $package"

printf '\n%s jobs\n' "$(jq -s 'map(.arches[].jobs | length) | add' "$plan")" >> "$table"
cat "$table" >&2
[ -z "${GITHUB_STEP_SUMMARY:-}" ] || cat "$table" >> "$GITHUB_STEP_SUMMARY"
jq -cs . "$plan"
