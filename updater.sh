#!/usr/bin/env bash
#
# dynamic-ip-firewall: update GCP firewall rules to allow this host's current public IP.
#
# Required environment:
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

: "${CLOUDSDK_ACTIVE_CONFIG_NAME:?must be set to a gcloud configuration name}"
: "${FIREWALL_RULES:?must be set to a space-separated list of firewall rule names}"

IP_RESOLVERS="${IP_RESOLVERS:-https://api.ipify.org https://ifconfig.me/ip https://icanhazip.com}"

STATE_DIR="${STATE_DIRECTORY:-$(cd "$(dirname "$0")" && pwd)}"
STATE_FILE="${STATE_DIR}/publicip-${CLOUDSDK_ACTIVE_CONFIG_NAME}.txt"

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
    ip=$(curl -fsS --max-time 10 "$url" 2>/dev/null | tr -d '[:space:]') || {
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
