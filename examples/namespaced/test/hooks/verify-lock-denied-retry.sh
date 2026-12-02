#!/usr/bin/env bash
set -euo pipefail

export RESOURCE_NAME="lock-denied-retry-namespaced"
export RESOURCE_KIND="requests.http.m.crossplane.io"
export RESOURCE_NAMESPACE="default"
export LOCK_PATH="/v1/locks/namespaced-retry"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_HOOK="${SCRIPT_DIR}/../../../../test/hooks/verify-lock-denied-retry.sh"

exec "${ROOT_HOOK}" "$@"
