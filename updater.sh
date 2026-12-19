#!/usr/bin/env bash
#
# dynamic-ip-firewall: keep firewall rules (GCP or OVH) open to this host's current public IP.
#
# PROVIDER selects the mode: gcp (default) or ovh. The OVH_* variables, OVH_ADOPT_OPEN
# and HEALTHCHECK_URL are described in README.md and AGENTS.md. The "cache written
# last" paragraph below is GCP mode. `--notify` pings
# HEALTHCHECK_URL and exits 0 (used by ExecStopPost=). OVH mode keeps one live
# permit for this host's IP in two owned rule sequences, under a lock per OVH_IP.
#
# Required environment (gcp):
#   CLOUDSDK_ACTIVE_CONFIG_NAME  gcloud configuration to use (selects account + project).
#                                Honored by gcloud per-process; no `configurations activate`
#                                call is needed, and none is made, so this never mutates
#                                your global gcloud state.
#   FIREWALL_RULES               space-separated list of firewall rule names.
#
# Optional environment:
#   STATE_DIRECTORY  directory for the GCP last-applied-IP cache and the OVH lock. systemd sets this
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
  local url ip seen=" " answers="" n left
  for url in $IP_RESOLVERS; do
    [[ $seen == *" $url "* ]] && continue
    seen+="$url "
    left=$(time_left)  # one read, so the timeout cannot become 0 (no limit)
    (( left > 0 )) || die "ovh: deadline passed before resolver $url"
    (( left < 10 )) || left=10
    ip=$(curl -4 -fsS --proto =https --connect-timeout "$left" --max-time "$left" "$url" 2>/dev/null | tr -d '[:space:]') || {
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
  die "no two resolvers agree on a public IPv4 address (asked: $IP_RESOLVERS)"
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
  local v seqs=() s
  is_ipv4 "${OVH_IP:-}" || die "OVH_IP must be an IPv4 address"
  [[ ${OVH_SEQUENCES:-} != *$'\n'* ]] || die "OVH_SEQUENCES must be on one line"
  read -r -a seqs <<<"${OVH_SEQUENCES:-}"
  (( ${#seqs[@]} == 2 )) || die "OVH_SEQUENCES must hold exactly two integers from 0 to 18"
  for s in "${seqs[@]}"; do
    [[ $s =~ ^(0|[1-9][0-9]?)$ ]] || die "OVH_SEQUENCES must hold integers from 0 to 18, no leading zeros"
    (( s <= 18 )) || die "OVH_SEQUENCES must hold integers from 0 to 18"
  done
  [[ ${seqs[0]} != "${seqs[1]}" ]] || die "OVH_SEQUENCES must hold two different integers"
  OVH_SEQ_A=${seqs[0]}
  OVH_SEQ_B=${seqs[1]}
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
  # Checked as digits because bash arithmetic would run code in any other value.
  # At most 270, so TimeoutStartSec=5min leaves room for one capped call and --notify.
  [[ ${OVH_RUN_DEADLINE:-240} =~ ^[1-9][0-9]{0,2}$ ]] || die "OVH_RUN_DEADLINE must be a whole number of seconds from 1 to 270"
  (( OVH_RUN_DEADLINE <= 270 )) || die "OVH_RUN_DEADLINE must be a whole number of seconds from 1 to 270"
  [[ ${OVH_POLL_INTERVAL:-5} =~ ^(0|[1-9][0-9]{0,2})$ ]] || die "OVH_POLL_INTERVAL must be a whole number of seconds from 0 to 999"
  command -v jq >/dev/null || die "jq is required in OVH mode"
  command -v flock >/dev/null || die "flock is required in OVH mode"
}

OVH_API_BASE="${OVH_API_BASE:-https://api.us.ovhcloud.com/1.0}"
OVH_API_BASE=${OVH_API_BASE%/}
OVH_OFFSET=0  # seconds to add to the local clock to match OVH's
OVH_RUN_DEADLINE="${OVH_RUN_DEADLINE:-240}"
OVH_POLL_INTERVAL="${OVH_POLL_INTERVAL:-5}"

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

# Set OVH_TIMEOUTS to curl's timeouts: 10 s to connect and 20 s in all, each
# capped by the time left before the deadline, never below 1 s.
ovh_timeouts() {
  local left
  left=$(time_left)
  (( left > 0 )) || left=1
  OVH_TIMEOUTS=(--connect-timeout "$(( left < 10 ? left : 10 ))" --max-time "$(( left < 20 ? left : 20 ))")
}

# need_time WHAT: die if the deadline has passed, before starting WHAT.
need_time() {
  (( $(time_left) > 0 )) || die "ovh: deadline passed before $1"
}

# Set OVH_OFFSET from OVH's clock, so a skewed local clock still signs correctly.
ovh_time_offset() {
  local out rc=0 server
  need_time /auth/time
  ovh_timeouts
  out=$(curl -sS --proto =https --max-redirs 0 "${OVH_TIMEOUTS[@]}" \
    -w '%{http_code}' "$OVH_API_BASE/auth/time") || rc=$?
  (( rc == 0 )) || die "ovh: /auth/time request failed (curl exit $rc)"
  server=$(tr -d '[:space:]' <<<"${out%???}")
  [[ ${out: -3} == 200 && $server =~ ^[0-9]+$ ]] || die "ovh: /auth/time answered HTTP ${out: -3} with no timestamp"
  OVH_OFFSET=$(( 10#$server - $(date +%s) ))
}

# ovh_call METHOD PATH [BODY]: signed request. Sets OVH_STATUS and OVH_BODY and
# returns 1 if curl itself fails. Call it directly, never inside $( ), or the
# globals are lost. The keys go to curl on stdin, never argv. OVH_BODY is never logged.
# A write (POST or DELETE) is never started once the deadline has passed.
ovh_call() {
  OVH_STATUS="" OVH_BODY=""
  local method=$1 url="$OVH_API_BASE$2" body=${3:-} ts sig out rc=0 data=()
  [[ $method == GET ]] || need_time "$method $2"
  ovh_timeouts
  ts=$(( $(date +%s) + OVH_OFFSET ))
  sig=$(ovh_sign "$method" "$url" "$body" "$ts")
  [[ -z $body ]] || data=(--data-binary "$body")
  out=$(printf '%s\n' "X-Ovh-Application: $OVH_APPLICATION_KEY" "X-Ovh-Consumer: $OVH_CONSUMER_KEY" \
      "X-Ovh-Timestamp: $ts" "X-Ovh-Signature: $sig" "Content-Type: application/json" |
    curl -sS --proto =https --max-redirs 0 "${OVH_TIMEOUTS[@]}" \
      -w '%{http_code}' -X "$method" -H @- ${data[@]+"${data[@]}"} "$url") || rc=$?
  if (( rc != 0 )); then
    log "ovh: $method $2 failed (curl exit $rc)"
    return 1
  fi
  OVH_STATUS=${out: -3}
  OVH_BODY=${out%???}
}

# Seconds left before OVH_RUN_DEADLINE, counted from script start.
time_left() {
  local left=$(( OVH_RUN_DEADLINE - SECONDS ))
  (( left > 0 )) || left=0
  printf '%s\n' "$left"
}

# classify_slot SEQ: read rule SEQ and set CLASS_<SEQ> (absent removing
# ours-current ours-stale open foreign) and STATE_<SEQ>. Prints nothing. Call it
# directly, never inside $( ). Dies on any answer it cannot read.
classify_slot() {
  local seq=$1 class state="" shape src ip out
  ovh_call GET "$OVH_FW/rule/$seq" || die "ovh: rule $seq read failed"
  case $OVH_STATUS in
    404) class=absent ;;
    200)
      # One rule this tool owns: a tcp permit to port 22 from one source,
      # nothing else set. A null fragments counts as false.
      out=$(jq -r 'if type == "object" then [.state,
          (.action == "permit" and .protocol == "tcp" and .destinationPort == "eq 22"
           and .sourcePort == null and .tcpOption == null and (.fragments // false) == false),
          .source] | map(if . == null then "" else tostring end) | @tsv else error end' <<<"$OVH_BODY" 2>/dev/null) ||
        die "ovh: rule $seq answer is not JSON"
      IFS=$'\t' read -r state shape src <<<"$out"
      case $state in ok|creationPending|removalPending) ;; *) die "ovh: rule $seq has an unknown state" ;; esac
      ip=${src%/32}
      if [[ $state == removalPending ]]; then class=removing
      elif [[ $shape != true ]]; then class=foreign
      elif [[ $ip == "$PUBLIC_IP" ]]; then class=ours-current
      elif [[ $src == any ]]; then
        class=foreign
        [[ -z ${OVH_ADOPT_OPEN:-} ]] || class=open
      elif is_ipv4 "$ip"; then class=ours-stale
      else class=foreign; fi ;;
    *) die "ovh: GET rule/$seq answered HTTP $OVH_STATUS" ;;
  esac
  printf -v "CLASS_$seq" '%s' "$class"
  printf -v "STATE_$seq" '%s' "$state"
}

# wait_rule SEQ absent|live|deletable: poll rule SEQ. Returns 0 once it is
# reached and 1 at the deadline. Dies when the rule turns into anything else.
#   absent     the rule is gone.
#   live       our permit is ok. While it is absent (a 404 right after the POST)
#              or our permit is creationPending, keep polling.
#   deletable  the rule is ok and still the class it was, or it is gone. Read
#              CLASS_<SEQ> afterwards to tell which.
wait_rule() {
  local seq=$1 want=$2 class state was left
  class=CLASS_$seq was=${!class}
  while :; do
    classify_slot "$seq"
    class=CLASS_$seq state=STATE_$seq
    class=${!class} state=${!state}
    case $want in
      absent) [[ $class != absent ]] || return 0 ;;
      live)
        case $class in
          ours-current) [[ $state != ok ]] || return 0 ;;
          absent) ;;
          *) die "ovh: rule $seq is $class while waiting for our permit; touching nothing more" ;;
        esac ;;
      deletable)
        case $class in
          absent) return 0 ;;
          removing) ;;
          "$was") [[ $state != ok ]] || return 0 ;;
          *) die "ovh: rule $seq is $class before its delete; touching nothing more" ;;
        esac ;;
    esac
    left=$(time_left)
    (( left > 0 )) || return 1
    sleep "$(( OVH_POLL_INTERVAL < left ? OVH_POLL_INTERVAL : left ))"
  done
}

# create_permit SEQ IP: create the permit in SEQ and wait until it is live.
create_permit() {
  local seq=$1 body
  body=$(jq -cn --argjson seq "$seq" --arg src "$2/32" '{action:"permit",destinationPort:22,protocol:"tcp",sequence:$seq,source:$src}')
  ovh_call POST "$OVH_FW/rule" "$body" || die "ovh: creating rule $seq failed"
  [[ $OVH_STATUS == 2?? ]] || die "ovh: POST rule answered HTTP $OVH_STATUS for sequence $seq"
  wait_rule "$seq" live || die "ovh: deadline passed waiting for rule $seq to become ok"
  log "created permit for $2/32 in sequence $seq"
}

# delete_slot SEQ: delete rule SEQ and wait until it is gone. A 404 is done.
delete_slot() {
  local seq=$1 st=STATE_$1 c=CLASS_$1
  # OVH refuses to delete a rule that is still being created.
  if [[ ${!st} == creationPending ]]; then
    wait_rule "$seq" deletable || die "ovh: deadline passed waiting for rule $seq to become ok"
    if [[ ${!c} == absent ]]; then
      log "rule $seq went before its delete"
      return 0
    fi
  fi
  ovh_call DELETE "$OVH_FW/rule/$seq" || die "ovh: deleting rule $seq failed"
  case $OVH_STATUS in
    404) ;;
    2??) wait_rule "$seq" absent || die "ovh: deadline passed waiting for rule $seq to go" ;;
    *) die "ovh: DELETE rule/$seq answered HTTP $OVH_STATUS" ;;
  esac
  log "deleted rule $seq"
}

run_ovh() {
  local PUBLIC_IP fw s c st current="" target="" other changed=0
  OVH_FW="/ip/${OVH_IP}%2F32/firewall/$OVH_IP"
  PUBLIC_IP=$(resolve_quorum_ip) || exit 1  # it logged why
  log "public IP is $PUBLIC_IP"
  ovh_time_offset

  # Step 1: the firewall must be on and settled.
  ovh_call GET "$OVH_FW" || die "ovh: firewall read failed"
  [[ $OVH_STATUS == 200 ]] || die "ovh: firewall read answered HTTP $OVH_STATUS"
  fw=$(jq -r 'if type == "object" then "\(.enabled) \(.state)" else error end' <<<"$OVH_BODY" 2>/dev/null) ||
    die "ovh: firewall answer is not JSON"
  [[ $fw == "true ok" ]] || die "ovh: firewall is not enabled with state ok; touching nothing"

  # Step 2: classify both slots before any write.
  classify_slot "$OVH_SEQ_A"
  classify_slot "$OVH_SEQ_B"
  for s in "$OVH_SEQ_A" "$OVH_SEQ_B"; do
    c=CLASS_$s
    [[ ${!c} != foreign ]] || die "ovh: sequence $s holds a rule this tool does not own; touching nothing"
    [[ -n $current || ${!c} != ours-current ]] || current=$s
  done

  # Step 3: a current permit still being created must go live first.
  if [[ -n $current ]]; then
    st=STATE_$current
    [[ ${!st} == ok ]] || wait_rule "$current" live || die "ovh: deadline passed waiting for rule $current to become ok"
  else
    # Step 4: first absent slot, else first removing slot, else first stale
    # slot, in OVH_SEQUENCES order. Never an open slot.
    for c in absent removing ours-stale; do
      for s in "$OVH_SEQ_A" "$OVH_SEQ_B"; do
        st=CLASS_$s
        [[ -z $target && ${!st} == "$c" ]] && target=$s
      done
    done
    [[ -n $target ]] || die "ovh: no free or stale sequence for the permit; deleting nothing"
    st=CLASS_$target
    case ${!st} in
      removing) wait_rule "$target" absent || die "ovh: deadline passed waiting for rule $target to go" ;;
      ours-stale) delete_slot "$target" ;;
    esac
    create_permit "$target" "$PUBLIC_IP"
    current=$target changed=1
  fi

  # Step 5: with a live permit, handle the other slot. An open rule goes only
  # with OVH_ADOPT_OPEN=1.
  other=$OVH_SEQ_A
  [[ $current != "$OVH_SEQ_A" ]] || other=$OVH_SEQ_B
  c=CLASS_$other
  case ${!c} in
    ours-stale|ours-current) delete_slot "$other"; changed=1 ;;
    open)
      if [[ ${OVH_ADOPT_OPEN:-} == 1 ]]; then delete_slot "$other"; changed=1
      else log "handover pending: permit for $PUBLIC_IP/32 is live, open rule kept"; fi ;;
  esac

  (( changed )) || log "unchanged, nothing to do"
}

# Take the lock for OVH_IP on fd 9, held until exit. It serializes two
# instances that point at the same firewall.
with_lock() {
  local dir lock left
  dir="${STATE_DIRECTORY:-$(cd "$(dirname "$0")" && pwd)}"
  lock="$dir/ovh-$OVH_IP.lock"
  left=$(time_left)
  (( left > 0 )) || die "ovh: deadline passed before taking the lock $lock"
  { exec 9>"$lock"; } || die "ovh: cannot open the lock $lock"
  flock -w "$left" 9 || die "ovh: lock $lock still held at the deadline"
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
  ovh) validate_ovh_env; with_lock; run_ovh ;;
  *) die "PROVIDER must be gcp or ovh, got: $PROVIDER" ;;
esac
