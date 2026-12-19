#!/usr/bin/env bash
#
# dynamic-ip-firewall: update GCP firewall rules to allow this host's current public IP.
#
# PROVIDER selects the mode: gcp (default) or ovh. `--notify` pings
# HEALTHCHECK_URL and exits 0 (used by ExecStopPost=). OVH mode is a scaffold
# here: it validates its environment and logs the parsed sequences.
#
# Required environment (gcp):
#   CLOUDSDK_ACTIVE_CONFIG_NAME  gcloud configuration to use (selects account + project).
#                                Honored by gcloud per-process; no `configurations activate`
#                                call is needed, and none is made, so this never mutates
#                                your global gcloud state.
#   FIREWALL_RULES               space-separated list of firewall rule names.
#
# Optional environment:
#   STATE_DIRECTORY  directory for the last-applied-IP cache. systemd sets this
#                    automatically via StateDirectory=. Defaults to the script's
#                    own directory, matching the previous behavior.
#   IP_RESOLVERS     space-separated URLs that each return a bare IPv4 address.
#
# Handles both directions. Ingress rules get --source-ranges, egress rules get
# --destination-ranges, and the direction is read from the API per rule, so
# FIREWALL_RULES can mix the two freely.
#
# Exits non-zero if the IP cannot be determined, if a rule's direction cannot be
# read, or if any rule fails to update. The cache is written ONLY after every
# rule update succeeds, so a partial or failed run is retried on the next
# invocation rather than being recorded as done.

set -euo pipefail

# All diagnostics go to stderr so that stdout stays clean for value-returning
# functions (resolve_public_ip) and so systemd routes them to the journal.
#
# %Y-%m-%dT%H:%M:%S%z rather than GNU's `date -Is`: the short form is not in
# BSD/macOS date, where it fails and leaves every log line unprefixed.
log() { printf '%s %s\n' "$(date +%Y-%m-%dT%H:%M:%S%z)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

IP_RESOLVERS="${IP_RESOLVERS:-https://api.ipify.org https://ifconfig.me/ip https://icanhazip.com}"

# Reject anything that is not a well-formed dotted-quad. Without this an error
# page or a rate-limit body from a resolver reaches --source-ranges verbatim.
is_ipv4() {
  local ip=$1 octet
  [[ $ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  for octet in ${ip//./ }; do
    # reject leading zeros before any arithmetic; 10# then forces base 10 so
    # that an octet like 08 is a value, not an invalid octal literal
    [[ $octet == 0 || $octet != 0* ]] || return 1
    (( 10#$octet <= 255 )) || return 1
  done
  return 0
}

resolve_public_ip() {
  local url ip
  for url in $IP_RESOLVERS; do
    ip=$(curl -4 -fsS --max-time 10 "$url" 2>/dev/null | tr -d '[:space:]') || {
      log "resolver $url failed; trying next"
      continue
    }
    if is_ipv4 "$ip"; then
      printf '%s' "$ip"
      return 0
    fi
    log "resolver $url returned a non-IPv4 value; trying next"
  done
  return 1
}

# Public means outside the eight ranges that cannot be a home address: 0/8, 10/8,
# 100.64/10, 127/8, 169.254/16, 172.16/12, 192.168/16 and 224/4 up (which holds
# 255.255.255.255). Documentation ranges count as public.
is_public_ipv4() {
  is_ipv4 "$1" || return 1
  local a b
  IFS=. read -r a b _ <<<"$1"
  a=$((10#$a)); b=$((10#$b))
  (( a == 0 || a == 10 || a == 127 || a >= 224 )) && return 1
  (( a == 100 && b >= 64 && b <= 127 )) && return 1
  (( a == 169 && b == 254 )) && return 1
  (( a == 172 && b >= 16 && b <= 31 )) && return 1
  (( a == 192 && b == 168 )) && return 1
  return 0
}

# OVH mode: ask the resolvers in order and print the first public IPv4 that two
# different URLs return. Stops asking once two agree.
resolve_quorum_ip() {
  local url ip seen=" " answers="" n
  for url in $IP_RESOLVERS; do
    [[ $seen == *" $url "* ]] && continue
    seen+="$url "
    ip=$(curl -4 -fsS --proto =https --max-time 10 "$url" 2>/dev/null | tr -d '[:space:]') || {
      log "resolver $url failed; trying next"
      continue
    }
    is_public_ipv4 "$ip" || { log "resolver $url returned no public IPv4 value; trying next"; continue; }
    answers+="$ip"$'\n'
    n=$(grep -cxF "$ip" <<<"$answers")
    if (( n >= 2 )); then
      printf '%s' "$ip"
      return 0
    fi
  done
  return 1
}

# --notify: called by ExecStopPost= on every run, so a failed run still pings.
# Reads only HEALTHCHECK_URL and SERVICE_RESULT, validates nothing else and never
# fails. The ping URL is itself the credential, so it goes to curl on stdin and
# never appears in argv.
notify() {
  local url=${HEALTHCHECK_URL:-} base query=""
  [[ -n $url ]] || return 0
  if [[ $url == *[[:space:]\"\\]* ]]; then
    log "notify: HEALTHCHECK_URL holds a quote, backslash or whitespace; ping skipped"
    return 0
  fi
  base=${url%%\?*}
  [[ $url == *\?* ]] && query="?${url#*\?}"
  base=${base%/}
  [[ ${SERVICE_RESULT:-} == success ]] || base="$base/fail"
  printf 'url = "%s%s"\n' "$base" "$query" |
    curl -fsS --proto =https --max-redirs 0 --max-time 10 -K - >/dev/null ||
    log "notify: ping failed"
  return 0
}

# OVH mode: check every variable before any API call. Messages name the
# variable and never print its value (the credentials and the ping URL are secrets).
validate_ovh_env() {
  local v seq=() s
  is_ipv4 "${OVH_IP:-}" || die "OVH_IP must be an IPv4 address"
  read -r -a seq <<<"${OVH_SEQUENCES:-}"
  (( ${#seq[@]} == 2 )) || die "OVH_SEQUENCES must hold exactly two integers from 0 to 18"
  for s in "${seq[@]}"; do
    [[ $s =~ ^(0|[1-9][0-9]?)$ ]] || die "OVH_SEQUENCES must hold integers from 0 to 18, no leading zeros"
    (( s <= 18 )) || die "OVH_SEQUENCES must hold integers from 0 to 18"
  done
  [[ ${seq[0]} != "${seq[1]}" ]] || die "OVH_SEQUENCES must hold two different integers"
  OVH_SEQ_A=${seq[0]}
  OVH_SEQ_B=${seq[1]}
  case ${OVH_ADOPT_OPEN:-} in
    ""|verify|1) ;;
    *) die "OVH_ADOPT_OPEN must be unset, verify or 1" ;;
  esac
  for v in OVH_APPLICATION_KEY OVH_APPLICATION_SECRET OVH_CONSUMER_KEY; do
    [[ -n ${!v:-} ]] || die "$v must be set"
    [[ ${!v} != *[$'\n\r']* ]] || die "$v must not hold a newline"
  done
  [[ ${HEALTHCHECK_URL:-} =~ ^https://[^[:space:]\"\\]+$ ]] ||
    die "HEALTHCHECK_URL must be set to an https:// URL with no quote, backslash or whitespace"
  command -v jq >/dev/null || die "jq is required in OVH mode"
  command -v flock >/dev/null || die "flock is required in OVH mode"
}

OVH_API_BASE="${OVH_API_BASE:-https://api.us.ovhcloud.com/1.0}"
OVH_OFFSET=0  # seconds to add to the local clock to match OVH's

# Print the OVH signature: "$1$" + sha1 of AS+CK+METHOD+URL+BODY+TIMESTAMP, joined by "+".
ovh_sign() {
  local h
  if command -v sha1sum >/dev/null; then
    h=$(printf '%s' "$OVH_APPLICATION_SECRET+$OVH_CONSUMER_KEY+$1+$2+$3+$4" | sha1sum)
  else
    h=$(printf '%s' "$OVH_APPLICATION_SECRET+$OVH_CONSUMER_KEY+$1+$2+$3+$4" | shasum -a 1)
  fi
  # shellcheck disable=SC2016  # literal "$1$" prefix
  printf '$1$%s\n' "${h%% *}"
}

# Set OVH_OFFSET from OVH's clock, so a skewed local clock still signs correctly.
ovh_time_offset() {
  local out rc=0 server
  out=$(curl -sS --proto =https --max-redirs 0 --connect-timeout 10 --max-time 20 \
    -w '%{http_code}' "$OVH_API_BASE/auth/time") || rc=$?
  (( rc == 0 )) || die "ovh: /auth/time request failed (curl exit $rc)"
  server=$(tr -d '[:space:]' <<<"${out%???}")
  [[ ${out: -3} == 200 && $server =~ ^[0-9]+$ ]] || die "ovh: /auth/time answered HTTP ${out: -3} with no timestamp"
  OVH_OFFSET=$(( server - $(date +%s) ))
}

# ovh_call METHOD PATH [BODY]: signed request. Sets OVH_STATUS and OVH_BODY and
# returns 1 if curl itself fails. Call it directly, never inside $( ), or the
# globals are lost. The keys go to curl on stdin, never argv. OVH_BODY is never logged.
ovh_call() {
  local method=$1 url="$OVH_API_BASE$2" body=${3:-} ts sig out rc=0 data=()
  ts=$(( $(date +%s) + OVH_OFFSET ))
  sig=$(ovh_sign "$method" "$url" "$body" "$ts")
  [[ -z $body ]] || data=(--data-binary "$body")
  out=$(printf '%s\n' "X-Ovh-Application: $OVH_APPLICATION_KEY" "X-Ovh-Consumer: $OVH_CONSUMER_KEY" \
      "X-Ovh-Timestamp: $ts" "X-Ovh-Signature: $sig" "Content-Type: application/json" |
    curl -sS --proto =https --max-redirs 0 --connect-timeout 10 --max-time 20 \
      -w '%{http_code}' -X "$method" -H @- ${data[@]+"${data[@]}"} "$url") || rc=$?
  if (( rc != 0 )); then
    log "ovh: $method $2 failed (curl exit $rc)"
    return 1
  fi
  OVH_STATUS=${out: -3}
  OVH_BODY=${out%???}
}

run_ovh() {
  local PUBLIC_IP
  PUBLIC_IP=$(resolve_quorum_ip) || die "no two resolvers agree on a public IPv4 address (asked: $IP_RESOLVERS)"
  log "public IP is $PUBLIC_IP"
  ovh_time_offset
  ovh_call GET "/ip/${OVH_IP}%2F32/firewall/$OVH_IP" || die "ovh: firewall read failed"
  [[ $OVH_STATUS == 200 ]] || die "ovh: firewall read answered HTTP $OVH_STATUS"
  # scaffold: Task 7 replaces these two lines with the real run.
  log "firewall $(jq -r '"enabled=\(.enabled) state=\(.state)"' <<<"$OVH_BODY")"
  # scaffold: Task 7 replaces this line with the real run.
  log "ovh: sequences $OVH_SEQ_A $OVH_SEQ_B"
  exit 0
}

run_gcp() {
  : "${CLOUDSDK_ACTIVE_CONFIG_NAME:?must be set to a gcloud configuration name}"
  : "${FIREWALL_RULES:?must be set to a space-separated list of firewall rule names}"

  local STATE_DIR STATE_FILE
  STATE_DIR="${STATE_DIRECTORY:-$(cd "$(dirname "$0")" && pwd)}"
  STATE_FILE="${STATE_DIR}/publicip-${CLOUDSDK_ACTIVE_CONFIG_NAME}.txt"

  PUBLIC_IP=$(resolve_public_ip) || die "could not determine public IP from any of: $IP_RESOLVERS"

  # Exact whole-line comparison. A substring match here would treat a new IP that
  # happens to be a prefix of the cached one (1.2.3.4 vs 1.2.3.45) as unchanged.
  CACHED_IP=$(cat "$STATE_FILE" 2>/dev/null || true)
  if [[ $CACHED_IP == "$PUBLIC_IP" ]]; then
    log "unchanged, nothing to do"
    exit 0
  fi

  log "public IP is $PUBLIC_IP (cached: ${CACHED_IP:-none})"

  # Ingress rules carry sourceRanges, egress rules carry destinationRanges, and
  # gcloud rejects the wrong flag outright. Ask the API which one this is rather
  # than making the operator label each rule in FIREWALL_RULES. Costs one extra
  # call per rule, and only on runs where the IP actually changed.
  range_flag_for() {
    local rule=$1 direction
    direction=$(gcloud compute firewall-rules describe "$rule" \
      --format='value(direction)' 2>/dev/null | tr -d '[:space:]')
    case $direction in
      INGRESS) printf '%s' --source-ranges ;;
      EGRESS)  printf '%s' --destination-ranges ;;
      *) return 1 ;;
    esac
  }

  failed=0
  for rule in $FIREWALL_RULES; do
    if ! range_flag=$(range_flag_for "$rule"); then
      log "FAILED to determine direction for $rule; skipping"
      failed=1
      continue
    fi
    log "updating firewall rule $rule (${range_flag#--}) -> ${PUBLIC_IP}/32"
    if gcloud compute firewall-rules update "$rule" \
        "${range_flag}=${PUBLIC_IP}/32" --quiet; then
      log "updated $rule"
    else
      log "FAILED to update $rule"
      failed=1
    fi
  done

  (( failed == 0 )) || die "one or more rules failed; cache not written, will retry next run"

  printf '%s\n' "$PUBLIC_IP" > "$STATE_FILE"
  log "all rules updated; cached $PUBLIC_IP"
}

if [[ ${1:-} == --notify ]]; then
  notify
  exit 0
fi

# Test-only: lets tests/run_tests.sh check ovh_sign against vectors computed
# outside this script. Not part of the service interface.
if [[ ${1:-} == --ovh-sign ]]; then
  ovh_sign "$2" "$3" "$4" "$5"
  exit 0
fi

PROVIDER="${PROVIDER:-gcp}"
case $PROVIDER in
  gcp) run_gcp ;;
  ovh) validate_ovh_env; run_ovh ;;
  *) die "PROVIDER must be gcp or ovh, got: $PROVIDER" ;;
esac
