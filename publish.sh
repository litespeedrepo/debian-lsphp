#!/usr/bin/env bash
# Upload one PHP version's packages to the dev repo and update the repo index.
# build-branch.yml runs this only after every build of that version has passed.
#
# Environment:
#   BUILD_KEY  SSH key for the dev server
#   PREFIX     folder name prefix: packages/<PREFIX>-<distro>-<arch>/*.deb
#   VERSION    package version
#   TARGETS    "<distro>:<arch>:<build number> ..."
set -euo pipefail

server=repo-dev.litespeedtech.com
ssh=(ssh -T -o StrictHostKeyChecking=no -o ConnectTimeout=30)

die() { echo "ERROR: $*" >&2; exit 1; }

# Check everything before uploading anything.
[ -n "$TARGETS" ] || die "nothing to upload"
for target in $TARGETS; do
    IFS=: read -r distro arch build <<<"$target"
    compgen -G "packages/$PREFIX-$distro-$arch/*_$VERSION-$build+${distro}_*.deb" >/dev/null ||
        die "no $VERSION-$build packages for $distro $arch (build artifacts expire; start a new run)"
done
eval "$(ssh-agent -s)" >/dev/null
trap 'ssh-agent -k >/dev/null' EXIT
ssh-add -q - <<<"$BUILD_KEY"
"${ssh[@]}" "root@$server" 'command -v flock >/dev/null && test -x /var/www/gen_package.sh' ||
    die "cannot reach $server, or flock or gen_package.sh is missing there"

for target in $TARGETS; do
    IFS=: read -r distro arch build <<<"$target"
    echo "== upload $distro $arch build $build"
    scp -o StrictHostKeyChecking=no "packages/$PREFIX-$distro-$arch/"*.deb "root@$server:/var/www/html/debian/pool/main/$distro/"
done

# The lock makes all build-all publish jobs, from any run, update the index one at a time.
for distro in $(tr ' ' '\n' <<<"$TARGETS" | cut -d: -f1 | sort -u); do
    echo "== index $distro"
    "${ssh[@]}" "root@$server" "flock /var/lock/lsphp-index.lock /var/www/gen_package.sh $distro" </dev/null
done
