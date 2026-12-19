#!/usr/bin/env bash
#
# Stand-in for curl in tests/run_tests.sh. Copied to $WORK/ovhbin/curl, which the
# stubbed helpers put first on PATH. It serves every URL from fixtures and
# records argv and stdin in $CURL_LOG. It is not meant to be run by hand.
#
# Environment (exported by run_tests.sh): REAL_CURL, WORK, CURL_LOG, FAKE_DIR,
# HC_FAIL.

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
# with the same formula as updater.sh. To add an endpoint, add a METHOD+path
# arm to the case at the bottom of ovh_fake (Task 6 does).
ovh_reply() { printf '%s' "$2"; printf '%s' "$1"; }

ovh_sha1() { if command -v sha1sum >/dev/null; then sha1sum; else shasum -a 1; fi; }

ovh_fake() {
  local base=${OVH_API_BASE:-https://api.us.ovhcloud.com/1.0} path method="GET" body="" i h ts="" sig="" want now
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
    esac
  done <<<"$stdin"
  want=$(printf '%s' "$OVH_APPLICATION_SECRET+$OVH_CONSUMER_KEY+$method+$url+$body+$ts" | ovh_sha1)
  # shellcheck disable=SC2016  # literal "$1$" prefix
  want='$1$'${want%% *}
  now=$(( $(date +%s) + ${FAKE_SKEW:-0} ))
  if [[ $sig != "$want" ]] || ! [[ $ts =~ ^[0-9]+$ ]] || (( ts - now > 2 || now - ts > 2 )); then
    ovh_reply 401 '{"message":"bad signature"}'
    return
  fi
  case "$method $path" in
    "GET /ip/198.51.100.10%2F32/firewall/198.51.100.10")
      if [[ -f $FAKE_DIR/ovh/firewall.json ]]; then ovh_reply 200 "$(cat "$FAKE_DIR/ovh/firewall.json")"
      else ovh_reply 404 '{"message":"not found"}'; fi ;;
    *) ovh_reply 404 '{"message":"not found"}' ;;
  esac
}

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
  "${OVH_API_BASE:-https://api.us.ovhcloud.com/1.0}"/*)
    ovh_fake
    exit 0
    ;;
esac

echo "fake curl: no fixture for ${url:-<no url>}" >&2
exit 6
