#!/usr/bin/env bash
# Check that the app and both Quick Look extensions carry the same
# CFBundleShortVersionString and CFBundleVersion (an embedded extension's
# version must match its host's). With --tag vX.Y.Z[-suffix], also check that
# the version equals the tag minus its pre-release suffix, so a v1.0.0-rc.1
# tag dry-runs the release against 1.0.0.
#
# Usage: scripts/check-plist-versions.sh [--tag <tag>] [resources-dir]
#        (default resources-dir: Resources/ beside this script)

set -euo pipefail

TAG=""
if [ "${1:-}" = "--tag" ]; then
    TAG="${2:?--tag needs a value}"
    shift 2
fi
DIR="${1:-$(cd "$(dirname "$0")/.." && pwd)/Resources}"
PLISTS=(Info.plist QuickLookPreview-Info.plist QuickLookThumbnail-Info.plist)

fail=0
for key in CFBundleShortVersionString CFBundleVersion; do
    first=""
    for p in "${PLISTS[@]}"; do
        if ! value=$(plutil -extract "$key" raw "$DIR/$p" 2>/dev/null); then
            echo "check-plist-versions: $DIR/$p has no $key" >&2
            fail=1
            continue
        fi
        echo "$p $key=$value"
        if [ -z "$first" ]; then
            first="$value"
        elif [ "$value" != "$first" ]; then
            echo "check-plist-versions: $key differs: $p has $value, ${PLISTS[0]} has $first" >&2
            fail=1
        fi
    done
done

if [ -n "$TAG" ]; then
    tag_version="${TAG#v}"
    base_version="${tag_version%%-*}"
    plist_version=$(plutil -extract CFBundleShortVersionString raw "$DIR/${PLISTS[0]}")
    if [ "$base_version" != "$plist_version" ]; then
        echo "check-plist-versions: tag $TAG does not match Info.plist version $plist_version. Bump the three Resources/*Info.plist before tagging." >&2
        fail=1
    fi
fi

exit "$fail"
