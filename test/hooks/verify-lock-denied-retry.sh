#!/usr/bin/env bash
set -euo pipefail

# verify-lock-denied-retry.sh
# Uptest post-assert hook: an HTTP error on CREATE or UPDATE must be retried
# with the reconciler's error backoff, not taken as success (issue #197).
#
# The example PUTs to /v1/locks/<id> on the test server, which refuses the
# first PUT of each body "revision" with 409 lock-denied and accepts the repeat.
# Taken as success, a refused CREATE is only resent after the 30s creation grace
# period, and a refused UPDATE only after the next poll (1m). Retried as an
# error, the repeat follows within a few seconds.
#
# The hook asserts, from the test-server log, that the PUT after each refusal
# was sent within MAX_RETRY_GAP seconds: first for the CREATE that already
# happened, then for an UPDATE it drives by bumping the revision.

RESOURCE_NAME=${RESOURCE_NAME:-${TEST_NAME:-}}
RESOURCE_NAMESPACE=${RESOURCE_NAMESPACE:-}
RESOURCE_KIND=${RESOURCE_KIND:-requests.http.m.crossplane.io}
LOCK_PATH=${LOCK_PATH:?set LOCK_PATH to the /v1/locks/<id> path this example owns}
MAX_RETRY_GAP=${MAX_RETRY_GAP:-10}
# Must outlast one --poll interval (1m) so an unfixed provider's late retry is
# measured as a gap rather than reported as a timeout.
UPDATE_TIMEOUT=${UPDATE_TIMEOUT:-180}
LOG_NAMESPACE=${LOG_NAMESPACE:-default}
LOG_SELECTOR=${LOG_SELECTOR:-app=test-server}

if [[ -n "$RESOURCE_NAMESPACE" ]]; then
  RR_NS_ARG="-n $RESOURCE_NAMESPACE"
else
  RR_NS_ARG=""
fi

to_epoch() {
  local ts="$1"
  TZ=UTC date -d "$ts" +%s 2>/dev/null || date -u -j -f "%Y-%m-%dT%H:%M:%SZ" "$ts" +%s 2>/dev/null || echo ""
}

log_line_epoch() {
  local line="$1"
  local ts
  ts=$(echo "$line" | awk '{print $1" "$2}')
  TZ=UTC date -d "$ts" +%s 2>/dev/null || date -u -j -f "%Y/%m/%d %H:%M:%S" "$ts" +%s 2>/dev/null || echo ""
}

# provider_puts: epochs of the provider's PUTs to LOCK_PATH since the resource
# was created, in log order. Stages pick PUTs by position in this list, not by
# timestamp: the log has one-second resolution, so a stage that starts in the
# same second as an earlier stage's PUTs would otherwise count them as its own.
provider_puts() {
  local line line_epoch
  kubectl logs -n "$LOG_NAMESPACE" "$TEST_SERVER_POD" 2>/dev/null | while IFS= read -r line; do
    [[ "$line" == *"[PUT] ${LOCK_PATH} "* && "$line" == *"Go-http-client"* ]] || continue
    line_epoch=$(log_line_epoch "$line")
    [[ -n "$line_epoch" && "$line_epoch" -ge "$CREATED_EPOCH" ]] || continue
    echo "$line_epoch"
  done
}

count_puts() {
  provider_puts | grep -c . || true
}

print_diagnostics() {
  echo ""
  echo "=== Diagnostics ==="
  kubectl describe "$RESOURCE_KIND" "$RESOURCE_NAME" $RR_NS_ARG 2>/dev/null || true
  echo "Test-server lines for ${LOCK_PATH}:"
  kubectl logs -n "$LOG_NAMESPACE" "$TEST_SERVER_POD" 2>/dev/null | grep -F " ${LOCK_PATH} " | cut -c1-120 || true
}

# assert_retry_gap STAGE SKIP: the two PUTs after the first SKIP are the
# stage's refusal and its retry; the gap between them must be at most
# MAX_RETRY_GAP.
assert_retry_gap() {
  local stage="$1" skip="$2"
  local puts count
  puts=$(provider_puts | tail -n +"$((skip + 1))")
  count=$(echo -n "$puts" | grep -c . || true)
  if [[ "$count" -lt 2 ]]; then
    echo "FAIL [$stage]: expected a refused PUT and its retry to ${LOCK_PATH} after the first ${skip}, found ${count} PUT(s)"
    print_diagnostics
    exit 10
  fi
  local refused retried gap
  refused=$(echo "$puts" | sed -n 1p)
  retried=$(echo "$puts" | sed -n 2p)
  gap=$((retried - refused))
  echo "[$stage] 409 lock-denied PUT at epoch ${refused}, retry PUT at epoch ${retried}: gap ${gap}s (max ${MAX_RETRY_GAP}s)"
  if [[ "$gap" -gt "$MAX_RETRY_GAP" ]]; then
    echo "FAIL [$stage]: the refused ${stage} was resent ${gap}s later, more than ${MAX_RETRY_GAP}s: the 409 was taken as success"
    print_diagnostics
    exit 11
  fi
  echo "PASS [$stage]: refused ${stage} retried within ${gap}s"
}

echo "========================================="
echo "verify-lock-denied-retry: an HTTP error on CREATE/UPDATE is retried promptly"
echo "Resource: $RESOURCE_KIND/$RESOURCE_NAME (namespace: ${RESOURCE_NAMESPACE:-<cluster-scoped>}), path: $LOCK_PATH"
echo "========================================="

if [[ -z "$RESOURCE_NAME" ]]; then
  echo "FAIL: RESOURCE_NAME is empty"
  exit 1
fi

TEST_SERVER_POD=$(kubectl get pods -n "$LOG_NAMESPACE" -l "$LOG_SELECTOR" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
if [[ -z "$TEST_SERVER_POD" ]]; then
  echo "FAIL: Could not find test-server pod in namespace '$LOG_NAMESPACE' with selector '$LOG_SELECTOR'"
  exit 2
fi

CREATED_ISO=$(kubectl get "$RESOURCE_KIND" "$RESOURCE_NAME" $RR_NS_ARG -o jsonpath='{.metadata.creationTimestamp}')
CREATED_EPOCH=$(to_epoch "$CREATED_ISO")
if [[ -z "$CREATED_EPOCH" ]]; then
  echo "FAIL: could not read creationTimestamp of $RESOURCE_KIND/$RESOURCE_NAME"
  exit 3
fi

# --- CREATE: already happened before the asserts passed. ---
assert_retry_gap CREATE 0

# Everything sent so far belongs to the CREATE; the UPDATE's PUTs come after.
PUTS_BEFORE_UPDATE=$(count_puts)
if [[ "$PUTS_BEFORE_UPDATE" -ne 2 ]]; then
  echo "FAIL [CREATE]: expected exactly 2 PUTs (refusal, retry) before the UPDATE, found ${PUTS_BEFORE_UPDATE}"
  print_diagnostics
  exit 13
fi

# --- UPDATE: bump the revision, which the server refuses once. ---
BODY=$(kubectl get "$RESOURCE_KIND" "$RESOURCE_NAME" $RR_NS_ARG -o jsonpath='{.spec.forProvider.payload.body}')
NEW_BODY=$(echo "$BODY" | jq -c '.revision = "2"')
UPDATE_START_EPOCH=$(date -u +%s)
echo "Patching payload.body to $NEW_BODY"
kubectl patch "$RESOURCE_KIND" "$RESOURCE_NAME" $RR_NS_ARG --type merge \
  -p "$(jq -nc --arg body "$NEW_BODY" '{spec: {forProvider: {payload: {body: $body}}}}')" >/dev/null

echo "Waiting up to ${UPDATE_TIMEOUT}s for the server to hold revision 2..."
deadline=$((UPDATE_START_EPOCH + UPDATE_TIMEOUT))
while :; do
  code=$(kubectl get "$RESOURCE_KIND" "$RESOURCE_NAME" $RR_NS_ARG -o jsonpath='{.status.response.statusCode}' 2>/dev/null || echo "")
  rev=$(kubectl get "$RESOURCE_KIND" "$RESOURCE_NAME" $RR_NS_ARG -o jsonpath='{.status.response.body}' 2>/dev/null | jq -r '.revision // empty' 2>/dev/null || echo "")
  if [[ "$code" == "200" && "$rev" == "2" ]]; then
    break
  fi
  if [[ "$(date -u +%s)" -ge "$deadline" ]]; then
    echo "FAIL [UPDATE]: revision 2 not accepted within ${UPDATE_TIMEOUT}s (statusCode=${code}, revision=${rev})"
    print_diagnostics
    exit 12
  fi
  sleep 2
done

assert_retry_gap UPDATE "$PUTS_BEFORE_UPDATE"
echo "verify-lock-denied-retry: success"
