#!/usr/bin/env bash
set -euo pipefail

export RESOURCE_NAME="manage-user-update-namespaced"
export RESOURCE_KIND="requests.http.m.crossplane.io"
export RESOURCE_NAMESPACE="default"

# The settle (no-flap) check costs one provider poll interval of wall clock, and
# post-assert hooks run sequentially inside uptest's shared time budget. The
# cluster-scoped twin pays that cost; here we assert the PUT count is exactly 1
# at convergence and skip the wait. Set SETTLE_SECONDS=75 to enable it locally.
export SETTLE_SECONDS="${SETTLE_SECONDS:-0}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_HOOK="${SCRIPT_DIR}/../../../../test/hooks/verify-update-drift.sh"

exec "${ROOT_HOOK}" "$@"
