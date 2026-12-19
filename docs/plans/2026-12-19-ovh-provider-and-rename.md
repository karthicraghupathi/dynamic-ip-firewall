# OVH provider and rename Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Rename the tool to dynamic-ip-firewall, then add an OVH edge-firewall mode and a healthchecks.io failure signal, without breaking the running GCP instance.

**Architecture:** One bash script, `updater.sh`, dispatches `--notify` and the test-only `--ovh-sign` first, then validates, then dispatches on `PROVIDER`. GCP keeps its current flow. OVH mode takes a lock, resolves the IP by quorum, reads the firewall every run, classifies two owned rule slots and creates before it deletes. Tests stay end-to-end: stubs on PATH, and a stateful fake OVH API inside a curl stub that checks every signature.

**Tech Stack:** bash (3.2 compatible), curl, coreutils, jq, flock, systemd. Tests: `tests/run_tests.sh` (no framework). Lint: shellcheck in a container.

**Spec:** `docs/specs/2026-12-19-ovh-provider-and-rename-design.md` (approved 2026-12-19). Read it with this plan. The spec decides behavior. This plan decides files, names, order and tests.

## Global Constraints

- This repo is public. Use only documentation addresses: protected server `198.51.100.10`, home IP `203.0.113.7`, other IP `198.51.100.22`, plus `*.test` host names. No real host names, IPs or rule layouts.
- Runtime: bash, curl, coreutils, plus `jq` and `flock` in OVH mode. No Python. Keep bash 3.2 compatible (no `declare -A`, no `{fd}` redirections): the owner runs the tests on macOS too.
- Keep `log()` on `date +%Y-%m-%dT%H:%M:%S%z` (AGENTS.md gotcha).
- OVH API base: `OVH_API_BASE`, default `https://api.us.ovhcloud.com/1.0`.
- Every OVH call: `-sS` (never `-f`, so HTTP codes stay readable), `--proto =https --max-redirs 0 --connect-timeout 10 --max-time 20 -w '%{http_code}'`, never `-L`, headers on stdin with `-H @-`, body with `--data-binary`.
- Resolver calls add `-4` in both modes, and `--proto =https` in OVH mode.
- Deadline `OVH_RUN_DEADLINE` default 240 s, counted from script start with `SECONDS`. Poll interval `OVH_POLL_INTERVAL` default 5 s. Every wait sleeps at most the time left.
- Order inside an OVH run: validate, lock, resolve, `/auth/time` offset, firewall check, classify, act.
- Slot choice is always "first in `OVH_SEQUENCES` order": first absent slot, first stale slot, first of two current rules kept.
- Port fixed at 22. `OVH_SEQUENCES`: two distinct integers 0 to 18, no leading zeros, read with `read -r -a`.
- Service user stays `gcpfw`. No `CapabilityBoundingSet=`.
- Work on branch `ovh-provider`. Before every commit: `tests/run_tests.sh` all pass, `bash -n` clean, and `podman run --rm -v "$PWD:/mnt:ro,Z" -w /mnt docker.io/koalaman/shellcheck:v0.10.0 updater.sh setup_env.sh tests/*.sh` clean. Commit named files only, never `git add -A` (an untracked `.remember/` sits in the checkout).
- Pushing any branch or tag, and every step on a real host, asks the owner first.

## Review Focus

1. A wrong `OVH_IP` (firewall GET answers 404): exit non-zero with no writes. Test in Task 6.
2. OVH answers 429: abort with no writes, next tick retries. Test in Task 6.
3. `OVH_SEQUENCES` with extra spaces (`" 1  5 "`): read as 1 and 5. Test in Task 3.
4. A resolver answer with a trailing CRLF: accepted, as today. Test in Task 4.
5. `HEALTHCHECK_URL` with a query string or a trailing slash before it (`.../uuid/?rid=x`): pings `.../uuid/fail?rid=x`. Test in Task 3.

## File map

- Modify `updater.sh`: both providers, `--notify`, `--ovh-sign`. Single installable file.
- Rename `systemd/gcp-firewall-dynamic-ip@.service` and `.timer` to `systemd/dynamic-ip-firewall@.service` and `.timer`.
- Modify `tests/run_tests.sh`: helpers and cases.
- Create `tests/fake_curl.sh`: an executable curl replacement with the fake OVH API. Not sourced.
- Modify `README.md`, `AGENTS.md`, `setup_env.sh`.

## The test harness (built in Task 3, extended in Tasks 4 to 6)

- `run_tests.sh` sets and exports `REAL_CURL=$(command -v curl)` (before any PATH change), `WORK`, `CURL_LOG` and `FAKE_DIR` once at the top. The stub reads them, plus `HC_FAIL`, `OVH_APPLICATION_SECRET`, `OVH_CONSUMER_KEY` and the `FAKE_*` knobs, from its environment.
- `tests/fake_curl.sh` is copied to `$WORK/ovhbin/curl`. Only the helpers below put `$WORK/ovhbin` first on PATH. The existing GCP cases keep the real curl.
- The stub appends `curl <args> ` (leading `curl `, trailing space) to `$CURL_LOG`. It reads stdin only when argv holds `-K -` or `-H @-`, and logs it as `STDIN: <line>` lines. Every log line ends in a newline. It takes the URL from argv, or from a `url = "..."` stdin line for `-K -`.
- `file://` URLs: drop `--proto` and its value, exec `$REAL_CURL`.
- `https://resolver-N.test/`: print `$FAKE_DIR/resolver-N` if present, else exit 6.
- `https://hc.test/...`: append the URL to `$WORK/pings`, or exit 7 if `HC_FAIL=1`.
- The OVH host (`$OVH_API_BASE`, tests use the default): defined in Tasks 4 and 5. For `-w '%{http_code}'` it prints the body, then the three-digit code.
- `run_stubbed [ENV-ARGS...] -- [SCRIPT-ARGS...]`: runs `env ENV-ARGS... "$UPDATER" SCRIPT-ARGS... 2>&1` with `$WORK/ovhbin` first on PATH and `CURL_LOG`, `FAKE_DIR` and `STATE_DIRECTORY=$WORK/ovhstate` set. ENV-ARGS are `VAR=value` or `-u VAR`, as `env` takes them. Every `-u` comes before any assignment, because `env` stops reading options at the first assignment. It does not wipe the state directory.
- `run_ovh_env [VAR=value ...]`: `run_stubbed -u CLOUDSDK_ACTIVE_CONFIG_NAME -u FIREWALL_RULES <defaults> "$@" --`, where the defaults are `PROVIDER=ovh`, `OVH_APPLICATION_KEY=AK-test`, `OVH_APPLICATION_SECRET=AS-test`, `OVH_CONSUMER_KEY=CK-test`, `OVH_IP=198.51.100.10`, `OVH_SEQUENCES="1 5"`, `HEALTHCHECK_URL=https://hc.test/uuid`, `IP_RESOLVERS="https://resolver-1.test/ https://resolver-2.test/ https://resolver-3.test/"`, `OVH_POLL_INTERVAL=0`, `OVH_RUN_DEADLINE=30`, with the caller's overrides last. Every OVH case, validation included, runs through `run_ovh_env` after `reset_fake`. `reset_fake` creates `$WORK/ovhstate`, clears the fake's poll counters and writes the defaults: resolvers 1 and 2 answer `203.0.113.7`, resolver 3 is absent, the fake firewall is `{"enabled":true,"state":"ok"}` with no rules, `$CURL_LOG` and `$WORK/pings` empty.
- Every failing case also asserts the log names the reason, so a case cannot pass for the wrong cause.
- Lock holder for Task 7, started after `reset_fake` and `rm -f "$WORK/ready"`: `( exec 9>"$lock"; flock 9; : > "$WORK/ready"; exec sleep "$n" ) &`. The test waits for `$WORK/ready` before running the updater. `exec sleep` makes the killed PID the one holding the lock. The PID goes in `LOCK_HOLDER_PID`, and the existing `EXIT` trap is extended (not replaced) to kill it.

---

### Task 1: Rename (Change 1)

**Files:**
- Rename: both units to `systemd/dynamic-ip-firewall@.service` and `.timer`
- Modify: `updater.sh` (header comment, unchanged-IP log line), `README.md`, `AGENTS.md`, `tests/run_tests.sh`

**Interfaces:**
- Produces: unit names `dynamic-ip-firewall@<instance>.service/.timer`, paths `/opt/dynamic-ip-firewall/`, `/etc/dynamic-ip-firewall/`, `/var/lib/dynamic-ip-firewall/`, the log line `unchanged, nothing to do`.

- [ ] **Step 1: Write the failing test.** In "existing behavior must not regress", capture the second run's output. Keep the exit-code assertion first, then add:

```bash
has "unchanged IP logs it" "$out" "unchanged, nothing to do"
```

- [ ] **Step 2: Run `tests/run_tests.sh`.** Expected: 1 failed ("unchanged IP logs it").
- [ ] **Step 3: Implement.** `log "unchanged, nothing to do"` before the `exit 0` on the cache match. `git mv` both units. In the service and timer, every old path and URL takes the new name, and the service gets `ReadWritePaths=-/etc/dynamic-ip-firewall/gcloud`. Sweep README (title, one "Renamed from gcp-firewall-dynamic-ip" line under it, clone URL, install paths, unit names) and AGENTS.md (remote, paths, key files, test count). Replace AGENTS.md's `updater.sh:90-92` with the name of the block it describes. Nothing else changes.
- [ ] **Step 4: Verify.** Tests all pass, `bash -n` and shellcheck clean. `systemd-analyze verify systemd/dynamic-ip-firewall@.service` shows no syntax errors (missing `gcpfw` and `/opt` paths on the build host are expected). `git grep -n gcp-firewall-dynamic-ip -- ':!docs'` prints only the README "Renamed from" line.
- [ ] **Step 5: Commit** `refactor: rename to dynamic-ip-firewall`.

### Task 2: Ship and deploy Change 1 (each step asks the owner first)

- [ ] Cut branch `rename-only` from `main` and cherry-pick the Task 1 commit. Run the review panel on `main...rename-only`, fix findings there (up to three rounds), and cherry-pick the fixes back onto `ovh-provider`.
- [ ] Push `rename-only`, open its PR, merge with a merge commit after the owner approves. Record the merge hash as the Change 1 rollback target. Rebase `ovh-provider` onto the new `main` (the cherry-picked commits drop out).
- [ ] On the GCP host, run the spec's "Migration, Change 1" steps 1 to 3 from that merge. Expected: `systemd-analyze verify` passes, one manual run (no cache) logs `updated <rule>` for each rule and exits 0, the new timer is active. Step 4 (remove the old units) after a day of clean runs.
- [ ] Tasks 3 to 8 can be built while Change 1 runs on the host.

### Task 3: Dispatch, validation, `--notify` and the harness

**Files:** Modify `updater.sh`, `tests/run_tests.sh`. Create `tests/fake_curl.sh` (resolvers, `file://` and `hc.test` only in this task).

**Interfaces:**
- Produces in `updater.sh`: `notify` (reads only `${HEALTHCHECK_URL:-}` and `${SERVICE_RESULT:-}`, never calls `die`, always exits 0). `validate_ovh_env` (sets globals `OVH_SEQ_A`, `OVH_SEQ_B`). `run_gcp` (today's flow, now holding `STATE_FILE` and both `:?` checks). `run_ovh` (in this task a scaffold: logs `ovh: sequences <a> <b>`, exits 0. Task 7 removes the line and moves its assertion to `ovh_calls`).
- Produces in tests: the harness section above, minus the OVH host.

- [ ] **Step 1: Write the failing tests** (new section `=== provider and notify ===`):

```bash
out=$(run_updater env PROVIDER=bogus FIREWALL_RULES=r); is "unknown PROVIDER exits 1" "$?" "1"; has "names PROVIDER" "$out" "PROVIDER"
# each through run_ovh_env: exits 1, names the variable, and leaves $CURL_LOG with no ovhcloud line:
#   OVH_IP=198.51.100.256 | OVH_IP= | OVH_SEQUENCES="5 5" | OVH_SEQUENCES="1" | OVH_SEQUENCES="1 5 9"
#   OVH_SEQUENCES="1 19" | OVH_SEQUENCES="01 5" | OVH_SEQUENCES="1 x" | OVH_ADOPT_OPEN=yes
#   OVH_APPLICATION_KEY= | OVH_APPLICATION_SECRET= | OVH_CONSUMER_KEY= | OVH_CONSUMER_KEY=$'CK\nX: y'
#   HEALTHCHECK_URL= | HEALTHCHECK_URL=http://hc.test/u | HEALTHCHECK_URL='https://hc.test/u"x'
out=$(run_ovh_env OVH_SEQUENCES=" 1  5 "); is "extra spaces accepted" "$?" "0"; has "read as 1 and 5" "$out" "ovh: sequences 1 5"
out=$(run_ovh_env OVH_SEQUENCES="0 18");   is "0 and 18 accepted" "$?" "0"
out=$(run_ovh_env OVH_ADOPT_OPEN=);        is "empty OVH_ADOPT_OPEN is unset" "$?" "0"
out=$(run_ovh_env);                        is "OVH runs without the GCP variables" "$?" "0"
# notify (reset $WORK/pings and $CURL_LOG per case)
run_stubbed SERVICE_RESULT=exit-code HEALTHCHECK_URL=https://hc.test/uuid PROVIDER=bogus -- --notify; is "notify ignores a broken env" "$?" "0"
is "failure pings /fail" "$(cat "$WORK/pings")" "https://hc.test/uuid/fail"
run_stubbed SERVICE_RESULT=success HEALTHCHECK_URL=https://hc.test/uuid -- --notify;          is "success pings" "$(cat "$WORK/pings")" "https://hc.test/uuid"
run_stubbed SERVICE_RESULT=timeout HEALTHCHECK_URL='https://hc.test/uuid/?rid=x' -- --notify; is "slash and query" "$(cat "$WORK/pings")" "https://hc.test/uuid/fail?rid=x"
run_stubbed -u HEALTHCHECK_URL -u SERVICE_RESULT -- --notify; is "unset vars exit 0" "$?" "0"
is "unset URL calls nothing" "$(wc -l < "$CURL_LOG" | tr -d ' ')" "0"; is "unset URL pings nothing" "$(wc -l < "$WORK/pings" | tr -d ' ')" "0"
run_stubbed HC_FAIL=1 SERVICE_RESULT=success HEALTHCHECK_URL=https://hc.test/uuid -- --notify; is "failing curl still exits 0" "$?" "0"
hasnt "ping URL never in argv" "$(grep -v '^STDIN:' "$CURL_LOG")" "hc.test/uuid"
has "ping uses https only" "$(grep -v '^STDIN:' "$CURL_LOG")" " --proto =https "
```

- [ ] **Step 2: Run.** Expected: the new cases fail, every existing case passes.
- [ ] **Step 3: Implement.** Dispatch `--notify` before anything else. `notify` splits the URL at the first `?`, strips one trailing `/` from the base, appends `/fail` unless `SERVICE_RESULT=success`, rejoins the query, skips the ping (with a log line) if the URL holds a quote, backslash or whitespace, and sends it as a `url = "..."` line on stdin to `curl -fsS --proto =https --max-redirs 0 --max-time 10 -K -`. Then `PROVIDER=${PROVIDER:-gcp}` and a `case` to `run_gcp`, `validate_ovh_env` plus `run_ovh`, or `die`. Move `STATE_FILE` and the two `:?` checks into `run_gcp`. Add `-4` to the resolver curl. `validate_ovh_env` checks each spec variable, `HEALTHCHECK_URL` as `https://` with no quote, backslash or whitespace, credentials with no newline, and that `jq` and `flock` exist.
- [ ] **Step 4: Verify.** Tests, `bash -n` and shellcheck clean.
- [ ] **Step 5: Commit** `feat: provider dispatch, OVH env validation and --notify`.

### Task 4: OVH resolver quorum

**Files:** Modify `updater.sh`, `tests/run_tests.sh`

**Interfaces:**
- Produces: `is_public_ipv4 IP` returns 0 or 1. `resolve_quorum_ip` prints the agreed IP or returns 1. `run_ovh` calls it and logs `public IP is <ip>`.

- [ ] **Step 1: Write the failing tests.**

```bash
# is_public_ipv4 table, through a resolver fixture pair (both resolvers answer the value):
#   public:  100.63.255.255 100.128.0.0 172.15.255.255 172.32.0.0 223.255.255.255 203.0.113.7 198.51.100.22
#   private: 0.1.2.3 10.1.2.3 100.64.0.0 100.127.255.255 127.0.0.1 169.254.1.1 172.16.0.1 172.31.255.255
#            192.168.1.1 224.0.0.1 255.255.255.255
# r1=203.0.113.7 r2=203.0.113.7                  -> IP 203.0.113.7, and resolver-3 is never called
# r1=198.51.100.22 r2=203.0.113.7 r3=203.0.113.7 -> IP 203.0.113.7
# r1=203.0.113.7 r2=198.51.100.22 (r3 absent)    -> exit 1, log "no two resolvers agree"
# r1=2001:db8::1 r2=203.0.113.7 r3=203.0.113.7   -> IP 203.0.113.7
# r1=$'203.0.113.7\r\n' r2=203.0.113.7           -> IP 203.0.113.7
# IP_RESOLVERS="https://resolver-1.test/ https://resolver-1.test/" -> exit 1 (one URL counts once)
# all three absent                               -> exit 1
has "OVH resolver calls carry -4"           "$(grep resolver-1 "$CURL_LOG")" " -4 "
has "OVH resolver calls carry https only"   "$(grep resolver-1 "$CURL_LOG")" " --proto =https "
# GCP: PATH="$WORK/ovhbin:$PATH" CURL_LOG="$CURL_LOG" run_updater env FIREWALL_RULES=rule-a (file:// resolvers, gcloud stub); assert " -4 " in the logged call
```

- [ ] **Step 2: Run.** Expected: new cases fail.
- [ ] **Step 3: Implement.** Ask resolvers in order, remember each distinct URL's valid public answer, stop at the first IP two URLs share. Discard only the spec's eight ranges. Documentation ranges count as public, and the tests depend on that.
- [ ] **Step 4: Verify.** Tests, `bash -n`, shellcheck.
- [ ] **Step 5: Commit** `feat: OVH mode needs two agreeing public resolvers`.

### Task 5: Signed OVH calls

**Files:** Modify `updater.sh`, `tests/fake_curl.sh`, `tests/run_tests.sh`

**Interfaces:**
- Produces: `ovh_sign METHOD URL BODY TS` prints `$1$<hex>`. `ovh_time_offset` sets `OVH_OFFSET` from `GET /auth/time` (200 and an integer, else die). `ovh_call METHOD PATH [BODY]` sets globals `OVH_STATUS` and `OVH_BODY`, returns 1 on curl failure. Never call it inside `$( )`. Test-only entry `updater.sh --ovh-sign METHOD URL BODY TS`, dispatched right after `--notify`, documented as test-only. `run_ovh` now also calls `ovh_time_offset`, then `ovh_call GET <firewall path>`, and logs `firewall enabled=<x> state=<y>` (a scaffold line, removed in Task 7 like the Task 3 one, its assertion moved to a `GET firewall` line in `ovh_calls`).
- The fake OVH: `/auth/time` prints `$(( $(date +%s) + ${FAKE_SKEW:-0} ))`, or answers 500 when `FAKE_AUTH_TIME=fail`. For every other OVH path it recomputes the signature from the headers, URL and body it received, and answers 401 `{"message":"bad signature"}` on a mismatch or a timestamp more than 2 s from its own skewed clock. `GET .../firewall/198.51.100.10` serves `$FAKE_DIR/ovh/firewall.json`.

- [ ] **Step 1: Write the failing tests.** Vectors computed outside this script, with Python `hashlib.sha1` over the documented string, AS `AS-test`, CK `CK-test`, TS `1766160000`:

```bash
B=https://api.us.ovhcloud.com/1.0/ip/198.51.100.10%2F32/firewall/198.51.100.10
is "GET signature" "$(OVH_APPLICATION_SECRET=AS-test OVH_CONSUMER_KEY=CK-test "$UPDATER" --ovh-sign GET "$B/rule/5" "" 1766160000)" \
   '$1$464ad8a2942cd7bc3e3e9572c998d4824b724033'
is "POST signature" "$(OVH_APPLICATION_SECRET=AS-test OVH_CONSUMER_KEY=CK-test "$UPDATER" --ovh-sign POST "$B/rule" \
   '{"action":"permit","destinationPort":22,"protocol":"tcp","sequence":5,"source":"203.0.113.7/32"}' 1766160000)" \
   '$1$f5ce2c155f6b07f0151c06d2e09f45c296dd3268'
reset_fake; out=$(run_ovh_env); is "signed GET accepted by the fake" "$?" "0"; has "read firewall" "$out" "firewall enabled=true state=ok"
ARGV=$(grep -v '^STDIN:' "$CURL_LOG")
hasnt "application key off argv" "$ARGV" "AK-test"; hasnt "consumer key off argv" "$ARGV" "CK-test"
hasnt "secret never sent" "$(cat "$CURL_LOG")" "AS-test"; hasnt "keys never logged" "$out" "CK-test"
has "OVH call flags" "$(grep ovhcloud "$CURL_LOG" | grep -v auth/time | head -1)" " --proto =https --max-redirs 0 "
hasnt "OVH calls never follow" "$ARGV" " -L "
reset_fake; out=$(run_ovh_env FAKE_SKEW=100); is "server clock offset applied" "$?" "0"
reset_fake; out=$(run_ovh_env FAKE_AUTH_TIME=fail); is "/auth/time failure exits 1" "$?" "1"
```

- [ ] **Step 2: Run.** Expected: new cases fail.
- [ ] **Step 3: Implement.** Hash with `sha1sum`, else `shasum -a 1`. Timestamp = `date +%s` + `OVH_OFFSET`. Headers `X-Ovh-Application`, `X-Ovh-Consumer`, `X-Ovh-Timestamp`, `X-Ovh-Signature`, `Content-Type: application/json` go to `-H @-`. Split the last three bytes of curl's output off as `OVH_STATUS`. Never log `OVH_BODY`.
- [ ] **Step 4: Verify.** Tests, `bash -n`, shellcheck. Also confirm once on the build host that real curl accepts `-H @-` together with `--data-binary` and `-w` (`curl -sS -H @- --data-binary x -w '%{http_code}' https://example.com <<<'X-Test: 1'` prints a body and a code).
- [ ] **Step 5: Commit** `feat: signed OVH API calls with keys off argv`.

### Task 6: OVH run, common paths

**Files:** Modify `updater.sh`, `tests/fake_curl.sh`, `tests/run_tests.sh`

**Interfaces:**
- Consumes: `ovh_call`, `resolve_quorum_ip`, `OVH_SEQ_A`, `OVH_SEQ_B`.
- Produces: `classify_slot SEQ` sets globals `CLASS_<SEQ>` and `STATE_<SEQ>` with `printf -v` and prints nothing (classes: `absent removing ours-current ours-stale open foreign`). `time_left` prints seconds left before the deadline. `wait_rule SEQ ok|absent` returns 1 at the deadline. `create_permit SEQ IP`. `delete_slot SEQ` (a 404 answer returns 0 at once, otherwise waits for absent).
- The fake OVH adds: `GET rule/<seq>` serves `$FAKE_DIR/ovh/rule-<seq>.json` or 404. `POST rule` checks the body, writes the rule as `creationPending` with `source` `<ip>/32` and `destinationPort` `eq 22`. Any `creationPending` rule, POSTed or seeded as a fixture, answers `creationPending` to its first `FAKE_CREATE_POLLS` GETs (default 1, `never` allowed) and `ok` after that. The classify GET counts. For `FAKE_POST_404_POLLS` GETs (default 0) right after a POST it answers 404. `DELETE` sets `removalPending`. Any `removalPending` rule, deleted or seeded, answers `removalPending` to its first `FAKE_DELETE_POLLS` GETs (default 1) and 404 after that. Per-rule GET counters live in `$FAKE_DIR` and reset on every POST or DELETE for that sequence. A DELETE of a `creationPending` rule answers 400, changes nothing and logs `DELETE rule/<n> 400` in `ovh_calls`, as OVH does. `FAKE_ERR="METHOD path CODE[:html|:curl7]"` forces one answer (`:html` serves `<html>canary-body</html>`, `:curl7` exits 7). Calls go to `$FAKE_DIR/ovh_calls` as `METHOD path`, with `seq=<n>` for a POST.

- [ ] **Step 1: Write the failing tests** (IP `203.0.113.7`, sequences `1 5`; "no writes" means no POST or DELETE in `ovh_calls`):

```bash
# fresh, no rules                      -> exit 0, rule-1 ok 203.0.113.7/32, ovh_calls has "POST rule seq=1"
# unchanged, rule-1 ok                 -> exit 0, no writes, log "unchanged, nothing to do"
# rule-1 removed by hand               -> re-created in 1
# IP change, rule-1 ok 198.51.100.22/32 -> "POST rule seq=5" before "DELETE rule/1", rule-1 gone
# rule-1 source "203.0.113.7" (no /32) -> ours-current, no writes
# FAKE_CREATE_POLLS=3                  -> exit 0
# FAKE_POST_404_POLLS=2                -> exit 0 (404 after POST is polled)
# firewall enabled=false | state "pendingApply" | body not JSON | GET 404 (wrong OVH_IP) -> exit 1, no writes
# GET rule/1 -> 500 | 401 | 403 | 429 | 200:html | curl7 -> exit 1 each, no writes, log never holds "canary-body"
# POST -> 409                          -> exit 1, old rule untouched
# DELETE rule/1 -> 404 on an IP change -> counted done, exit 0
# foreign in slot 1: port "eq 80" | tcpOption established | sourcePort set | action deny | protocol udp
#   | fragments true | source 198.51.100.0/24 | source any with OVH_ADOPT_OPEN unset -> exit 1, no writes
# state "error" in slot 1              -> exit 1, nothing deleted
# slot 1 ours-current ok, slot 5 foreign (port "eq 80") -> exit 1, no writes, log names sequence 5
# slot 5 ours-current ok, slot 1 foreign             -> exit 1, no writes
# on the 500 case: hasnt "keys never logged" "$out" "CK-test"
```

- [ ] **Step 2: Run.** Expected: new cases fail.
- [ ] **Step 3: Implement `run_ovh`** for the spec's steps 1, 2, 3, the *absent* and *ours-stale (ok)* branches of step 4, and the *ours-stale* branch of step 5. A *foreign* rule in either slot refuses the run. The POST body is exactly `jq -cn --argjson seq "$seq" --arg src "$ip/32" '{action:"permit",destinationPort:22,protocol:"tcp",sequence:$seq,source:$src}'`: the Task 5 POST vector pins this byte order. A source counts as one address only when it is `is_ipv4` alone or with `/32`.
- [ ] **Step 4: Verify.** Tests (all earlier cases too), `bash -n`, shellcheck.
- [ ] **Step 5: Commit** `feat: OVH mode keeps one live home-IP permit`.

### Task 7: OVH run, interrupted runs, handover and lock

**Files:** Modify `updater.sh`, `tests/run_tests.sh`

**Interfaces:** Consumes Task 6's functions. Produces `with_lock`, taken right after validation.

- [ ] **Step 1: Write the failing tests:**

```bash
# slot 5 ours-current creationPending, slot 1 stale ok -> polls 5, deletes 1, never deletes 5
# both slots stale ok                   -> deletes 1, creates in 1, deletes 5
# slot 1 stale creationPending, slot 5 absent, FAKE_CREATE_POLLS=3 -> creates in 5, then a further "GET rule/1" before "DELETE rule/1" in ovh_calls, and no 400 answered
# slot 1 removing, slot 5 stale, FAKE_DELETE_POLLS=3 -> waits for 1, creates in 1, deletes 5
# slot 1 removing, slot 5 absent        -> creates in 5 at once
# two ours-current                      -> keeps 1, deletes 5
# open in 1, OVH_ADOPT_OPEN=verify      -> creates in 5, keeps 1, log "handover pending: permit for 203.0.113.7/32 is live, open rule kept"
# same, run again                       -> no POST, same log line
# open in 1, permit ok in 5, OVH_ADOPT_OPEN=1 -> deletes 1
# open in 1, slot 5 absent, OVH_ADOPT_OPEN=1  -> creates in 5, waits ok, then deletes 1
# both slots open, OVH_ADOPT_OPEN=verify or 1 -> exit 1, nothing written
# open in 1, stale in 5, OVH_ADOPT_OPEN=verify -> replaces 5, keeps 1
# open in 1, slot 5 removing, OVH_ADOPT_OPEN=1  -> waits for 5, creates in 5, then deletes 1
# OVH_SEQUENCES="5 1", no rules              -> first POST is seq=5
# the Task 3 and Task 5 scaffold assertions now read: "GET rule/1" and "GET rule/5" (spaces case), "GET firewall" (Task 5) in ovh_calls
# lock (holder from the harness section, n=5) on $WORK/ovhstate/ovh-198.51.100.10.lock, OVH_RUN_DEADLINE=2
#   -> exit 1, log names the lock, $CURL_LOG has no resolver or OVH call. Then kill and wait for the holder.
# holder with n=3, OVH_RUN_DEADLINE=10 -> exit 0, and the run took at least 2 s
# deadline: slot 1 stale ok, FAKE_CREATE_POLLS=never, OVH_POLL_INTERVAL=10, OVH_RUN_DEADLINE=2
#   -> exit 1 within 5 s, log names the deadline, no DELETE, rule-1 still present
```

- [ ] **Step 2: Run.** Expected: new cases fail.
- [ ] **Step 3: Implement** the rest of the spec's steps 3 to 5, and remove the two scaffold log lines: pending and removing waits, the pending-before-delete rule inside `delete_slot`, two current rules, `open` under `verify` and `1`, both open refusing. `with_lock` uses `exec 9>"$STATE_DIR/ovh-$OVH_IP.lock"` and `flock -w "$(time_left)" 9`, and fails at once if no time is left.
- [ ] **Step 4: Verify.** Tests, `bash -n`, shellcheck.
- [ ] **Step 5: Commit** `feat: OVH interrupted runs, handover and lock`.

### Task 8: Unit, failure signal wiring and docs (rest of Change 2)

**Files:** Modify `systemd/dynamic-ip-firewall@.service`, `systemd/dynamic-ip-firewall@.timer`, `README.md`, `AGENTS.md`, `setup_env.sh`

- [ ] **Step 1: Units.** Service: add `ExecStopPost=/opt/dynamic-ip-firewall/updater.sh --notify`, `TimeoutStartSec=5min`, `PrivateDevices=true`, `ProtectKernelModules=true`, `RestrictNamespaces=true`, `UMask=0077`, and a comment that env files are `0600 root:root`. Both units: `Description=` and header comments say "firewall rules" and "account or firewall", not GCP only.
- [ ] **Step 2: Docs.**
  - README: env files `0600`. An OVH section covering the env file, the key rights from the spec (with `198.51.100.10`), checking the `%2F32` path form before creating the key, the handover steps, break-glass, and a healthchecks.io check with period 5 minutes and grace 10 minutes. `HEALTHCHECK_URL` for GCP. Note that a missing env file stops the unit before `--notify` can read it, so only the missed-ping alert catches that.
  - AGENTS.md: "What this is", the flow per provider, the invariants (OVH has no cache and creates and deletes, GCP keeps "cache written last"), the env contract, the gotchas (rule states, keys on `-H @-`, `--notify` and `--ovh-sign` first, globals never set inside `$( )`, bash 3.2), the operational model (feature branch and PR), the glossary and the test count.
  - `setup_env.sh`: a commented OVH example.
- [ ] **Step 3: Verify.** Tests, `bash -n`, shellcheck. `systemd-analyze verify` on both units shows no syntax errors. `git grep -nE '([0-9]{1,3}\.){3}[0-9]{1,3}' -- . ':!docs'` shows only documentation addresses and the existing examples.
- [ ] **Step 4: Commit** `feat: healthchecks.io signal, unit hardening and docs`.

### Task 9: Whole-branch review panel

- [ ] Run the review panel on `main...ovh-provider`. Fix critical and warning findings, up to three rounds.

### Task 10: Ship and deploy Change 2 for the GCP instance (each step asks the owner first)

- [ ] Gate: Change 1 has run clean on the host for a day. Push `ovh-provider`, open its PR, merge after the owner approves.
- [ ] Run the spec's "Migration, Change 2" steps 1 and 2, but delete `/var/lib/dynamic-ip-firewall/publicip-<instance>.txt` before the manual run, so the run calls gcloud under the new hardening. Expected: `systemd-analyze verify` passes, the journal shows `updated <rule>` and exit 0, and the GCP check turns green.
- [ ] Failure drill on a throwaway instance, never the live one: `/etc/dynamic-ip-firewall/drill.env` (`0600`) with `PROVIDER=bogus` and a separate drill check URL. `systemctl start dynamic-ip-firewall@drill.service` must fail and turn the drill check red. Then delete the env file and the drill check.
- [ ] Rollback if the green check does not appear: reinstall the Change 1 script and unit from the recorded merge, run `systemctl daemon-reload`, delete the cache file, and run one manual start.

Deploying the OVH instance (key, env file, handover) is the consuming infrastructure's plan. That plan owns the real addresses and the order of its OpenTofu change.
