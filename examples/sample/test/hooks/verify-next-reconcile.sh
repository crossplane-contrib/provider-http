#!/usr/bin/env bash
set -euo pipefail

# The root hook defaults to the namespaced resource, so point it at the
# cluster-scoped twin. kubectl ignores -n for cluster-scoped resources, so the
# root hook's "default" namespace fallback is harmless here.
export TEST_NAME="cluster-nextreconcile"
export RESOURCE_KIND="disposablerequests.http.crossplane.io"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_HOOK="${SCRIPT_DIR}/../../../../test/hooks/verify-next-reconcile.sh"

exec "${ROOT_HOOK}" "$@"
