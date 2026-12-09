#!/usr/bin/env bash
# Verify a built Markee.app against the code requirement every installed
# Updater enforces (scripts/update-requirement.txt, which a Swift test pins to
# Updater.updateRequirement). A bundle that fails here would be refused as an
# update by every installed copy.
set -euo pipefail

APP="${1:?usage: verify-update-requirement.sh <path-to-Markee.app>}"
REQ_FILE="$(cd "$(dirname "$0")" && pwd)/update-requirement.txt"
REQUIREMENT="$(cat "$REQ_FILE")"

if [ -z "$REQUIREMENT" ]; then
    echo "verify-update-requirement: $REQ_FILE is empty" >&2
    exit 1
fi

codesign --verify --deep --strict --all-architectures --verbose=2 \
    -R "=$REQUIREMENT" "$APP"
echo "verify-update-requirement: $APP satisfies the updater's requirement"
