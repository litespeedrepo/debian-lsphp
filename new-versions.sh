#!/usr/bin/env bash
# Print the PHP branches whose version in lsphp_versions is new or higher than in <commit>.
# Usage: new-versions.sh <commit>
set -euo pipefail

cd "$(dirname "$0")"
git cat-file -e "$1^{commit}" || { echo "ERROR: unknown commit $1" >&2; exit 1; }
old=$(git show "$1:lsphp_versions" 2>/dev/null) || { echo "lsphp_versions did not exist before" >&2; exit 0; }

# "~" sorts before everything, so 8.7.0RC1 counts as older than 8.7.0.
key() { sed -E 's/(alpha|beta|RC)/~\1/' <<<"$1"; }

branches=()
while IFS='=' read -r branch version || [ -n "$branch" ]; do
    [[ $branch == php* ]] || continue
    version=${version//[[:space:]]/}
    before=$(sed -n "s/^$branch=//p" <<<"$old" | tr -d '[:space:]')
    [ "$version" != "$before" ] || continue
    if [ -n "$before" ] && [ "$(printf '%s\n' "$(key "$before")" "$(key "$version")" | sort -V | tail -n 1)" != "$(key "$version")" ]; then
        echo "$branch: $before -> $version is a downgrade, not building" >&2
        continue
    fi
    echo "$branch: ${before:-none} -> $version" >&2
    branches+=("$branch")
done < lsphp_versions
echo "${branches[*]}"
