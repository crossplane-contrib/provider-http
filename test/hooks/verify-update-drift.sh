#!/usr/bin/env bash
set -euo pipefail

# verify-update-drift.sh
# Uptest post-assert hook: validate Request UPDATE (PUT) drift correction.
#
# Uptest's own update step cannot be used here: it asserts against
# status.atProvider, which this provider does not have, and it only runs for a
# resource carrying a meta.upbound.io/example-id annotation. So this hook drives
# the drift itself, the same way verify-remove-on-delete.sh drives deletion.

RESOURCE_NAME=${RESOURCE_NAME:-${TEST_NAME:-}}
RESOURCE_NAMESPACE=${RESOURCE_NAMESPACE:-${TEST_NAMESPACE:-default}}
RESOURCE_KIND=${RESOURCE_KIND:-requests.http.m.crossplane.io}
TIMEOUT=${VERIFY_UPDATE_TIMEOUT:-180}
UPDATED_AGE=${UPDATED_AGE:-31}
# Seconds to wait before re-counting PUTs. Must exceed the provider's drift poll
# interval (--poll, 1m by default) or a flapping provider would go unnoticed.
# Set to 0 to skip the settle check and keep the uptest time budget down.
SETTLE_SECONDS=${SETTLE_SECONDS:-75}
LOG_NAMESPACE=${LOG_NAMESPACE:-default}
LOG_SELECTOR=${LOG_SELECTOR:-app=test-server}
LOG_TAIL=${LOG_TAIL:-500}

if [[ -z "$RESOURCE_NAME" ]]; then
  echo "FAIL: RESOURCE_NAME is empty; set it explicitly in the per-example hook shim"
  exit 1
fi

if [[ "$RESOURCE_KIND" == "requests.http.crossplane.io" ]]; then
  RESOURCE_NAMESPACE=""
fi

if [[ -n "$RESOURCE_NAMESPACE" ]]; then
  NS_ARG="-n $RESOURCE_NAMESPACE"
else
  NS_ARG=""
fi

echo "========================================="
echo "verify-update-drift: validating PUT on spec drift"
echo "Resource: $RESOURCE_KIND/$RESOURCE_NAME (namespace: ${RESOURCE_NAMESPACE:-<cluster-scoped>})"
echo "========================================="

to_epoch() {
  local ts="$1"
  TZ=UTC date -d "$ts" +%s 2>/dev/null || date -u -j -f "%Y-%m-%dT%H:%M:%SZ" "$ts" +%s 2>/dev/null || echo ""
}

log_line_epoch() {
  local ts
  ts=$(echo "$1" | awk '{print $1" "$2}')
  TZ=UTC date -d "$ts" +%s 2>/dev/null || date -u -j -f "%Y/%m/%d %H:%M:%S" "$ts" +%s 2>/dev/null || echo ""
}

get_field() {
  kubectl get "$RESOURCE_KIND" "$RESOURCE_NAME" $NS_ARG -o jsonpath="$1" 2>/dev/null || echo ""
}

condition_status() {
  get_field "{.status.conditions[?(@.type=='$1')].status}"
}

print_diagnostics() {
  echo ""
  echo "=== Diagnostics ==="
  kubectl describe "$RESOURCE_KIND" "$RESOURCE_NAME" $NS_ARG || true
  if [[ -n "${TEST_SERVER_POD:-}" ]]; then
    echo "Recent test-server logs (tail ${LOG_TAIL}):"
    kubectl logs -n "$LOG_NAMESPACE" "$TEST_SERVER_POD" --tail="$LOG_TAIL" 2>/dev/null || true
  fi
}

# Count provider-origin requests for METHOD on PATH logged after START_EPOCH.
# The test server logs "[METHOD] /path remote - Headers: map[...]" and the
# provider identifies itself with a Go-http-client user agent, which keeps the
# count clear of the hook's own kubectl/curl traffic.
count_requests() {
  local method="$1" path="$2" start_epoch="$3"
  local logs count=0 line_epoch

  logs=$(kubectl logs -n "$LOG_NAMESPACE" "$TEST_SERVER_POD" --tail="$LOG_TAIL" 2>/dev/null || echo "")
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    echo "$line" | grep -q "\[${method}\] ${path} " || continue
    echo "$line" | grep -q "Go-http-client" || continue
    line_epoch=$(log_line_epoch "$line")
    [[ -z "$line_epoch" || -z "$start_epoch" ]] && continue
    if [[ "$line_epoch" -ge "$start_epoch" ]]; then
      count=$((count + 1))
    fi
  done <<< "$logs"

  echo "$count"
}

# === Pre-flight: resource exists and is synced ===
if ! kubectl get "$RESOURCE_KIND" "$RESOURCE_NAME" $NS_ARG >/dev/null 2>&1; then
  echo "FAIL: Resource not found: $RESOURCE_KIND/$RESOURCE_NAME"
  exit 1
fi

echo "Waiting for Synced=True (timeout ${TIMEOUT}s)..."
end=$((SECONDS + TIMEOUT))
while [[ $SECONDS -lt $end ]]; do
  [[ "$(condition_status Synced)" == "True" ]] && break
  sleep 5
done
if [[ "$(condition_status Synced)" != "True" ]]; then
  echo "FAIL: Resource never reached Synced=True"
  print_diagnostics
  exit 2
fi
echo "PASS: Resource is Synced"

# === Derive the external id from the recorded response ===
RESPONSE_BODY=$(get_field '{.status.response.body}')
if [[ -z "$RESPONSE_BODY" ]] || ! echo "$RESPONSE_BODY" | jq empty >/dev/null 2>&1; then
  echo "FAIL: status.response.body is empty or not valid JSON"
  echo "Body: $RESPONSE_BODY"
  print_diagnostics
  exit 3
fi

USER_ID=$(echo "$RESPONSE_BODY" | jq -r '.id // empty')
if [[ -z "$USER_ID" ]]; then
  echo "FAIL: Could not extract .id from status.response.body"
  echo "Body: $RESPONSE_BODY"
  print_diagnostics
  exit 4
fi
echo "Derived external user id: $USER_ID"

TEST_SERVER_POD=$(kubectl get pods -n "$LOG_NAMESPACE" -l "$LOG_SELECTOR" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
if [[ -z "$TEST_SERVER_POD" ]]; then
  echo "FAIL: Could not find test-server pod in '$LOG_NAMESPACE' with selector '$LOG_SELECTOR'"
  exit 5
fi
echo "Using test-server pod: $TEST_SERVER_POD"

USER_PATH="/v1/users/$USER_ID"

# === Introduce drift ===
# Derive the new body from the live spec rather than restating the manifest, so
# this hook stays correct if the example's payload changes.
CURRENT_BODY=$(get_field '{.spec.forProvider.payload.body}')
if ! echo "$CURRENT_BODY" | jq empty >/dev/null 2>&1; then
  echo "FAIL: spec.forProvider.payload.body is not valid JSON; cannot derive a patch"
  echo "Body: $CURRENT_BODY"
  exit 6
fi

CURRENT_AGE=$(echo "$CURRENT_BODY" | jq -r '.age // empty')
if [[ "$CURRENT_AGE" == "$UPDATED_AGE" ]]; then
  echo "FAIL: spec already has age=$UPDATED_AGE; the test would assert nothing"
  exit 7
fi

NEW_BODY=$(echo "$CURRENT_BODY" | jq -c --argjson age "$UPDATED_AGE" '.age = $age')
PATCH=$(jq -cn --arg body "$NEW_BODY" '{spec:{forProvider:{payload:{body:$body}}}}')

START_ISO=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
START_EPOCH=$(to_epoch "$START_ISO")
echo "Start time (UTC): $START_ISO (epoch: $START_EPOCH)"

echo "Patching spec.forProvider.payload.body: age $CURRENT_AGE -> $UPDATED_AGE"
kubectl patch "$RESOURCE_KIND" "$RESOURCE_NAME" $NS_ARG --type=merge -p "$PATCH" >/dev/null

# === CHECK 1: the provider issues a PUT ===
echo ""
echo "CHECK 1: Verifying the provider sends PUT $USER_PATH ..."
end=$((SECONDS + TIMEOUT))
PUT_COUNT=0
while [[ $SECONDS -lt $end ]]; do
  PUT_COUNT=$(count_requests PUT "$USER_PATH" "$START_EPOCH")
  [[ "$PUT_COUNT" -ge 1 ]] && break
  sleep 5
done
if [[ "$PUT_COUNT" -lt 1 ]]; then
  echo "FAIL: No provider-origin PUT to $USER_PATH observed after the spec change"
  print_diagnostics
  exit 8
fi
echo "PASS: Observed PUT $USER_PATH"

# === CHECK 2: the change converges and is observed ===
echo ""
echo "CHECK 2: Verifying the update converges (status reflects age=$UPDATED_AGE, Synced=True)..."
end=$((SECONDS + TIMEOUT))
OBSERVED_AGE=""
while [[ $SECONDS -lt $end ]]; do
  OBSERVED_AGE=$(get_field '{.status.response.body}' | jq -r '.age // empty' 2>/dev/null || echo "")
  if [[ "$OBSERVED_AGE" == "$UPDATED_AGE" && "$(condition_status Synced)" == "True" ]]; then
    break
  fi
  sleep 5
done
if [[ "$OBSERVED_AGE" != "$UPDATED_AGE" ]]; then
  echo "FAIL: status.response.body.age is '$OBSERVED_AGE', want '$UPDATED_AGE'"
  print_diagnostics
  exit 9
fi
if [[ "$(condition_status Synced)" != "True" ]]; then
  echo "FAIL: Resource is not Synced after the update converged"
  print_diagnostics
  exit 10
fi
echo "PASS: Update converged and the provider observed it"

# === CHECK 3: no flapping ===
# A provider whose up-to-date check is never satisfied keeps PUTting on every
# reconcile. That still passes CHECK 1 and CHECK 2, so assert the PUT count is
# exactly 1 and stays 1 across at least one poll interval.
echo ""
echo "CHECK 3: Verifying the provider does not re-send PUT once up to date..."
PUT_COUNT=$(count_requests PUT "$USER_PATH" "$START_EPOCH")
if [[ "$PUT_COUNT" -ne 1 ]]; then
  echo "FAIL: Expected exactly 1 PUT to $USER_PATH, counted $PUT_COUNT"
  print_diagnostics
  exit 11
fi
echo "PUT count immediately after convergence: $PUT_COUNT"

if [[ "$SETTLE_SECONDS" -gt 0 ]]; then
  echo "Waiting ${SETTLE_SECONDS}s (> one --poll interval) to confirm no further PUTs..."
  sleep "$SETTLE_SECONDS"

  PUT_COUNT_AFTER=$(count_requests PUT "$USER_PATH" "$START_EPOCH")
  if [[ "$PUT_COUNT_AFTER" -ne 1 ]]; then
    echo "FAIL: PUT count grew from 1 to $PUT_COUNT_AFTER during the settle window;"
    echo "      the provider is re-sending UPDATE even though it is up to date"
    print_diagnostics
    exit 12
  fi
  echo "PASS: PUT count still $PUT_COUNT_AFTER after ${SETTLE_SECONDS}s"
else
  echo "SKIP: settle check disabled (SETTLE_SECONDS=0)"
fi

echo ""
echo "verify-update-drift: success"
