#!/usr/bin/env bash
set -euo pipefail

# The root hook defaults to the cluster-scoped example's name and auto-detects
# the kind, so it only needs the name and namespace of this twin.
export RESOURCE_NAME="check-resource-not-found-namespaced"
export RESOURCE_NAMESPACE="default"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_HOOK="${SCRIPT_DIR}/../../../../test/hooks/verify-allowed-status-codes.sh"

exec "${ROOT_HOOK}" "$@"
