#!/usr/bin/env bash
# Refuse to continue unless ENV_FILE points Markee at the Polar sandbox.
# `just reset-sandbox` runs this before it wipes anything: without it, a
# missing file or blank org ID silently falls back to production Polar, where
# a pasted real key burns one of its activation slots.
#
# Usage: scripts/check-sandbox-env.sh [ENV_FILE]   (default .env.local)

set -euo pipefail

env_file="${1:-.env.local}"
fail() { echo "error: $1 (copy .env.example to .env.local and fill in your sandbox values)" >&2; exit 1; }

[ -f "$env_file" ] || fail "$env_file not found"
unset MARKEE_POLAR_BASE_URL MARKEE_POLAR_ORG_ID
set -a
# shellcheck source=/dev/null
source "$env_file"
set +a
case "${MARKEE_POLAR_BASE_URL:-}" in
    *sandbox*) ;;
    *) fail "MARKEE_POLAR_BASE_URL in $env_file is not a sandbox URL (${MARKEE_POLAR_BASE_URL:-<unset>})" ;;
esac
[ -n "${MARKEE_POLAR_ORG_ID:-}" ] || fail "MARKEE_POLAR_ORG_ID in $env_file is empty"
echo "Polar sandbox: $MARKEE_POLAR_BASE_URL"
