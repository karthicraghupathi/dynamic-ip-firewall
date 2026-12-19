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
LOCK_HOLDER_PID=""
trap '[[ -z $LOCK_HOLDER_PID ]] || kill "$LOCK_HOLDER_PID" 2>/dev/null; rm -rf "$WORK"' EXIT

# Read before any PATH change, so the curl stub can reach the real one.
REAL_CURL=$(command -v curl)
CURL_LOG="$WORK/curl.log"
FAKE_DIR="$WORK/fake"
export REAL_CURL WORK CURL_LOG FAKE_DIR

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

# --- curl stub harness -------------------------------------------------------
mkdir -p "$WORK/ovhbin"
cp "$REPO_ROOT/tests/fake_curl.sh" "$WORK/ovhbin/curl"
chmod +x "$WORK/ovhbin/curl"

# Defaults for the fake world: two resolvers agree, the third is down, the
# firewall is on and has no rules. Also empties the curl log and the pings.
reset_fake() {
  rm -rf "$FAKE_DIR"; mkdir -p "$FAKE_DIR" "$WORK/ovhstate"
  printf '203.0.113.7\n' > "$FAKE_DIR/resolver-1"
  printf '203.0.113.7\n' > "$FAKE_DIR/resolver-2"
  mkdir "$FAKE_DIR/ovh"
  printf '{"enabled":true,"state":"ok"}' > "$FAKE_DIR/ovh/firewall.json"
  : > "$CURL_LOG"; : > "$WORK/pings"
}

# run_stubbed [ENV-ARGS...] -- [SCRIPT-ARGS...]
# ENV-ARGS go to env(1), so every -u comes before any VAR=value.
run_stubbed() {
  local envargs=()
  while [[ $# -gt 0 && $1 != -- ]]; do envargs+=("$1"); shift; done
  shift
  PATH="$WORK/ovhbin:$PATH" STATE_DIRECTORY="$WORK/ovhstate" \
    env ${envargs[@]+"${envargs[@]}"} "$UPDATER" "$@" 2>&1
}

run_ovh_env() {
  run_stubbed -u CLOUDSDK_ACTIVE_CONFIG_NAME -u FIREWALL_RULES \
    PROVIDER=ovh OVH_APPLICATION_KEY=AK-test OVH_APPLICATION_SECRET=AS-test \
    OVH_CONSUMER_KEY=CK-test OVH_IP=198.51.100.10 OVH_SEQUENCES="1 5" \
    HEALTHCHECK_URL=https://hc.test/uuid \
    IP_RESOLVERS="https://resolver-1.test/ https://resolver-2.test/ https://resolver-3.test/" \
    OVH_POLL_INTERVAL=0 OVH_RUN_DEADLINE=30 "$@" --
}

echo "=== provider and notify ==="

out=$(run_updater env PROVIDER=bogus FIREWALL_RULES=r); is "unknown PROVIDER exits 1" "$?" "1"; has "names PROVIDER" "$out" "PROVIDER"

# bad_ovh VAR=value: the run exits 1, names the variable, and makes no OVH call.
bad_ovh() {
  local name=${1%%=*} label
  label=$(printf '%q' "$1")
  reset_fake
  out=$(run_ovh_env "$1"); is "$label exits 1" "$?" "1"
  has "$label names $name" "$out" "$name"
  hasnt "$label makes no OVH call" "$(cat "$CURL_LOG")" "ovhcloud"
}
bad_ovh OVH_IP=198.51.100.256
bad_ovh OVH_IP=
bad_ovh OVH_SEQUENCES="5 5"
bad_ovh OVH_SEQUENCES="1"
bad_ovh OVH_SEQUENCES="1 5 9"
bad_ovh OVH_SEQUENCES="1 19"
bad_ovh OVH_SEQUENCES="01 5"
bad_ovh OVH_SEQUENCES="1 x"
bad_ovh OVH_SEQUENCES=$'1 5\n9'
bad_ovh OVH_ADOPT_OPEN=yes
bad_ovh OVH_APPLICATION_KEY=
bad_ovh OVH_APPLICATION_SECRET=
bad_ovh OVH_CONSUMER_KEY=
bad_ovh OVH_CONSUMER_KEY=$'CK\nX: y'
bad_ovh HEALTHCHECK_URL=
bad_ovh HEALTHCHECK_URL=http://hc.test/u
bad_ovh HEALTHCHECK_URL='https://hc.test/u"x'
bad_ovh 'HEALTHCHECK_URL=https://hc.test/u\x'
bad_ovh 'HEALTHCHECK_URL=https://hc.test/u x'
bad_ovh OVH_RUN_DEADLINE=0x10
bad_ovh OVH_RUN_DEADLINE=271
bad_ovh OVH_RUN_DEADLINE=99999999999999999999
bad_ovh OVH_POLL_INTERVAL='a[0]'
bad_ovh OVH_POLL_INTERVAL=99999999999999999999

reset_fake
out=$(run_ovh_env OVH_SEQUENCES=" 1  5 "); is "extra spaces accepted" "$?" "0"; has "read as 1" "$(cat "$FAKE_DIR/ovh_calls")" "GET rule/1"; has "read as 5" "$(cat "$FAKE_DIR/ovh_calls")" "GET rule/5"
out=$(run_ovh_env OVH_SEQUENCES="0 18");   is "0 and 18 accepted" "$?" "0"
out=$(run_ovh_env OVH_ADOPT_OPEN=);        is "empty OVH_ADOPT_OPEN is unset" "$?" "0"
out=$(run_ovh_env OVH_ADOPT_OPEN=verify);  is "verify accepted" "$?" "0"
out=$(run_ovh_env OVH_ADOPT_OPEN=1);       is "1 accepted" "$?" "0"
out=$(run_ovh_env OVH_RUN_DEADLINE=270);   is "deadline 270 accepted" "$?" "0"
out=$(run_ovh_env);                        is "OVH runs without the GCP variables" "$?" "0"

# --notify: reads only HEALTHCHECK_URL and SERVICE_RESULT, always exits 0.
reset_fake
run_stubbed SERVICE_RESULT=exit-code HEALTHCHECK_URL=https://hc.test/uuid PROVIDER=bogus -- --notify >/dev/null; is "notify ignores a broken env" "$?" "0"
is "failure pings /fail" "$(cat "$WORK/pings")" "https://hc.test/uuid/fail"
reset_fake
run_stubbed SERVICE_RESULT=success HEALTHCHECK_URL=https://hc.test/uuid -- --notify >/dev/null; is "success pings" "$(cat "$WORK/pings")" "https://hc.test/uuid"
reset_fake
run_stubbed SERVICE_RESULT=timeout HEALTHCHECK_URL='https://hc.test/uuid/?rid=x' -- --notify >/dev/null; is "slash and query" "$(cat "$WORK/pings")" "https://hc.test/uuid/fail?rid=x"
reset_fake
run_stubbed -u HEALTHCHECK_URL -u SERVICE_RESULT -- --notify >/dev/null; is "unset vars exit 0" "$?" "0"
is "unset URL calls nothing" "$(wc -l < "$CURL_LOG" | tr -d ' ')" "0"; is "unset URL pings nothing" "$(wc -l < "$WORK/pings" | tr -d ' ')" "0"
reset_fake
run_stubbed SERVICE_RESULT=success HEALTHCHECK_URL='https://hc.test/u"x' -- --notify >/dev/null; is "quote in URL exits 0" "$?" "0"
is "quote in URL pings nothing" "$(wc -l < "$WORK/pings" | tr -d ' ')" "0"
reset_fake
run_stubbed HC_FAIL=1 SERVICE_RESULT=success HEALTHCHECK_URL=https://hc.test/uuid -- --notify >/dev/null; is "failing curl still exits 0" "$?" "0"
hasnt "ping URL never in argv" "$(grep -v '^STDIN:' "$CURL_LOG")" "hc.test/uuid"
has "ping uses https only" "$(grep -v '^STDIN:' "$CURL_LOG")" " --proto =https "

echo "=== OVH resolver quorum ==="

# Both resolvers answer the value under test.
quorum_case() {
  reset_fake
  printf '%s\n' "$2" > "$FAKE_DIR/resolver-1"; printf '%s\n' "$2" > "$FAKE_DIR/resolver-2"
  out=$(run_ovh_env); local rc=$?
  if [[ $1 == public ]]; then has "$2 is public" "$out" "public IP is $2"
  else is "$2 is private" "$rc" "1"; has "$2 is rejected" "$out" "no two resolvers agree"; fi
}
for ip in 100.63.255.255 100.128.0.0 172.15.255.255 172.32.0.0 223.255.255.255 203.0.113.7 198.51.100.22; do quorum_case public "$ip"; done
for ip in 0.1.2.3 10.1.2.3 100.64.0.0 100.127.255.255 127.0.0.1 169.254.1.1 172.16.0.1 172.31.255.255 192.168.1.1 224.0.0.1 255.255.255.255; do quorum_case private "$ip"; done

reset_fake; : > "$CURL_LOG"
out=$(run_ovh_env); is "two agreeing resolvers exit 0" "$?" "0"; has "agreed IP logged" "$out" "public IP is 203.0.113.7"
hasnt "resolver 3 is not asked" "$(cat "$CURL_LOG")" "resolver-3"
has "OVH resolver calls carry -4" "$(grep resolver-1 "$CURL_LOG")" " -4 "
has "OVH resolver calls carry https only" "$(grep resolver-1 "$CURL_LOG")" " --proto =https "

reset_fake; printf '198.51.100.22\n' > "$FAKE_DIR/resolver-1"; printf '203.0.113.7\n' > "$FAKE_DIR/resolver-3"
out=$(run_ovh_env); is "third resolver breaks a tie" "$?" "0"; has "tie IP" "$out" "public IP is 203.0.113.7"

reset_fake; printf '198.51.100.22\n' > "$FAKE_DIR/resolver-2"
out=$(run_ovh_env); is "disagreement exits 1" "$?" "1"; has "disagreement logged" "$out" "no two resolvers agree"

reset_fake; printf '2001:db8::1\n' > "$FAKE_DIR/resolver-1"; printf '203.0.113.7\n' > "$FAKE_DIR/resolver-3"
out=$(run_ovh_env); is "IPv6 answer is skipped" "$?" "0"; has "IPv6 skipped IP" "$out" "public IP is 203.0.113.7"

reset_fake; printf '203.0.113.7\r\n' > "$FAKE_DIR/resolver-1"
out=$(run_ovh_env); is "CRLF answer accepted" "$?" "0"; has "CRLF IP" "$out" "public IP is 203.0.113.7"

reset_fake
out=$(run_ovh_env IP_RESOLVERS="https://resolver-1.test/ https://resolver-1.test/"); is "one URL counts once" "$?" "1"; has "one URL logged" "$out" "no two resolvers agree"

reset_fake; rm -f "$FAKE_DIR"/resolver-*
out=$(run_ovh_env); is "no resolver answers exits 1" "$?" "1"; has "no answer logged" "$out" "no two resolvers agree"

echo "=== signed OVH calls ==="

B=https://api.us.ovhcloud.com/1.0/ip/198.51.100.10%2F32/firewall/198.51.100.10
# shellcheck disable=SC2016  # literal "$1$" prefix
is "GET signature" "$(OVH_APPLICATION_SECRET=AS-test OVH_CONSUMER_KEY=CK-test "$UPDATER" --ovh-sign GET "$B/rule/5" "" 1766160000)" \
   '$1$464ad8a2942cd7bc3e3e9572c998d4824b724033'
# shellcheck disable=SC2016  # literal "$1$" prefix
is "POST signature" "$(OVH_APPLICATION_SECRET=AS-test OVH_CONSUMER_KEY=CK-test "$UPDATER" --ovh-sign POST "$B/rule" \
   '{"action":"permit","destinationPort":22,"protocol":"tcp","sequence":5,"source":"203.0.113.7/32"}' 1766160000)" \
   '$1$f5ce2c155f6b07f0151c06d2e09f45c296dd3268'
reset_fake; out=$(run_ovh_env); is "signed GET accepted by the fake" "$?" "0"; has "read firewall" "$(cat "$FAKE_DIR/ovh_calls")" "GET firewall"
ARGV=$(grep -v '^STDIN:' "$CURL_LOG")
hasnt "application key off argv" "$ARGV" "AK-test"; hasnt "consumer key off argv" "$ARGV" "CK-test"
hasnt "secret never sent" "$(cat "$CURL_LOG")" "AS-test"; hasnt "keys never logged" "$out" "CK-test"
has "OVH call flags" "$(grep ovhcloud "$CURL_LOG" | grep -v auth/time | head -1)" " --proto =https --max-redirs 0 "
hasnt "OVH calls never follow" "$ARGV" " -L "
reset_fake; out=$(run_ovh_env FAKE_SKEW=100); is "server clock offset applied" "$?" "0"
reset_fake; out=$(run_ovh_env FAKE_AUTH_TIME=fail); is "/auth/time failure exits 1" "$?" "1"; has "/auth/time failure logged" "$out" "/auth/time"

reset_fake
out=$(PATH="$WORK/ovhbin:$PATH" CURL_LOG="$CURL_LOG" run_updater env FIREWALL_RULES=rule-a); is "GCP run with stub curl" "$?" "0"
has "GCP resolver call carries -4" "$(cat "$CURL_LOG")" " -4 "

echo "=== OVH run ==="

# seed_rule SEQ SOURCE [STATE] [JQ-FILTER]: a rule of the shape this tool owns,
# then the filter applied to it.
seed_rule() {
  jq -cn --argjson seq "$1" --arg src "$2" --arg st "${3:-ok}" \
    '{sequence:$seq,action:"permit",protocol:"tcp",source:$src,destinationPort:"eq 22",sourcePort:null,tcpOption:null,fragments:false,state:$st}' |
    jq -c "${4:-.}" > "$FAKE_DIR/ovh/rule-$1.json"
}
ovh_calls() { cat "$FAKE_DIR/ovh_calls" 2>/dev/null; }
writes()    { ovh_calls | grep -E '^(POST|DELETE) '; }
rule_is()   { jq -r '"\(.state) \(.source)"' "$FAKE_DIR/ovh/rule-$1.json" 2>/dev/null; }

# refuses LABEL REASON [VAR=value...]: the run exits 1, logs REASON and writes nothing.
refuses() {
  local label=$1 reason=$2; shift 2
  out=$(run_ovh_env "$@"); is "$label exits 1" "$?" "1"
  has "$label logs why" "$out" "$reason"
  is "$label writes nothing" "$(writes)" ""
}

reset_fake
out=$(run_ovh_env); is "fresh run exits 0" "$?" "0"
has "fresh run creates in 1" "$(ovh_calls)" "POST rule seq=1"
is "fresh run: rule 1 is the live permit" "$(rule_is 1)" "ok 203.0.113.7/32"

: > "$FAKE_DIR/ovh_calls"
out=$(run_ovh_env); is "unchanged exits 0" "$?" "0"
is "unchanged writes nothing" "$(writes)" ""; has "unchanged logged" "$out" "unchanged, nothing to do"

rm "$FAKE_DIR/ovh/rule-1.json"; : > "$FAKE_DIR/ovh_calls"
out=$(run_ovh_env); is "rule removed by hand exits 0" "$?" "0"
has "rule removed by hand is re-created in 1" "$(ovh_calls)" "POST rule seq=1"

reset_fake; seed_rule 1 198.51.100.22/32
out=$(run_ovh_env); is "IP change exits 0" "$?" "0"
is "IP change creates in 5 before deleting 1" "$(writes)" $'POST rule seq=5\nDELETE rule/1'
is "IP change: rule 1 gone" "$(rule_is 1)" ""
is "IP change: rule 5 is the live permit" "$(rule_is 5)" "ok 203.0.113.7/32"

reset_fake; seed_rule 1 203.0.113.7
out=$(run_ovh_env); is "source without /32 is current" "$?" "0"; is "source without /32 writes nothing" "$(writes)" ""

reset_fake
out=$(run_ovh_env FAKE_CREATE_POLLS=3); is "slow create exits 0" "$?" "0"
reset_fake
out=$(run_ovh_env FAKE_POST_404_POLLS=2); is "404 after POST is polled" "$?" "0"
is "404 after POST: rule 1 is the live permit" "$(rule_is 1)" "ok 203.0.113.7/32"

reset_fake; printf '{"enabled":false,"state":"ok"}' > "$FAKE_DIR/ovh/firewall.json"
refuses "disabled firewall" "firewall is not enabled with state ok"
reset_fake; printf '{"enabled":true,"state":"pendingApply"}' > "$FAKE_DIR/ovh/firewall.json"
refuses "firewall pendingApply" "firewall is not enabled with state ok"
reset_fake; printf '<html>canary-body</html>' > "$FAKE_DIR/ovh/firewall.json"
refuses "firewall body not JSON" "firewall answer is not JSON"
reset_fake
refuses "wrong OVH_IP" "firewall read answered HTTP 404" OVH_IP=198.51.100.11

for err in 500 401 403 429; do
  reset_fake; seed_rule 1 198.51.100.22/32
  refuses "GET rule/1 $err" "GET rule/1 answered HTTP $err" FAKE_ERR="GET rule/1 $err"
  [[ $err == 500 ]] && hasnt "keys never logged" "$out" "CK-test"
done
reset_fake; seed_rule 1 198.51.100.22/32
refuses "GET rule/1 html" "rule 1 answer is not JSON" FAKE_ERR="GET rule/1 200:html"
hasnt "rule body never logged" "$out" "canary-body"
reset_fake; seed_rule 1 198.51.100.22/32
refuses "GET rule/1 curl failure" "rule/1 failed (curl exit 7)" FAKE_ERR="GET rule/1 000:curl7"

reset_fake; seed_rule 1 198.51.100.22/32
out=$(run_ovh_env FAKE_ERR="POST rule 409"); is "refused POST exits 1" "$?" "1"
has "refused POST logged" "$out" "POST rule answered HTTP 409"
is "refused POST: old rule untouched" "$(rule_is 1)" "ok 198.51.100.22/32"
hasnt "refused POST deletes nothing" "$(writes)" "DELETE"

reset_fake; seed_rule 1 198.51.100.22/32
out=$(run_ovh_env FAKE_ERR="DELETE rule/1 404"); is "DELETE answering 404 counts as done" "$?" "0"
has "DELETE answering 404 was sent" "$(writes)" "DELETE rule/1"

# A failed write stops the run: the log names the reason and nothing is written after it.
for code in 500 400; do
  reset_fake; seed_rule 1 198.51.100.22/32
  out=$(run_ovh_env FAKE_ERR="DELETE rule/1 $code"); is "DELETE answering $code exits 1" "$?" "1"
  has "DELETE answering $code logged" "$out" "DELETE rule/1 answered HTTP $code"
  is "DELETE answering $code is the last write" "$(writes)" $'POST rule seq=5\nDELETE rule/1'
done
reset_fake
out=$(run_ovh_env FAKE_ERR="POST rule 500"); is "POST answering 500 exits 1" "$?" "1"
has "POST answering 500 logged" "$out" "POST rule answered HTTP 500"
is "POST answering 500 is the only write" "$(writes)" "POST rule seq=1"
reset_fake
out=$(run_ovh_env FAKE_ERR="POST rule 000:curl7"); is "POST failing in curl exits 1" "$?" "1"
has "POST failing in curl logged" "$out" "failed (curl exit 7)"
is "POST failing in curl is the only write" "$(writes)" "POST rule seq=1"

reset_fake
out=$(run_ovh_env OVH_API_BASE=https://api.us.ovhcloud.com/1.0/); is "OVH_API_BASE with a trailing slash exits 0" "$?" "0"
has "OVH_API_BASE with a trailing slash still creates" "$(ovh_calls)" "POST rule seq=1"

reset_fake; seed_rule 1 198.51.100.22/32
out=$(run_ovh_env FAKE_WRITE_CODE=204); is "POST and DELETE answering 204 exit 0" "$?" "0"
is "answering 204: creates in 5, then deletes 1" "$(writes)" $'POST rule seq=5\nDELETE rule/1'
is "answering 204: rule 1 gone" "$(rule_is 1)" ""

for filter in '.destinationPort="eq 80"' '.tcpOption="established"' '.sourcePort="eq 1024"' '.action="deny"' \
    '.protocol="udp"' '.fragments=true' '.source="198.51.100.0/24"' '.source="any"'; do
  reset_fake; seed_rule 1 203.0.113.7/32 ok "$filter"
  refuses "foreign in 1 ($filter)" "sequence 1 holds a rule this tool does not own"
done

reset_fake; seed_rule 1 198.51.100.22/32 error
refuses "unknown rule state" "rule 1 has an unknown state"

reset_fake; seed_rule 1 203.0.113.7/32; seed_rule 5 203.0.113.7/32 ok '.destinationPort="eq 80"'
refuses "current in 1, foreign in 5" "sequence 5 holds a rule this tool does not own"
reset_fake; seed_rule 5 203.0.113.7/32; seed_rule 1 203.0.113.7/32 ok '.destinationPort="eq 80"'
refuses "current in 5, foreign in 1" "sequence 1 holds a rule this tool does not own"

echo "=== OVH interrupted runs, handover and lock ==="

reset_fake; seed_rule 1 198.51.100.22/32; printf 'garbage' >> "$FAKE_DIR/ovh/rule-1.json"
refuses "rule body with trailing garbage" "rule 1 answer is not JSON"

reset_fake; seed_rule 1 203.0.113.7/32; seed_rule 5 198.51.100.22/32
out=$(run_ovh_env); is "current in 1, stale in 5 exits 0" "$?" "0"
is "current in 1, stale in 5 deletes only 5" "$(writes)" "DELETE rule/5"

reset_fake; seed_rule 5 203.0.113.7/32 creationPending; seed_rule 1 198.51.100.22/32
out=$(run_ovh_env); is "pending current in 5 exits 0" "$?" "0"
is "pending current in 5: deletes 1 only" "$(writes)" "DELETE rule/1"
is "pending current in 5 is polled to ok" "$(rule_is 5)" "ok 203.0.113.7/32"

reset_fake; seed_rule 1 198.51.100.22/32; seed_rule 5 198.51.100.23/32
out=$(run_ovh_env); is "both stale exits 0" "$?" "0"
is "both stale: replaces 1, then deletes 5" "$(writes)" $'DELETE rule/1\nPOST rule seq=1\nDELETE rule/5'
is "both stale: rule 1 is the live permit" "$(rule_is 1)" "ok 203.0.113.7/32"

reset_fake; seed_rule 1 198.51.100.22/32 creationPending
out=$(run_ovh_env FAKE_CREATE_POLLS=3); is "pending stale in 1 exits 0" "$?" "0"
is "pending stale in 1: creates in 5, then deletes 1" "$(writes)" $'POST rule seq=5\nDELETE rule/1'
has "pending stale in 1 is read again before its delete" "$(ovh_calls | grep -E '^POST|rule/1')" $'POST rule seq=5\nGET rule/1'
hasnt "pending stale in 1: no delete refused" "$(ovh_calls)" "400"

reset_fake; seed_rule 5 198.51.100.22/32
out=$(run_ovh_env FAKE_MUTATE='1 1 .destinationPort="eq 80"'); is "foreign rule in the target during the wait exits 1" "$?" "1"
has "foreign rule in the target is logged" "$out" "rule 1 is foreign while waiting for our permit"
is "foreign rule in the target: only the POST" "$(writes)" "POST rule seq=1"
is "foreign rule in the target: rule 5 kept" "$(rule_is 5)" "ok 198.51.100.22/32"

reset_fake; seed_rule 1 198.51.100.22/32 creationPending
out=$(run_ovh_env FAKE_MUTATE='1 2 gone'); is "pending stale gone before its delete exits 0" "$?" "0"
is "pending stale gone before its delete: no DELETE" "$(writes)" "POST rule seq=5"
has "pending stale gone before its delete is logged" "$out" "rule 1 went before its delete"

reset_fake; seed_rule 1 198.51.100.22/32 creationPending
out=$(run_ovh_env FAKE_MUTATE='1 2 .destinationPort="eq 80"'); is "pending stale turned foreign exits 1" "$?" "1"
has "pending stale turned foreign is logged" "$out" "rule 1 is foreign before its delete"
is "pending stale turned foreign: no DELETE" "$(writes)" "POST rule seq=5"

reset_fake; seed_rule 1 198.51.100.22/32 removalPending; seed_rule 5 198.51.100.23/32
out=$(run_ovh_env FAKE_DELETE_POLLS=3); is "removing in 1, stale in 5 exits 0" "$?" "0"
is "removing in 1: waits, creates in 1, deletes 5" "$(writes)" $'POST rule seq=1\nDELETE rule/5'
is "removing in 1 was polled until gone" "$(ovh_calls | sed -n '1,/^POST/p' | grep -c '^GET rule/1$')" "4"

reset_fake; seed_rule 1 198.51.100.22/32 removalPending
out=$(run_ovh_env); is "removing in 1, absent 5 exits 0" "$?" "0"
is "removing in 1, absent 5: creates in 5" "$(writes)" "POST rule seq=5"
is "removing in 1, absent 5: no wait on 1" "$(ovh_calls | grep -c '^GET rule/1$')" "1"

reset_fake; seed_rule 1 203.0.113.7/32; seed_rule 5 203.0.113.7/32
out=$(run_ovh_env); is "two current exits 0" "$?" "0"
is "two current: deletes 5" "$(writes)" "DELETE rule/5"
is "two current: keeps 1" "$(rule_is 1)" "ok 203.0.113.7/32"

HANDOVER="handover pending: permit for 203.0.113.7/32 is live, open rule kept"
reset_fake; seed_rule 1 any
out=$(run_ovh_env OVH_ADOPT_OPEN=verify); is "open with verify exits 0" "$?" "0"
is "open with verify: creates in 5" "$(writes)" "POST rule seq=5"
is "open with verify: keeps 1" "$(rule_is 1)" "ok any"
has "open with verify logs the handover" "$out" "$HANDOVER"
: > "$FAKE_DIR/ovh_calls"
out=$(run_ovh_env OVH_ADOPT_OPEN=verify); is "open with verify again exits 0" "$?" "0"
is "open with verify again writes nothing" "$(writes)" ""
has "open with verify again logs the handover" "$out" "$HANDOVER"

reset_fake; seed_rule 1 any; seed_rule 5 203.0.113.7/32
out=$(run_ovh_env OVH_ADOPT_OPEN=1); is "open with 1, permit in 5 exits 0" "$?" "0"
is "open with 1, permit in 5: deletes 1" "$(writes)" "DELETE rule/1"

reset_fake; seed_rule 1 any
out=$(run_ovh_env OVH_ADOPT_OPEN=1); is "open with 1, absent 5 exits 0" "$?" "0"
is "open with 1, absent 5: creates in 5, then deletes 1" "$(writes)" $'POST rule seq=5\nDELETE rule/1'
is "open with 1, absent 5: rule 5 is the live permit" "$(rule_is 5)" "ok 203.0.113.7/32"

for adopt in verify 1; do
  reset_fake; seed_rule 1 any; seed_rule 5 any
  refuses "both open with $adopt" "no free or stale sequence" OVH_ADOPT_OPEN=$adopt
done

reset_fake; seed_rule 1 any; seed_rule 5 198.51.100.22/32
out=$(run_ovh_env OVH_ADOPT_OPEN=verify); is "open in 1, stale in 5 exits 0" "$?" "0"
is "open in 1, stale in 5: replaces 5" "$(writes)" $'DELETE rule/5\nPOST rule seq=5'
is "open in 1, stale in 5: keeps 1" "$(rule_is 1)" "ok any"

reset_fake; seed_rule 1 any; seed_rule 5 198.51.100.22/32 removalPending
out=$(run_ovh_env OVH_ADOPT_OPEN=1); is "open in 1, removing 5 exits 0" "$?" "0"
is "open in 1, removing 5: creates in 5, then deletes 1" "$(writes)" $'POST rule seq=5\nDELETE rule/1'

reset_fake
out=$(run_ovh_env OVH_SEQUENCES="5 1"); is "order 5 1 exits 0" "$?" "0"
is "order 5 1: first POST is in 5" "$(writes | head -1)" "POST rule seq=5"

# hold_lock N: a second process holds the OVH lock for N seconds.
hold_lock() {
  local lock=$WORK/ovhstate/ovh-198.51.100.10.lock
  rm -f "$WORK/ready"
  ( exec 9>"$lock"; flock 9; : > "$WORK/ready"; exec sleep "$1" ) &
  LOCK_HOLDER_PID=$!
  for _ in $(seq 50); do [[ -e $WORK/ready ]] && break; sleep 0.1; done
  [[ -e $WORK/ready ]] || bad "lock holder $LOCK_HOLDER_PID took the lock" "$WORK/ready exists" "never appeared"
}

reset_fake; hold_lock 5
out=$(run_ovh_env OVH_RUN_DEADLINE=2); is "held lock past the deadline exits 1" "$?" "1"
has "held lock is named" "$out" "ovh-198.51.100.10.lock"
is "held lock: no resolver or OVH call" "$(cat "$CURL_LOG")" ""
kill "$LOCK_HOLDER_PID" 2>/dev/null; wait "$LOCK_HOLDER_PID" 2>/dev/null

reset_fake; hold_lock 3
t0=$SECONDS
out=$(run_ovh_env OVH_RUN_DEADLINE=10); is "held lock is waited for" "$?" "0"
elapsed=$((SECONDS - t0))
if (( elapsed >= 2 )); then ok "lock wait took at least 2 s"; else bad "lock wait took at least 2 s" ">= 2" "$elapsed"; fi
wait "$LOCK_HOLDER_PID" 2>/dev/null

reset_fake; seed_rule 1 198.51.100.22/32
t0=$SECONDS
out=$(run_ovh_env FAKE_CREATE_POLLS=never OVH_POLL_INTERVAL=10 OVH_RUN_DEADLINE=2); is "deadline exits 1" "$?" "1"
elapsed=$((SECONDS - t0))
if (( elapsed <= 5 )); then ok "deadline stops within 5 s"; else bad "deadline stops within 5 s" "<= 5" "$elapsed"; fi
has "deadline logged" "$out" "deadline passed"
hasnt "deadline deletes nothing" "$(writes)" "DELETE"
is "deadline: rule 1 still present" "$(rule_is 1)" "ok 198.51.100.22/32"

# The lock is waited for, then a slow resolver alone uses up the whole deadline.
reset_fake; seed_rule 1 198.51.100.22/32; hold_lock 1
out=$(run_ovh_env OVH_RUN_DEADLINE=2 FAKE_SLEEP="resolver-1.test/ 2"); is "no time left after the lock exits 1" "$?" "1"
has "no time left after the lock is logged" "$out" "deadline passed before resolver"
hasnt "deadline in a resolver adds no second error" "$out" "no two resolvers agree"
hasnt "deadline: no curl runs without a limit" "$(cat "$CURL_LOG")" "--max-time 0"
hasnt "no time left after the lock: later resolvers not asked" "$(cat "$CURL_LOG")" "resolver-2.test"
hasnt "no time left after the lock: no OVH call" "$(cat "$CURL_LOG")" "ovhcloud"
is "no time left after the lock writes nothing" "$(writes)" ""
wait "$LOCK_HOLDER_PID" 2>/dev/null

reset_fake; seed_rule 1 198.51.100.22/32
out=$(run_ovh_env OVH_RUN_DEADLINE=2 FAKE_SLEEP="firewall/198.51.100.10 2"); is "no time left before POST exits 1" "$?" "1"
has "no time left before POST is logged" "$out" "deadline passed before POST"
is "no time left before POST writes nothing" "$(writes)" ""

reset_fake; out=$(run_ovh_env OVH_RUN_DEADLINE=3)
if grep resolver-1 "$CURL_LOG" | grep -Eq -- ' --connect-timeout [1-3] .*--max-time [1-3] '; then ok "resolver timeouts capped by the time left"
else bad "resolver timeouts capped by the time left" "both at most 3" "$(grep resolver-1 "$CURL_LOG")"; fi

reset_fake; out=$(run_ovh_env)
has "OVH call timeouts with time to spare" "$(grep auth/time "$CURL_LOG")" " --connect-timeout 10 --max-time 20 "
reset_fake; out=$(run_ovh_env OVH_RUN_DEADLINE=3)
if grep auth/time "$CURL_LOG" | grep -Eq -- ' --connect-timeout [1-3] --max-time [1-3] '; then ok "OVH call timeouts capped by the time left"
else bad "OVH call timeouts capped by the time left" "both at most 3" "$(grep auth/time "$CURL_LOG")"; fi

reset_fake
out=$(run_ovh_env STATE_DIRECTORY="$WORK/missing"); is "unopenable lock exits 1" "$?" "1"
has "unopenable lock is logged" "$out" "cannot open the lock"

echo "=== repo hygiene ==="

if grep -qxF 'ovh-*.lock' "$REPO_ROOT/.gitignore"; then ok ".gitignore covers the OVH lock"
else bad ".gitignore covers the OVH lock" "a line ovh-*.lock" "none"; fi
hasnt "setup_env.sh holds no OVH variable" "$(cat "$REPO_ROOT/setup_env.sh")" "OVH_"

echo
printf '%d passed, %d failed\n' "$pass" "$fail"
[[ $fail -eq 0 ]]
