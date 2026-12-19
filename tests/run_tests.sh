#!/usr/bin/env bash
#
# Test suite for updater.sh.
#
# updater.sh shells out to gcloud, so a stub gcloud placed earlier on PATH gives
# full end-to-end coverage with no GCP API calls and no mocking framework. The
# resolver is driven the same way: IP_RESOLVERS accepts file:// URLs, so the
# public-IP lookup is fixture-driven.
#
# Usage: tests/run_tests.sh    (from anywhere; exits non-zero if any test fails)

set -uo pipefail

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
UPDATER="${REPO_ROOT}/updater.sh"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

pass=0
fail=0

ok()   { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
bad()  { printf '  FAIL %s\n     expected: %s\n     actual:   %s\n' "$1" "$2" "$3"; fail=$((fail + 1)); }
is()    { if [[ $2 == "$3" ]];    then ok "$1"; else bad "$1" "$3" "$2"; fi; }
has()   { if [[ $2 == *"$3"* ]]; then ok "$1"; else bad "$1" "contains: $3" "$2"; fi; }
hasnt() { if [[ $2 != *"$3"* ]]; then ok "$1"; else bad "$1" "must not contain: $3" "$2"; fi; }

# --- stub gcloud -----------------------------------------------------------
# Answers `describe` with a direction derived from the rule name, so a test can
# ask for an egress rule by naming it. Every other call is appended to $CALLS.
mkdir -p "$WORK/bin"
cat > "$WORK/bin/gcloud" <<'STUB'
#!/usr/bin/env bash
if [[ ${3:-} == describe ]]; then
  [[ ${DESCRIBE_EXIT:-0} -ne 0 ]] && exit "${DESCRIBE_EXIT}"
  case ${4:-} in
    *egress*) printf 'EGRESS\n' ;;
    *) printf 'INGRESS\n' ;;
  esac
  exit 0
fi
printf 'gcloud %s\n' "$*" >> "$CALLS"
exit "${GCLOUD_EXIT:-0}"
STUB
chmod +x "$WORK/bin/gcloud"

# --- resolver fixtures -----------------------------------------------------
mkdir -p "$WORK/web"
printf '203.0.113.7\n'            > "$WORK/web/good"
printf '198.51.100.22\n'          > "$WORK/web/other"
printf '<html>rate limited</html>' > "$WORK/web/junk"

# Run updater.sh in a clean state directory. Extra env comes from the caller.
run_updater() {
  rm -rf "$WORK/state"; mkdir -p "$WORK/state"
  : > "$WORK/calls"
  PATH="$WORK/bin:$PATH" \
  CALLS="$WORK/calls" \
  CLOUDSDK_ACTIVE_CONFIG_NAME=testcfg \
  STATE_DIRECTORY="$WORK/state" \
  IP_RESOLVERS="file://$WORK/web/good" \
  "$@" "$UPDATER" 2>&1
}

calls()      { cat "$WORK/calls"; }
cache()      { cat "$WORK/state/publicip-testcfg.txt" 2>/dev/null; }
cache_count(){ find "$WORK/state" -type f 2>/dev/null | wc -l | tr -d ' '; }

echo "=== direction-aware rule updates ==="

out=$(run_updater env FIREWALL_RULES="allow-ssh")
is  "ingress rule succeeds" "$?" "0"
has "ingress rule uses --source-ranges" "$(calls)" "--source-ranges=203.0.113.7/32"

out=$(run_updater env FIREWALL_RULES="allow-agi-egress")
is  "egress rule succeeds" "$?" "0"
has "egress rule uses --destination-ranges" "$(calls)" "--destination-ranges=203.0.113.7/32"
hasnt "egress rule does not use --source-ranges" "$(calls)" "--source-ranges"

out=$(run_updater env FIREWALL_RULES="allow-ssh allow-agi-egress")
is "mixed set succeeds" "$?" "0"
has "mixed: ingress flag present" "$(calls)" "--source-ranges=203.0.113.7/32"
has "mixed: egress flag present" "$(calls)" "--destination-ranges=203.0.113.7/32"
is  "mixed: cache written" "$(cache)" "203.0.113.7"

out=$(run_updater env FIREWALL_RULES="allow-ssh" DESCRIBE_EXIT=1)
is "undeterminable direction fails the run" "$?" "1"
is "undeterminable direction writes no cache" "$(cache_count)" "0"

echo "=== existing behavior must not regress ==="

out=$(run_updater env FIREWALL_RULES="rule-a rule-b")
is "fresh run exits 0" "$?" "0"
is "fresh run caches the IP" "$(cache)" "203.0.113.7"
is "fresh run updates both rules" "$(calls | grep -c ' update ')" "2"

# Second run against the same state dir must make no calls at all.
: > "$WORK/calls"
out=$(PATH="$WORK/bin:$PATH" CALLS="$WORK/calls" CLOUDSDK_ACTIVE_CONFIG_NAME=testcfg \
  STATE_DIRECTORY="$WORK/state" IP_RESOLVERS="file://$WORK/web/good" \
  FIREWALL_RULES="rule-a rule-b" "$UPDATER" 2>&1)
is "unchanged IP exits 0" "$?" "0"
has "unchanged IP logs it" "$out" "unchanged, nothing to do"
is "unchanged IP makes no gcloud calls" "$(calls | wc -l | tr -d ' ')" "0"

out=$(run_updater env FIREWALL_RULES="rule-a" IP_RESOLVERS="file://$WORK/web/junk file://$WORK/web/good")
is "junk resolver falls through" "$?" "0"
is "fallback still caches" "$(cache)" "203.0.113.7"

out=$(run_updater env FIREWALL_RULES="rule-a" IP_RESOLVERS="file://$WORK/web/junk file://$WORK/nope")
is "all resolvers bad exits 1" "$?" "1"
is "all resolvers bad writes no cache" "$(cache_count)" "0"

out=$(run_updater env FIREWALL_RULES="rule-a" GCLOUD_EXIT=1)
is "failing gcloud exits 1" "$?" "1"
is "failing gcloud writes no cache" "$(cache_count)" "0"

out=$(run_updater env FIREWALL_RULES="rule-a")
has "log lines carry an ISO-8601 timestamp" "$out" "$(date +%Y-%m-%d)T"

echo
printf '%d passed, %d failed\n' "$pass" "$fail"
[[ $fail -eq 0 ]]
