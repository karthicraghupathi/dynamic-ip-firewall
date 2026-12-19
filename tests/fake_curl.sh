#!/usr/bin/env bash
#
# Stand-in for curl in tests/run_tests.sh. Copied to $WORK/ovhbin/curl, which the
# stubbed helpers put first on PATH. It serves every URL from fixtures and
# records argv and stdin in $CURL_LOG. It is not meant to be run by hand.
#
# Environment (exported by run_tests.sh): REAL_CURL, WORK, CURL_LOG, FAKE_DIR,
# HC_FAIL, OVH_APPLICATION_KEY, OVH_APPLICATION_SECRET, OVH_CONSUMER_KEY and the
# FAKE_* knobs (FAKE_SKEW, FAKE_AUTH_TIME, FAKE_ERR, FAKE_CREATE_POLLS,
# FAKE_DELETE_POLLS, FAKE_POST_404_POLLS, FAKE_WRITE_CODE, FAKE_MUTATE, FAKE_SLEEP).
#
# FAKE_WRITE_CODE: the code a successful POST or DELETE answers (default 200).
# FAKE_MUTATE="SEQ N FILTER": on the Nth GET of rule SEQ since its last write,
# apply the jq FILTER to the rule first, or remove it if FILTER is "gone".
# FAKE_SLEEP="SUFFIX SECS": sleep SECS before answering a URL ending in SUFFIX.

set -uo pipefail

args=("$@")
line="curl "
for a in "${args[@]+"${args[@]}"}"; do line+="$a "; done
printf '%s\n' "$line" >> "$CURL_LOG"

# Read stdin only when curl would: for "-K -" (config) or "-H @-" (headers).
stdin=""
for ((i = 0; i + 1 < ${#args[@]}; i++)); do
  if [[ ${args[i]} == -K && ${args[i+1]} == - ]] || [[ ${args[i]} == -H && ${args[i+1]} == @- ]]; then
    stdin=$(cat)
    break
  fi
done
if [[ -n $stdin ]]; then
  while IFS= read -r l; do printf 'STDIN: %s\n' "$l" >> "$CURL_LOG"; done <<<"$stdin"
fi

# The URL is the last URL-looking argv word, else a 'url = "..."' stdin line.
url=""
for a in "${args[@]+"${args[@]}"}"; do
  [[ $a =~ ^(file|https?):// ]] && url=$a
done
if [[ -z $url && $stdin =~ url\ =\ \"([^\"]*)\" ]]; then
  url=${BASH_REMATCH[1]}
fi

# The fake OVH API. Answers like curl -w '%{http_code}': body, then the code.
# Signed requests are re-signed here from the headers, URL and body received,
# with the same formula as updater.sh. Signed calls on the firewall are logged
# to $FAKE_DIR/ovh_calls as "METHOD name", with " seq=<n>" for a POST.
# FAKE_ERR="METHOD name CODE[:html|:curl7]" forces the answer to every call
# with that method and name, for the whole run.
ovh_reply() { printf '%s' "$2"; printf '%s' "$1"; }

ovh_sha1() { if command -v sha1sum >/dev/null; then sha1sum; else shasum -a 1; fi; }

fake_base=${OVH_API_BASE:-https://api.us.ovhcloud.com/1.0}
fake_base=${fake_base%/}  # like updater.sh

ovh_fake() {
  local base=$fake_base path method="GET" body="" i h ts="" sig="" ak="" ck="" want now
  path=${url#"$base"}
  if [[ $path == /auth/time ]]; then
    [[ ${FAKE_AUTH_TIME:-} == fail ]] && { ovh_reply 500 '{"message":"down"}'; return; }
    ovh_reply 200 "$(( $(date +%s) + ${FAKE_SKEW:-0} ))"
    return
  fi
  for ((i = 0; i + 1 < ${#args[@]}; i++)); do
    [[ ${args[i]} == -X ]] && method=${args[i+1]}
    [[ ${args[i]} == --data-binary ]] && body=${args[i+1]}
  done
  while IFS= read -r h; do
    h=${h%$'\r'}
    case $h in
      X-Ovh-Timestamp:\ *) ts=${h#*: } ;;
      X-Ovh-Signature:\ *) sig=${h#*: } ;;
      X-Ovh-Application:\ *) ak=${h#*: } ;;
      X-Ovh-Consumer:\ *) ck=${h#*: } ;;
    esac
  done <<<"$stdin"
  want=$(printf '%s' "$OVH_APPLICATION_SECRET+$OVH_CONSUMER_KEY+$method+$url+$body+$ts" | ovh_sha1)
  # shellcheck disable=SC2016  # literal "$1$" prefix
  want='$1$'${want%% *}
  now=$(( $(date +%s) + ${FAKE_SKEW:-0} ))
  if [[ $ak != "$OVH_APPLICATION_KEY" || $ck != "$OVH_CONSUMER_KEY" || $sig != "$want" ]] || ! [[ $ts =~ ^[0-9]+$ ]] || (( ts - now > 2 || now - ts > 2 )); then
    ovh_reply 401 '{"message":"bad signature"}'
    return
  fi
  # Calls on the firewall are named by the path after it: firewall, rule, rule/<n>.
  local fw=/ip/198.51.100.10%2F32/firewall/198.51.100.10 name
  if [[ $path == "$fw" ]]; then name=firewall
  elif [[ $path == "$fw"/rule || $path =~ ^"$fw"/rule/[0-9]+$ ]]; then name=${path#"$fw"/}
  else ovh_reply 404 '{"message":"not found"}'; return; fi
  local note=""
  [[ $method == POST ]] && note=" seq=$(jq -r '.sequence' <<<"$body" 2>/dev/null)"
  if [[ -n ${FAKE_ERR:-} && ${FAKE_ERR% *} == "$method $name" ]]; then
    # shellcheck disable=SC2153  # FAKE_DIR comes from run_tests.sh
    printf '%s %s%s\n' "$method" "$name" "$note" >> "$FAKE_DIR/ovh_calls"
    local ans=${FAKE_ERR##* }
    case $ans in
      *:curl7) exit 7 ;;
      *:html) ovh_reply "${ans%%:*}" '<html>canary-body</html>' ;;
      *) ovh_reply "$ans" '{"message":"forced"}' ;;
    esac
    return
  fi
  case "$method $name" in
    "GET firewall")
      log_call "$method $name"
      if [[ -f $FAKE_DIR/ovh/firewall.json ]]; then ovh_reply 200 "$(cat "$FAKE_DIR/ovh/firewall.json")"
      else ovh_reply 404 '{"message":"not found"}'; fi ;;
    "GET rule/"*) log_call "$method $name"; rule_get "${name#rule/}" ;;
    "POST rule") rule_post "$note" ;;
    "DELETE rule/"*) rule_delete "${name#rule/}" ;;
    *) ovh_reply 404 '{"message":"not found"}' ;;
  esac
}

log_call() { printf '%s\n' "$1" >> "$FAKE_DIR/ovh_calls"; }

# Rule n lives in $FAKE_DIR/ovh/rule-<n>.json. gets-<n> counts GETs since the
# last POST or DELETE of n, and posted-<n> marks a POST, for FAKE_POST_404_POLLS.
rule_get() {
  local f=$FAKE_DIR/ovh/rule-$1.json c=$FAKE_DIR/ovh/gets-$1 n p404 lim
  [[ -f $f ]] || { ovh_reply 404 '{"message":"not found"}'; return; }
  n=$(( $(cat "$c" 2>/dev/null || echo 0) + 1 ))
  printf '%s\n' "$n" > "$c"
  if [[ ${FAKE_MUTATE:-} == "$1 $n "* ]]; then
    lim=${FAKE_MUTATE#"$1 $n "}
    if [[ $lim == gone ]]; then
      rm -f "$f" "$c" "$FAKE_DIR/ovh/posted-$1"
      ovh_reply 404 '{"message":"not found"}'
      return
    fi
    jq -c "$lim" "$f" > "$f.tmp" && mv "$f.tmp" "$f"
  fi
  if [[ -f $FAKE_DIR/ovh/posted-$1 ]]; then
    p404=${FAKE_POST_404_POLLS:-0}
    (( n <= p404 )) && { ovh_reply 404 '{"message":"not found"}'; return; }
    n=$(( n - p404 ))
  fi
  case $(jq -r '.state' "$f") in
    creationPending)
      lim=${FAKE_CREATE_POLLS:-1}
      if [[ $lim != never ]] && (( n > lim )); then
        jq -c '.state = "ok"' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
      fi ;;
    removalPending)
      if (( n > ${FAKE_DELETE_POLLS:-1} )); then
        rm -f "$f" "$c" "$FAKE_DIR/ovh/posted-$1"
        ovh_reply 404 '{"message":"not found"}'
        return
      fi ;;
  esac
  ovh_reply 200 "$(cat "$f")"
}

# Accepts only the exact body updater.sh builds, so its byte order is pinned.
rule_post() {
  local seq src want f
  log_call "POST rule$1"
  seq=$(jq -r '.sequence' <<<"$body" 2>/dev/null)
  src=$(jq -r '.source' <<<"$body" 2>/dev/null)
  want=$(jq -cn --argjson seq "${seq:-null}" --arg src "$src" \
    '{action:"permit",destinationPort:22,protocol:"tcp",sequence:$seq,source:$src}' 2>/dev/null)
  if ! [[ $seq =~ ^[0-9]+$ && $src =~ ^[0-9.]+/32$ && $body == "$want" ]]; then
    ovh_reply 400 '{"message":"bad body"}'
    return
  fi
  f=$FAKE_DIR/ovh/rule-$seq.json
  [[ -f $f ]] && { ovh_reply 409 '{"message":"sequence in use"}'; return; }
  jq -cn --argjson seq "$seq" --arg src "$src" '{sequence:$seq,action:"permit",protocol:"tcp",source:$src,destinationPort:"eq 22",sourcePort:null,tcpOption:null,fragments:false,state:"creationPending"}' > "$f"
  rm -f "$FAKE_DIR/ovh/gets-$seq"
  : > "$FAKE_DIR/ovh/posted-$seq"
  ovh_reply "${FAKE_WRITE_CODE:-200}" "$(cat "$f")"
}

# OVH refuses to delete a rule that is still being created.
rule_delete() {
  local f=$FAKE_DIR/ovh/rule-$1.json
  if [[ ! -f $f ]]; then log_call "DELETE rule/$1"; ovh_reply 404 '{"message":"not found"}'; return; fi
  if [[ $(jq -r '.state' "$f") == creationPending ]]; then
    log_call "DELETE rule/$1 400"
    ovh_reply 400 '{"message":"rule is being created"}'
    return
  fi
  log_call "DELETE rule/$1"
  jq -c '.state = "removalPending"' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
  rm -f "$FAKE_DIR/ovh/gets-$1" "$FAKE_DIR/ovh/posted-$1"
  ovh_reply "${FAKE_WRITE_CODE:-200}" 'null'
}

if [[ -n ${FAKE_SLEEP:-} && $url == *"${FAKE_SLEEP% *}" ]]; then sleep "${FAKE_SLEEP##* }"; fi

case $url in
  file://*)
    # --proto =https would block file://, so drop it and use the real curl.
    keep=()
    skip=0
    for a in "${args[@]}"; do
      if (( skip )); then skip=0; continue; fi
      if [[ $a == --proto ]]; then skip=1; continue; fi
      keep+=("$a")
    done
    exec "$REAL_CURL" "${keep[@]}"
    ;;
  https://resolver-*.test|https://resolver-*.test/*)
    n=${url#https://resolver-}; n=${n%%.test*}
    [[ -f $FAKE_DIR/resolver-$n ]] || exit 6
    cat "$FAKE_DIR/resolver-$n"
    exit 0
    ;;
  https://hc.test|https://hc.test/*)
    [[ ${HC_FAIL:-0} == 1 ]] && exit 7
    printf '%s\n' "$url" >> "$WORK/pings"
    exit 0
    ;;
  "$fake_base"/*)
    ovh_fake
    exit 0
    ;;
esac

echo "fake curl: no fixture for ${url:-<no url>}" >&2
exit 6
