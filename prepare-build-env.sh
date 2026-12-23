#!/usr/bin/env bash
# Prepare a fast lsphp build on this server: build-branch.yml runs it before build.sh.
#
#   prepare-build-env.sh <distro> <arch> <branch>     run from the checkout of the PHP branch
#
# Keeps two things in /cache, a folder on the build server that outlives the job:
#   env/     pbuilder base systems with the build dependencies of lsphp already installed,
#            one per distro, architecture and list of build dependencies, renewed every 45 days
#   ccache/  compiled files, one cache per distro and architecture. Only rebuilds of a PHP version
#            benefit: every PHP release changes headers that nearly all files include
#
# Prints the path of a pbuilder config that uses them, for PBUILDER_CONFIG in functions.sh.
set -euo pipefail

distro=$1 arch=$2 branch=$3
cache=/cache
control=build/lsphp${branch#php}/debian/control
config=/tmp/pbuilder-cache.rc
hooks=/tmp/pbuilder-env-hooks

deps=$(awk '/^Build-(Depends|Conflicts)[A-Za-z-]*:/ { on = 1; print; next } /^[^ \t]/ { on = 0 } on' "$control")
[ -n "$deps" ] || { echo "ERROR: no build dependencies in $control" >&2; exit 1; }
key=$(sha256sum <<<"$deps" | cut -c1-12)
base=$cache/env/$distro-$arch-$key.tar.zst
ccache=$cache/ccache/$distro-$arch

mkdir -p "$cache/env" "$ccache" "$hooks"
# ccache 3 (focal and older) does not compress by default: the PHP versions would not fit in 1 GB.
printf '%s\n' 'max_size = 1G' 'compression = true' > "$ccache/ccache.conf"
find "$cache/env" -type f ! -name '*.lock' -mtime +60 -delete

cat > "$config" <<EOF
BASETGZ=$base
CCACHEDIR=$ccache
COMPRESSPROG="zstd -T0"
EOF

# Builds of the same distro on this server wait here until the first one has made the base system.
exec 9> "$base.lock"
flock 9
if [ -z "$(find "$base" -mtime -45 2>/dev/null)" ]; then
    echo "making $base" >&2
    rm -f "$base".new*
    cp "/var/cache/pbuilder/$distro-$arch-base.tgz" "$base.new"
    cat > "$hooks/E10build-deps" <<EOF
#!/bin/bash
set -e
$(cat D05deps)
mkdir -p /tmp/build-deps/debian
cat > /tmp/build-deps/debian/control <<'CONTROL'
Source: build-deps
Maintainer: none <none@localhost>
$deps

Package: build-deps
Architecture: any
Description: build dependencies
CONTROL
apt-get -y --no-install-recommends build-dep /tmp/build-deps
rm -rf /tmp/build-deps
EOF
    chmod +x "$hooks/E10build-deps"
    DIST=$distro ARCH=$arch pbuilder --update --configfile "$config" --basetgz "$base.new" --hookdir "$hooks" >&2
    mv "$base.new" "$base"
else
    echo "using $base" >&2
fi

echo "$config"
