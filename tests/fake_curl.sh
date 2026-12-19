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
esac

echo "fake curl: no fixture for ${url:-<no url>}" >&2
exit 6
