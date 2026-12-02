#!/usr/bin/env bash
set -euo pipefail

export RESOURCE_NAME="lock-denied-retry-sample"
export RESOURCE_KIND="requests.http.crossplane.io"
export RESOURCE_NAMESPACE=""
export LOCK_PATH="/v1/locks/cluster-retry"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_HOOK="${SCRIPT_DIR}/../../../../test/hooks/verify-lock-denied-retry.sh"

exec "${ROOT_HOOK}" "$@"
