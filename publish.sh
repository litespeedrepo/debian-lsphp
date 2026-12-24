#!/usr/bin/env bash
# Get packages from the build jobs into the dev repo, through a temp folder on the dev server.
#
#   publish.sh check     is the dev server ready? Runs before each build, so problems show up early
#   publish.sh stage     copy the packages of one build to the temp folder
#   publish.sh release   copy them from there into the repo and update the index;
#                        build-arch.yml runs this only after every build of a PHP version passed
#                        on that architecture
#
# Environment:
#   BUILD_KEY  SSH key for the dev server
#   STAGE      temp folder name: <run id>-<branch>-<package>-<arch>
#   VERSION    package version
#   TARGETS    "<distro>:<arch>:<build number> ..." (stage: only the one that was built)
set -euo pipefail

server=repo-dev.litespeedtech.com
staging=/var/www/lsphp-staging
ssh=(ssh -T -o StrictHostKeyChecking=no -o ConnectTimeout=30 "root@$server")

die() { echo "ERROR: $*" >&2; exit 1; }

[ "${1:-}" = check ] || [[ ${STAGE:-} =~ ^[0-9a-z]+(-[0-9a-z]+)+$ ]] || die "invalid STAGE '${STAGE:-}'"
eval "$(ssh-agent -s)" >/dev/null
trap 'ssh-agent -k >/dev/null' EXIT
ssh-add -q - <<<"$BUILD_KEY"

case ${1:-} in
check)
    "${ssh[@]}" 'command -v flock >/dev/null && test -x /var/www/gen_package.sh' </dev/null ||
        die "cannot reach $server, or flock or gen_package.sh is missing there"
    ;;

stage)
    IFS=: read -r distro arch build <<<"$TARGETS"
    mapfile -t files < <(find build -path '*/build-result/*' -name '*.deb')
    grep -qF -- "_$VERSION-$build+${distro}_" <<<"${files[*]}" || die "no $VERSION-$build packages for $distro $arch"
    dir=$staging/$STAGE/$distro-$arch
    tar -cf - --transform 's|.*/||' "${files[@]}" |
        "${ssh[@]}" "rm -rf '$dir' && mkdir -p '$dir' && tar -xf - --no-same-owner -C '$dir'"
    echo "${#files[@]} packages copied to $server:$dir"
    ;;

release)
    [ -n "$TARGETS" ] || die "nothing to upload"
    # shellcheck disable=SC2086  # one argument per target
    "${ssh[@]}" bash -s -- "$staging" "$STAGE" "$VERSION" $TARGETS <<'EOF'
release() {
    set -euo pipefail
    local staging=$1 dir=$1/$2 version=$3 target distro arch build pool file name
    shift 3

    # Check everything before changing the repo.
    for target; do
        IFS=: read -r distro arch build <<<"$target"
        compgen -G "$dir/$distro-$arch/*_$version-$build+${distro}_*.deb" >/dev/null ||
            { echo "ERROR: no $version-$build packages for $distro $arch in $dir" >&2; exit 1; }
    done

    # Both architectures build the same _all packages. The ones uploaded first stay: replacing a
    # published file breaks apt until the index is updated. The lock keeps index updates from reading
    # half a file, and the temporary name keeps an interrupted copy from being taken for a package.
    exec 9>/var/lock/lsphp-index.lock
    flock 9
    for target; do
        IFS=: read -r distro arch build <<<"$target"
        pool=/var/www/html/debian/pool/main/$distro
        echo "== upload $distro $arch build $build"
        for file in "$dir/$distro-$arch/"*.deb; do
            name=${file##*/}
            if [[ $name == *_all.deb && -e $pool/$name ]]; then
                echo "$name is already in the repo"
                continue
            fi
            cp "$file" "$pool/.$name.tmp"
            mv "$pool/.$name.tmp" "$pool/$name"
            echo "$name"
        done
    done
    exec 9>&-
    # The lock makes all release jobs, from any run, update the index one at a time.
    for distro in $(printf '%s\n' "$@" | cut -d: -f1 | sort -u); do
        echo "== index $distro"
        flock -o /var/lock/lsphp-index.lock /var/www/gen_package.sh "$distro"
    done

    # Until here a failed release can be re-run. Runs that never got this far are removed after a week.
    rm -rf "$dir"
    find "$staging" -mindepth 1 -maxdepth 1 -mtime +7 -exec rm -rf {} +
}
release "$@" </dev/null
EOF
    ;;

*) die "usage: publish.sh check | stage | release" ;;
esac
