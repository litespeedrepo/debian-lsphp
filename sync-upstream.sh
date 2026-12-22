#!/usr/bin/env bash
# Sync the PHP patches of the phpNN branches with Ondřej Surý's Debian packages.
# Commits on the local phpNN branches; never pushes. See --help.
set -uo pipefail
if ((BASH_VERSINFO[0] < 4)); then
    echo "ERROR: bash 4 or newer is required (found $BASH_VERSION)" >&2
    exit 1
fi

usage() {
    cat << 'EOF'
Usage: ./sync-upstream.sh [options] <all | phpNN>...

Replaces build/lsphpNN/patches with the patch series of Sury's current phpN.N
package, minus the patches listed in build/lsphpNN/sury-exclude and anything
that only touches sapi/litespeed, checks in Docker that the series applies, and
commits on the local phpNN branch. Nothing is pushed.

Options:
  --dry-run               show what would change, commit nothing
  --build                 also build and install the debs and smoke-test them (slow)
  --no-verify             skip the Docker check
  --continue              verify and commit a PENDING branch after fixing its worktree
  --abort                 throw away a PENDING branch's worktree
  --seed-exclude <file>   first sync only: use <file> as sury-exclude (one branch)
  -h, --help              show this help

sury-exclude: one "<patch name without NNNN-> <reason>" per line.

Statuses: SYNCED, UP-TO-DATE, SKIPPED (Sury ships another PHP version),
PENDING (needs manual work), FAILED, DRY-RUN, ABORTED.
Environment: SURY_MIRROR (https://packages.sury.org/php), SURY_DIST (bookworm),
SYNC_CACHE (~/.cache/lsphp-sync)
EOF
}

SURY_MIRROR=${SURY_MIRROR:-https://packages.sury.org/php}
SURY_DIST=${SURY_DIST:-bookworm}
SEED_EXCLUDE=

# repo_flag <flag>: is it known?  repo_flag <flag> <value>: set it.
repo_flag() {
    case $1 in
        --seed-exclude) SEED_EXCLUDE=${2:-} ;;
        *) return 1 ;;
    esac
}

check_repo_flags() {
    [ -n "$SEED_EXCLUDE" ] || return 0
    [ "$ALL" = 0 ] && [ ${#BRANCHES[@]} -eq 1 ] || usage_error "--seed-exclude needs exactly one branch"
    [ -f "$SEED_EXCLUDE" ] || usage_error "$SEED_EXCLUDE does not exist"
}

pathspecs() { echo "build/lsphp$NN/patches build/lsphp$NN/sury-exclude"; }

VERIFY_IMAGE=lsphp-sync-verify:bookworm
BUILD_IMAGE=lsphp-sync-build:bookworm

dockerfile() {
    case $1 in
        "$VERIFY_IMAGE")
            cat << 'EOF'
FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends quilt patch ca-certificates \
    && rm -rf /var/lib/apt/lists/*
EOF
            ;;
        "$BUILD_IMAGE")
            cat << 'EOF'
FROM debian:bookworm
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y build-essential devscripts quilt ca-certificates \
    && rm -rf /var/lib/apt/lists/*
EOF
            ;;
    esac
}

fetch_sources() {
    download "https://www.php.net/distributions/php-$VER.tar.gz" "$CACHE/src/php-$VER.tar.gz" &&
        download "https://www.litespeedtech.com/packages/lsapi/php-litespeed-$LSAPI.tgz" \
            "$CACHE/src/php-litespeed-$LSAPI.tgz"
}

verified_line() {
    echo "- verified: quilt push -a applies all $(series_entries "$WT/build/lsphp$NN/patches/series" | grep -c .) patches on php-$VER + LSAPI $LSAPI ($VERIFY_IMAGE)"
}

built_line() {
    echo "- built: dpkg-buildpackage + phpize + session smoke test on bookworm/$(docker version --format '{{.Server.Arch}}')"
}

# series_entries <series>: patch names without comments and options
series_entries() { awk '!/^[[:space:]]*(#|$)/ { print $1 }' "$1"; }
slug() { echo "${1#[0-9][0-9][0-9][0-9]-}"; }

# sury_source <package>: prints version, directory, sha256 and name of the debian tarball
sury_source() {
    curl -fsSL "$SURY_MIRROR/dists/$SURY_DIST/main/source/Sources.gz" | gunzip -c | awk -v p="$1" '
        BEGIN { RS = ""; FS = "\n" }
        $1 == "Package: " p {
            ver = dir = sha = name = ""; sums = 0
            for (i = 2; i <= NF; i++) {
                if ($i !~ /^ /) sums = ($i ~ /^Checksums-Sha256:/)
                if ($i ~ /^Version: /) ver = substr($i, 10)
                else if ($i ~ /^Directory: /) dir = substr($i, 12)
                else if (sums && $i ~ /\.debian\.tar\.xz$/) { split($i, a, " "); sha = a[1]; name = a[3] }
            }
        }
        END { print ver, dir, sha, name }'
}

# Returns 0 when there is something to verify and commit, 1 when the branch is done.
sync_branch() {
    local dir=$WT/build/lsphp$NN version srcdir sha name tarball entry extra s reason n was excluded= stale= sess=0
    local exclude=$dir/sury-exclude patches=$dir/patches sury=$RUN/sury/debian/patches new=$RUN/new

    if [ -n "$SEED_EXCLUDE" ]; then
        [ ! -e "$exclude" ] || { finish FAILED "build/lsphp$NN/sury-exclude already exists"; return 1; }
        cat "$SEED_EXCLUDE" > "$exclude"
    fi
    [ -f "$exclude" ] || { finish FAILED "build/lsphp$NN/sury-exclude missing (use --seed-exclude)"; return 1; }

    read -r version srcdir sha name < <(sury_source "php$V")
    [ -n "$name" ] || { finish FAILED "no php$V source package in $SURY_MIRROR ($SURY_DIST)"; return 1; }
    s=${version#*:}
    s=${s%-*}
    if [ "$s" != "$VER" ]; then
        finish SKIPPED "upstream is $s, lsphp_versions is $VER"
        return 1
    fi
    tarball=$CACHE/sury/$name
    download "$SURY_MIRROR/$srcdir/$name" "$tarball" || { finish FAILED "cannot download $name"; return 1; }
    if [ "$(sha256 "$tarball")" != "$sha" ]; then
        rm -f "$tarball"
        finish FAILED "sha256 mismatch for $name"
        return 1
    fi
    mkdir -p "$RUN/sury" "$new"
    tar -xJf "$tarball" -C "$RUN/sury" debian/patches || { finish FAILED "cannot extract $name"; return 1; }
    say "$B: Sury $version"

    series_entries "$patches/series" > "$RUN/old-entries"
    series_entries "$sury/series" > "$RUN/sury-entries"
    while read -r entry; do slug "$entry"; done < "$RUN/old-entries" > "$RUN/old-slugs"
    while read -r entry; do slug "$entry"; done < "$RUN/sury-entries" > "$RUN/sury-slugs"
    was=$(grep -c . "$RUN/old-entries")

    while read -r entry extra; do
        [[ -n $entry && $entry != \#* ]] || continue
        [ -z "$extra" ] || { finish FAILED "unsupported series entry: $entry $extra"; return 1; }
        s=$(slug "$entry")
        reason=$(awk -v s="$s" '$1 == s { sub(/^[^ \t]+[ \t]*/, ""); print; exit }' "$exclude")
        if awk -v s="$s" '$1 == s { x = 1 } END { exit !x }' "$exclude"; then
            echo "# NOTE (lsphp): $entry dropped - $reason" >> "$new/series"
            excluded+="${excluded:+, }$s"
            continue
        fi
        if ! without_litespeed "$sury/$entry" "$new/$entry" "$RUN/stripped/$entry.diff"; then
            rm -f "$new/$entry"
            echo "# NOTE (lsphp): $entry dropped - only touches sapi/litespeed, replaced by LSAPI sources before patching" >> "$new/series"
            item "drop $entry (litespeed-only)"
            continue
        fi
        [ "$STRIPPED" = 0 ] || item "strip sapi/litespeed hunks from $entry"
        if LC_ALL=C grep -aqE '^\+.*/var/lib/php/sessions' "$new/$entry"; then
            LC_ALL=C sed -e '/^+++ /b' -e "/^+/s|/var/lib/php/sessions|/var/lib/lsphp$NN/sessions|g" \
                "$new/$entry" > "$RUN/tmp" && mv "$RUN/tmp" "$new/$entry"
        fi
        if [ "$s" = session_save_path.patch ]; then
            if ! LC_ALL=C grep -aqE "^\+.*\"session\.save_path\".*\"/var/lib/lsphp$NN/sessions\"" "$new/$entry"; then
                finish FAILED "session_save_path: path not found"
                return 1
            fi
            sess=1
        fi
        echo "$entry" >> "$new/series"
        grep -qxF "$s" "$RUN/old-slugs" || item "add $entry"
    done < "$sury/series"

    while read -r entry; do
        grep -qxF "$(slug "$entry")" "$RUN/sury-slugs" || item "drop $entry (not in Sury)"
    done < "$RUN/old-entries"
    while read -r s reason; do
        [[ -n $s && $s != \#* ]] || continue
        grep -qxF "$s" "$RUN/sury-slugs" || stale+=" $s"
    done < "$exclude"
    [ -z "$stale" ] || say "$B: WARNING: stale exclude entry$stale"

    while read -r entry; do rm -f "$patches/$entry"; done < "$RUN/old-entries"
    for entry in "$patches"/*.patch; do
        [ -e "$entry" ] || continue
        ! grep -qxF "$(slug "${entry##*/}")" "$RUN/sury-slugs" || rm -f "$entry"
    done
    cp "$new"/* "$patches/"

    git -C "$WT" add -A -- "build/lsphp$NN/patches" "build/lsphp$NN/sury-exclude"
    if git -C "$WT" diff --cached --quiet && [ -f "$WT/UPSTREAM.txt" ]; then
        finish UP-TO-DATE "Sury $version${stale:+; stale exclude entry$stale}"
        return 1
    fi
    n=$(series_entries "$new/series" | grep -c .)
    printf 'sury_version=%s\nsury_source=%s\n' "$version" "$SURY_MIRROR/$srcdir/$name" > "$RUN/upstream"
    {
        printf 'lsphp%s: sync patches with Sury php%s %s\n\n' "$NN" "$V" "$version"
        printf -- '- source: %s (sha256 %s)\n' "$SURY_MIRROR/$srcdir/$name" "$sha"
        printf -- '- %s patches applied (was %s)\n' "$n" "$was"
        [ -z "$excluded" ] || printf -- '- excluded per sury-exclude: %s\n' "$excluded"
        [ "$sess" = 0 ] || printf -- '- session.save_path defaults to /var/lib/lsphp%s/sessions\n' "$NN"
        cat "$RUN/items"
    } > "$RUN/msg"
}

# --- container scripts -----------------------------------------------------

read -r -d '' VERIFY_SCRIPT << 'EOF'
mkdir /tmp/v; cd /tmp/v
tar xzf /src/php-$VER.tar.gz
tar xzf /src/php-litespeed-$LSAPI.tgz
cp -af litespeed-$LSAPI/*.c litespeed-$LSAPI/*.h php-$VER/sapi/litespeed/
tree=php-$VER
@LSAPI_CHECK@
cp -a /wt/build/lsphp$NN/patches php-$VER/
cd php-$VER
quilt push -a
EOF

read -r -d '' BUILD_SCRIPT << 'EOF'

rm -rf patches .pc
cp -a /wt/build/lsphp$NN/debian .
sed -i -e "s/#VERSION#/$VER/g" -e "s/#BUILD_REVISION#/1/g" -e "s/#DIST#/bookworm/g" \
    -e "s/#DATE#/$(date +'%a, %d %b %Y %T')/g" -e "s/#PHP_VERSION#/$NN/g" debian/changelog
cp -r ext/calendar /tmp/cal
apt-get update
apt-get -y build-dep ./
DEB_BUILD_OPTIONS="nocheck parallel=$(nproc)" dpkg-buildpackage -b -us -uc
# as on a real install: lsphp74 depends on lsphp74-json, which is only in the LiteSpeed repo
echo "deb [trusted=yes] https://rpms.litespeedtech.com/debian/ bookworm main" > /etc/apt/sources.list.d/litespeed.list
apt-get update
apt-get -y install $(ls /tmp/v/*.deb | grep -v dbgsym)
[ "$(dpkg-query -W -f '${Version}' lsphp$NN)" = "$(dpkg-deb -f /tmp/v/lsphp${NN}_*.deb Version)" ]
echo "=== smoke test"; set -x
p=/usr/local/lsws/lsphp$NN
ini=$p/etc/php/${NN:0:1}.${NN:1}/litespeed/php.ini
$p/bin/lsphp -v
[ "$($p/bin/php -r 'echo json_encode([1]);')" = '[1]' ]
test -f $p/lib/php/build/phpize.m4
cd /tmp/cal; $(ls $p/bin/phpize* | head -n 1); ./configure --with-php-config=$(ls $p/bin/php-config* | head -n 1); make
# sessions: default path, writable by an unprivileged user, cleaned up by the real cron job
cd /
s=/var/lib/lsphp$NN/sessions
[ "$($p/bin/php -n -r 'echo ini_get("session.save_path");')" = $s ]
[ "$($p/bin/php -r 'echo ini_get("session.gc_probability");')" = 0 ]
[ "$(stat -c '%a %U:%G' $s)" = '1733 root:root' ]
runuser -u nobody -- $p/bin/php -n -r 'session_start(); $_SESSION["x"] = 1; session_write_close();'
ls $s/sess_*; $p/bin/sessionclean; ls $s/sess_*
sed -i -E 's/^session\.gc_maxlifetime.*/session.gc_maxlifetime = 1/' $ini
mkdir -p /srv/alt; touch /srv/alt/sess_x; printf '\nsession.save_path = "/srv/alt"\n' >> $ini
sed -i 's/^09,39/*/' /etc/cron.d/lsphp$NN-common; cron
sleep 200
[ -z "$(ls $s/sess_* /srv/alt/sess_* 2>/dev/null)" ]
echo "=== smoke test passed"
EOF

# ---------------------------------------------------------------------------
# Shared part: identical in rpm-lsphp and debian-lsphp. Change both together.
# ---------------------------------------------------------------------------

say() { printf '%s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
usage_error() { printf 'ERROR: %s\n\n' "$*" >&2; usage >&2; exit 2; }

item() { printf -- '- %s\n' "$*" >> "$RUN/items"; }
manual() { printf '%s\n' "$*" >> "$RUN/manual"; item "merged by hand: $*"; }

set_status() {
    STATUS[$B]=$1
    DETAIL[$B]=${2:-}
    say "$B: $1${2:+ - $2}"
}

drop_worktree() {
    git -C "$REPO" worktree remove --force "$WT" 2> /dev/null
    rm -rf "$RUN"
}

# Final status for a branch whose worktree holds nothing worth keeping.
finish() {
    drop_worktree
    set_status "$@"
}

pending() {
    set_status PENDING "$1. Worktree: $WT. Fix there, then: ./sync-upstream.sh --continue $B  (or --abort $B)"
}

sha256() {
    if command -v sha256sum > /dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | awk '{ print $1 }'
}

# download <url> <file>: keeps an existing file.
download() {
    [ -s "$2" ] && return 0
    mkdir -p "$(dirname "$2")"
    curl -fsSL -o "$2.tmp" "$1" && mv "$2.tmp" "$2"
}

# strip_litespeed <in> <out> <stripped-out>: drop the file sections under sapi/litespeed.
strip_litespeed() {
    # shellcheck disable=SC2016
    LC_ALL=C awk -v stripped="$3" '
function flush(   i) {
    if (n == 0) return
    if (drop) {
        printf "# NOTE (lsphp): %s hunks dropped - sapi/litespeed is replaced by LSAPI sources before patching\n", path
        for (i = 1; i <= n; i++) print sec[i] >> stripped
        dropped++
    } else { for (i = 1; i <= n; i++) print sec[i]; kept++ }
    n = 0; drop = 0; path = ""
}
function add(l) { sec[++n] = l }
function hdr(l) {
    if (l ~ /^(diff |--- |\+\+\+ )/ && match(l, /sapi\/litespeed\/[^ \t]+/)) {
        drop = 1
        if (path == "" || l ~ /^\+\+\+ /) path = substr(l, RSTART, RLENGTH)
    }
}
BEGIN { state = "OUT"; o = 0; w = 0 }
state == "HUNK" && (o > 0 || w > 0) {
    c = substr($0, 1, 1)
    if (c == "-") o--; else if (c == "+") w--; else if (c != "\\") { o--; w-- }
    add($0); next
}
state == "HUNK" && /^\\/ { add($0); next }
/^@@ -[0-9]+(,[0-9]+)? \+[0-9]+(,[0-9]+)? @@/ && state != "OUT" {
    split($0, f, " ")
    o = (f[2] ~ /,/) ? substr(f[2], index(f[2], ",") + 1) + 0 : 1
    w = (f[3] ~ /,/) ? substr(f[3], index(f[3], ",") + 1) + 0 : 1
    state = "HUNK"; add($0); next
}
/^diff / { flush(); state = "HDR"; add($0); hdr($0); next }
/^--- / && state != "HDR" { flush(); state = "HDR"; add($0); hdr($0); next }
state == "HDR" { add($0); hdr($0); next }
{ flush(); state = "OUT"; print }
END { flush(); printf "kept=%d dropped=%d\n", kept, dropped > "/dev/stderr" }
' "$1" > "$2"
}

# without_litespeed <in> <out> <stripped-out>: byte-for-byte copy unless the patch touches
# sapi/litespeed. Sets STRIPPED=1 when sections were dropped; returns 1 when nothing is left.
without_litespeed() {
    local counts
    STRIPPED=0
    if ! LC_ALL=C grep -aqE '^(diff |--- |\+\+\+ ).*sapi/litespeed/' "$1"; then
        cp "$1" "$2"
        return
    fi
    counts=$(strip_litespeed "$1" "$2" "$3" 2>&1)
    [[ $counts == *dropped=0* ]] || STRIPPED=1
    [[ $counts != *kept=0\ * ]]
}

ensure_image() {
    docker image inspect "$1" > /dev/null 2>&1 && return
    say "building docker image $1"
    dockerfile "$1" | docker build --quiet -t "$1" - > /dev/null
}

# run_container <image> <script> <log>
run_container() {
    ensure_image "$1" || { say "cannot build docker image $1" > "$3"; return 1; }
    docker run --rm -e NN="$NN" -e VER="$VER" -e LSAPI="$LSAPI" \
        -v "$WT:/wt:ro" -v "$CACHE/src:/src:ro" -v "$RUN:/scratch" \
        "$1" bash -euo pipefail -c "$2" > "$3" 2>&1
}

# Runs in the container with $tree = directory holding the LSAPI sapi/litespeed sources.
# shellcheck disable=SC2016
LSAPI_CHECK='
: > /scratch/lsapi-check.txt
for d in /scratch/stripped/*.diff; do
    [ -e "$d" ] || continue
    if patch -p1 -R --dry-run -f -s -d "$tree" < "$d"; then r=OK; else r=MISSING; fi
    echo "LSAPI-$r $(basename "$d" .diff)" >> /scratch/lsapi-check.txt
done
'
VERIFY_SCRIPT=${VERIFY_SCRIPT/@LSAPI_CHECK@/"$LSAPI_CHECK"}

open_worktree() {
    local err
    if [ -e "$WT" ]; then
        set_status FAILED "pending worktree at $WT; fix it and run --continue $B, or --abort $B"
        return 1
    fi
    git -C "$REPO" worktree prune
    if ! git -C "$REPO" show-ref --verify --quiet "refs/remotes/origin/$B"; then
        set_status FAILED "origin has no branch $B"
        return 1
    fi
    rm -rf "$RUN"
    mkdir -p "$RUN/stripped" "$(dirname "$WT")"
    if git -C "$REPO" show-ref --verify --quiet "refs/heads/$B"; then
        err=$(git -C "$REPO" worktree add --quiet "$WT" "$B" 2>&1) || { finish FAILED "$err"; return 1; }
        if ! git -C "$WT" merge --quiet --ff-only "origin/$B" > /dev/null 2>&1; then
            finish FAILED "local $B has diverged from origin/$B"
            return 1
        fi
    else
        err=$(git -C "$REPO" worktree add --quiet --track -b "$B" "$WT" "origin/$B" 2>&1) ||
            { finish FAILED "$err"; return 1; }
    fi
}

commit_branch() {
    cat "$RUN/msg" "$RUN/results" > "$RUN/commit-msg"
    cp "$RUN/upstream" "$WT/UPSTREAM.txt"
    if ! git -C "$WT" add -A -- $(pathspecs) UPSTREAM.txt ||
        ! git -C "$WT" commit --quiet -F "$RUN/commit-msg"; then
        pending "git commit failed"
        return
    fi
    if ! git -C "$REPO" worktree remove "$WT"; then
        set_status SYNCED "committed, but the worktree has other changes: $WT"
        return
    fi
    rm -rf "$RUN"
    set_status SYNCED "$(git -C "$REPO" log -1 --format='%h %s' "$B")${1:+ ($1)}"
}

verify_and_commit() {
    local missing=
    : > "$RUN/results"
    if [ -e "$RUN/baseline-only" ] && [ "$BUILD" = 0 ]; then
        commit_branch
        return
    fi
    if [ "$VERIFY" = 0 ]; then
        say "- verified: NO (--no-verify)" >> "$RUN/results"
        commit_branch
        return
    fi
    fetch_sources || { pending "cannot download the sources"; return; }
    say "$B: verifying in $VERIFY_IMAGE"
    if ! run_container "$VERIFY_IMAGE" "$VERIFY_SCRIPT" "$RUN/verify.log"; then
        tail -n 40 "$RUN/verify.log"
        pending "verification failed, see $RUN/verify.log"
        return
    fi
    verified_line >> "$RUN/results"
    missing=$(sed -n 's/^LSAPI-MISSING //p' "$RUN/lsapi-check.txt" | tr '\n' ' ')
    [ -z "$missing" ] ||
        say "- WARNING: stripped sapi/litespeed hunks not found in LSAPI $LSAPI: ${missing% }" >> "$RUN/results"
    if [ "$BUILD" = 1 ]; then
        say "$B: building in $BUILD_IMAGE"
        if ! run_container "$BUILD_IMAGE" "$VERIFY_SCRIPT"$'\n'"$BUILD_SCRIPT" "$RUN/build.log"; then
            tail -n 40 "$RUN/build.log"
            pending "build failed, see $RUN/build.log"
            return
        fi
        built_line >> "$RUN/results"
        mkdir -p "$CACHE/logs/$NAME"
        cp "$RUN/build.log" "$CACHE/logs/$NAME/$B-build.log"
    fi
    commit_branch "${missing:+LSAPI-MISSING: ${missing% }}"
}

run_branch() {
    B=$1
    NN=${B#php}
    V=${NN:0:1}.${NN:1}
    WT=$CACHE/worktrees/$NAME/$B
    RUN=$CACHE/run/$NAME/$B

    if [ "$MODE" != sync ]; then
        if [ ! -d "$WT" ]; then
            set_status FAILED "no pending worktree at $WT"
        elif [ "$MODE" = abort ]; then
            finish ABORTED
        elif [ ! -f "$RUN/msg" ]; then
            set_status FAILED "$RUN/msg is missing; run --abort $B and sync again"
        else
            VER=$(git -C "$REPO" show origin/main:lsphp_versions | sed -n "s/^$B=//p" | tr -d '[:space:]')
            verify_and_commit
        fi
        return
    fi

    open_worktree || return
    VER=$(git -C "$REPO" show origin/main:lsphp_versions | sed -n "s/^$B=//p" | tr -d '[:space:]')
    : > "$RUN/items"
    : > "$RUN/manual"
    sync_branch || return
    if [ "$DRY" = 1 ]; then
        cat "$RUN/msg"
        sed 's/^/NEEDS MANUAL WORK: /' "$RUN/manual"
        git -C "$WT" status --short
        finish DRY-RUN "$(grep -c . "$RUN/manual" | sed 's/$/ manual item(s)/')"
    elif [ -s "$RUN/manual" ]; then
        pending "$(tr '\n' ';' < "$RUN/manual" | sed 's/;$//; s/;/; /g')"
    else
        verify_and_commit
    fi
}

CACHE=${SYNC_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/lsphp-sync}
REPO=$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel) || exit 1
NAME=$(basename "$REPO")
MODE=sync DRY=0 VERIFY=1 BUILD=0 ALL=0
BRANCHES=()
declare -A STATUS DETAIL

while [ $# -gt 0 ]; do
    case $1 in
        -h | --help) usage; exit 0 ;;
        --dry-run) DRY=1 ;;
        --no-verify) VERIFY=0 ;;
        --build) BUILD=1 ;;
        --continue | --abort)
            [ "$MODE" = sync ] || usage_error "use only one of --continue and --abort"
            MODE=${1#--}
            ;;
        -*)
            repo_flag "$1" || usage_error "unknown option $1"
            [ $# -ge 2 ] || usage_error "$1 needs a value"
            repo_flag "$1" "$2"
            shift
            ;;
        all) ALL=1 ;;
        php[0-9][0-9]) BRANCHES+=("$1") ;;
        *) usage_error "unknown branch $1" ;;
    esac
    shift
done
if [ "$ALL" = 0 ] && [ ${#BRANCHES[@]} -eq 0 ]; then
    usage
    exit 0
fi
[ "$BUILD" = 0 ] || [ "$DRY$VERIFY" = 01 ] || usage_error "--build cannot be combined with --dry-run or --no-verify"
[ "$MODE" = sync ] || [ "$DRY" = 0 ] || usage_error "--dry-run cannot be combined with --$MODE"
check_repo_flags

for tool in git curl awk tar gunzip; do
    command -v "$tool" > /dev/null || die "$tool is required"
done
if [ "$MODE" != abort ] && [ "$DRY" = 0 ] && [ "$VERIFY" = 1 ]; then
    docker info > /dev/null 2>&1 || die "docker is required for verification (or pass --no-verify)"
fi
if [ "$MODE" = sync ]; then
    git -C "$REPO" fetch --quiet origin '+refs/heads/*:refs/remotes/origin/*' || die "git fetch failed"
fi
LSAPI=$(git -C "$REPO" show origin/main:lsapi_version | tr -d '[:space:]')
[[ $LSAPI =~ ^[0-9]+(\.[0-9]+)*$ ]] || die "cannot read the LSAPI version from origin/main:lsapi_version"

if [ "$ALL" = 1 ]; then
    BRANCHES=()
    while read -r b; do
        [ "$MODE" = sync ] || [ -d "$CACHE/worktrees/$NAME/$b" ] || continue
        BRANCHES+=("$b")
    done < <(git -C "$REPO" for-each-ref --format='%(refname:lstrip=3)' 'refs/remotes/origin/php[0-9][0-9]' | sort)
    [ ${#BRANCHES[@]} -gt 0 ] || die "no matching branches"
fi

for b in "${BRANCHES[@]}"; do
    run_branch "$b"
done

say
rc=0
for b in "${BRANCHES[@]}"; do
    printf '%s  %-10s  %s\n' "$b" "${STATUS[$b]}" "${DETAIL[$b]}"
    case ${STATUS[$b]} in PENDING | FAILED) rc=1 ;; esac
done
exit $rc
