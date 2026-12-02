#!/usr/bin/env bash
set -euo pipefail

# verify-lock-denied-retry.sh
# Uptest post-assert hook: an HTTP error on CREATE, UPDATE or REMOVE must be
# reported as an error, not taken as success (issue #197).
#
# The example targets /v1/locks/<id> on the test server, which refuses the
# first PUT of each body "revision", and the first DELETE, with 409 lock-denied
# and accepts the repeat. Taken as success, a refused CREATE is only resent
# after the creation grace period, and a refused UPDATE only after the next poll
# (1m). Retried as an error, the repeat follows within a few seconds.
#
# The hook asserts, from the test-server log, that the PUT after each refusal
# was sent within MAX_RETRY_GAP seconds: first for the CREATE that already
# happened, then for an UPDATE it drives by bumping the revision. It then
# creates a copy of the example on its own lock, deletes it, and asserts the
# refused DELETE was reported as a CannotDeleteExternalResource warning, and
# that the retry deleted it. The example itself is left for uptest.

RESOURCE_NAME=${RESOURCE_NAME:-${TEST_NAME:-}}
RESOURCE_NAMESPACE=${RESOURCE_NAMESPACE:-}
RESOURCE_KIND=${RESOURCE_KIND:-requests.http.m.crossplane.io}
LOCK_PATH=${LOCK_PATH:?set LOCK_PATH to the /v1/locks/<id> path this example owns}
MAX_RETRY_GAP=${MAX_RETRY_GAP:-10}
# Must outlast one --poll interval (1m) so an unfixed provider's late retry is
# measured as a gap rather than reported as a timeout.
UPDATE_TIMEOUT=${UPDATE_TIMEOUT:-180}
DELETE_TIMEOUT=${DELETE_TIMEOUT:-120}
EVENT_TIMEOUT=${EVENT_TIMEOUT:-30}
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

# --- REMOVE: the server refuses the first DELETE of each lock. ---
# A reported deletion and a failed one are both requeued with backoff, so the
# difference is not timing but what the resource says: a refused DELETE must
# surface as a CannotDeleteExternalResource warning naming the HTTP status.
#
# The REMOVE stage deletes a copy of the example, made here with its own name
# and lock, never the example itself. uptest's import step runs after this hook
# and pauses every example; pausing a deleted one retries forever on Linux,
# where its retry loop's bash-only ((attempt++)) fails under dash. And the
# assertion cannot move to a pre-delete hook: uptest ignores its exit status.
REMOVE_NAME="${RESOURCE_NAME}-remove"
REMOVE_LOCK_PATH="${LOCK_PATH}-remove"
kubectl get "$RESOURCE_KIND" "$RESOURCE_NAME" $RR_NS_ARG -o json \
  | jq --arg name "$REMOVE_NAME" --arg from "$LOCK_PATH" --arg to "$REMOVE_LOCK_PATH" '
      {apiVersion, kind,
       metadata: ({name: $name} + (if .metadata.namespace then {namespace: .metadata.namespace} else {} end)),
       spec: (.spec | .forProvider.payload.baseUrl |= (split($from) | join($to)))}' \
  > "${TMPDIR:-/tmp}/${REMOVE_NAME}.json"
if ! jq -e --arg to "$REMOVE_LOCK_PATH" '.spec.forProvider.payload.baseUrl | endswith($to)' \
    "${TMPDIR:-/tmp}/${REMOVE_NAME}.json" >/dev/null; then
  echo "FAIL [REMOVE]: could not point the copy at ${REMOVE_LOCK_PATH}"
  exit 17
fi
echo "Creating $RESOURCE_KIND/$REMOVE_NAME against ${REMOVE_LOCK_PATH}"
kubectl apply -f "${TMPDIR:-/tmp}/${REMOVE_NAME}.json" >/dev/null
if ! kubectl wait --for=condition=Synced=True "$RESOURCE_KIND/$REMOVE_NAME" $RR_NS_ARG --timeout="${DELETE_TIMEOUT}s" >/dev/null 2>&1 \
  || ! kubectl wait --for=condition=Ready=True "$RESOURCE_KIND/$REMOVE_NAME" $RR_NS_ARG --timeout="${DELETE_TIMEOUT}s" >/dev/null 2>&1; then
  echo "FAIL [REMOVE]: copy $REMOVE_NAME did not become Ready and Synced within ${DELETE_TIMEOUT}s"
  kubectl describe "$RESOURCE_KIND" "$REMOVE_NAME" $RR_NS_ARG 2>/dev/null || true
  exit 18
fi

RESOURCE_UID=$(kubectl get "$RESOURCE_KIND" "$REMOVE_NAME" $RR_NS_ARG -o jsonpath='{.metadata.uid}')
echo "Deleting $RESOURCE_KIND/$REMOVE_NAME (uid $RESOURCE_UID)"
kubectl delete "$RESOURCE_KIND" "$REMOVE_NAME" $RR_NS_ARG --wait=false >/dev/null
if ! kubectl wait --for=delete "$RESOURCE_KIND/$REMOVE_NAME" $RR_NS_ARG --timeout="${DELETE_TIMEOUT}s" >/dev/null 2>&1; then
  echo "FAIL [REMOVE]: $REMOVE_NAME was not deleted within ${DELETE_TIMEOUT}s"
  kubectl describe "$RESOURCE_KIND" "$REMOVE_NAME" $RR_NS_ARG 2>/dev/null || true
  exit 14
fi
echo "PASS [REMOVE]: resource deleted"

DELETES=$(kubectl logs -n "$LOG_NAMESPACE" "$TEST_SERVER_POD" 2>/dev/null \
  | grep -F "[DELETE] ${REMOVE_LOCK_PATH} " | grep -c "Go-http-client" || true)
if [[ "$DELETES" -lt 2 ]]; then
  echo "FAIL [REMOVE]: expected the refused DELETE and its retry to ${REMOVE_LOCK_PATH}, found ${DELETES} DELETE(s)"
  print_diagnostics
  exit 15
fi
echo "PASS [REMOVE]: ${DELETES} DELETEs sent (refusal, then retry)"

# Events outlive the object; select them by uid so no other object's count.
events_for_uid() {
  kubectl get events -A --field-selector "involvedObject.uid=${RESOURCE_UID}" -o json 2>/dev/null \
    | jq -r '.items[] | "\(.type) \(.reason): \(.message)"'
}
deadline=$(( $(date -u +%s) + EVENT_TIMEOUT ))
until events_for_uid | grep -q "^Warning CannotDeleteExternalResource: .*HTTP status 409"; do
  if [[ "$(date -u +%s)" -ge "$deadline" ]]; then
    echo "FAIL [REMOVE]: no CannotDeleteExternalResource warning naming HTTP status 409: the refused DELETE was reported as a successful deletion"
    echo "Events recorded for uid ${RESOURCE_UID}:"
    events_for_uid | cut -c1-200 || true
    exit 16
  fi
  sleep 2
done
echo "PASS [REMOVE]: refused DELETE reported as: $(events_for_uid | grep -m1 '^Warning CannotDeleteExternalResource' | cut -c1-200)"
echo "verify-lock-denied-retry: success"
