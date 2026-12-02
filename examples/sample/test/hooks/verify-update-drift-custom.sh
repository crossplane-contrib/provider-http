#!/usr/bin/env bash
set -euo pipefail

export RESOURCE_NAME="manage-user-update-custom"
export RESOURCE_KIND="requests.http.crossplane.io"
export RESOURCE_NAMESPACE=""

# Keep the settle (no-flap) check enabled here: a never-satisfiable CUSTOM
# expectedResponseCheck is the most likely way to get a provider that PUTs on
# every reconcile, so this is the highest-value place to spend the wall clock.
export SETTLE_SECONDS="${SETTLE_SECONDS:-75}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_HOOK="${SCRIPT_DIR}/../../../../test/hooks/verify-update-drift.sh"

exec "${ROOT_HOOK}" "$@"
