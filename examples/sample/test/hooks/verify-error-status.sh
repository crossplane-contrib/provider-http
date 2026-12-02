#!/usr/bin/env bash
set -euo pipefail

# The root hook defaults to the namespaced resource, so point it at the
# cluster-scoped twin. LOG_NAMESPACE stays "default" because the test-server
# deployment lives there regardless of the tested resource's scope.
export TEST_NAME="cluster-error"
export RESOURCE_KIND="disposablerequests.http.crossplane.io"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_HOOK="${SCRIPT_DIR}/../../../../test/hooks/verify-error-status.sh"

exec "${ROOT_HOOK}" "$@"
