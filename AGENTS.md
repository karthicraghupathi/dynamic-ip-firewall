# AGENTS.md

Guide for AI agents working in this repo. Canonical source of project context;
`CLAUDE.md` is only a pointer to this file.

## What this is

A single-purpose bash utility that keeps firewall rules pointed at the current public IP
of a host on a dynamic (residential/ISP-assigned) address. `PROVIDER` picks the mode:

- `gcp` (default): resolves the public IP, compares it to a cached value, and, only when
  it changed, rewrites `--source-ranges` on a named set of `gcloud compute firewall-rules`
  to `<ip>/32`.
- `ovh`: keeps one tcp 22 permit from `<ip>/32` on an OVH IP firewall, in two owned rule
  sequences. No cache. It reads the firewall every run.

There is no application, no build step, no package manager, and no dependency tree.
The whole product is `updater.sh` plus deployment scaffolding.

## Architecture

One script, one linear flow per provider. There are no modules or indirection to trace.
`updater.sh --notify` and `--ovh-sign` are dispatched before `PROVIDER` is read or anything is
validated (see Gotchas).

GCP flow:

```
updater.sh
  1. require CLOUDSDK_ACTIVE_CONFIG_NAME + FIREWALL_RULES   (fail fast via ${VAR:?})
  2. resolve_public_ip()  -> try each URL in IP_RESOLVERS in order
       └─ is_ipv4()       -> reject anything that is not a strict dotted-quad
  3. compare against $STATE_DIR/publicip-$CLOUDSDK_ACTIVE_CONFIG_NAME.txt
       └─ exact whole-line match; identical -> exit 0, no API calls
  4. for each rule in FIREWALL_RULES: gcloud compute firewall-rules update
  5. write the cache ONLY if every rule succeeded
```

OVH flow (`run_ovh`):

```
updater.sh
  1. validate_ovh_env     every variable checked before any API call
  2. with_lock            flock on $STATE_DIRECTORY/ovh-<OVH_IP>.lock, waits within the deadline
  3. resolve_quorum_ip    two different resolvers must agree on a public IPv4
  4. ovh_time_offset      GET /auth/time, so a skewed clock still signs
  5. firewall GET         must be enabled with state ok, else touch nothing
  6. classify_slot x2     OVH_SEQUENCES: absent removing ours-current ours-stale open foreign
  7. create the permit    first absent slot, else removing, else stale. Poll to ok
  8. other slot           delete a stale or duplicate rule only after a permit is ok
  9. --notify (ExecStopPost) pings HEALTHCHECK_URL, or /fail, after every run
```

### Invariants worth preserving

**OVH mode has no cache and creates and deletes rules.** The firewall is the source of
truth, so a missing permit comes back without an IP change. A slot is deleted only when a
permit for the current IP is `ok`, or when the slot is *ours-stale* and holds nothing the
current IP could use. A foreign rule in an owned sequence, a firewall that is not
`enabled` with state `ok`, or any unreadable answer aborts with no writes. Never
touch a sequence outside `OVH_SEQUENCES`.

**GCP: the cache is written last, and only on total success** (the cache write at the end of `run_gcp`). A partial
or failed run leaves the cache untouched so the next invocation retries. Moving the
cache write earlier — or writing it per-rule — would silently strand rules on a stale IP.

**The script never mutates global gcloud state.** `gcloud` honors
`CLOUDSDK_ACTIVE_CONFIG_NAME` per-process, so the script reads it as an environment
variable and never calls `gcloud config configurations activate`. That is what makes it
safe to run several instances concurrently against different GCP accounts. An earlier
version did call `activate`; do not reintroduce it.

### Multi-account model

Everything is keyed on the gcloud configuration name:

- the config name selects the account and project (`CLOUDSDK_ACTIVE_CONFIG_NAME`),
- the cache file is named per config (`publicip-<config>.txt`), so accounts cannot
  clobber each other's state,
- the systemd units are templates (`@.service` / `@.timer`) whose instance name `%i`
  *is* the config name.

To add an account you add a config, an env file, and enable one more timer instance.
No code change.

## Key files

| Path | Role |
|---|---|
| `updater.sh` | The entire program. Everything else is deployment or docs. |
| `tests/fake_curl.sh` | A curl replacement with a fake OVH API and resolvers. Copied to `$WORK/ovhbin/curl` by the tests. Never sourced. |
| `setup_env.sh` | Hand-edited env stub for manual/cron use, GCP only. Meant to be `source`d, not executed. OVH mode runs only through the unit. |
| `systemd/dynamic-ip-firewall@.service` | Templated oneshot unit, hardened, runs as `gcpfw`, gets `StateDirectory`, `TimeoutStartSec=5min` and `ExecStopPost` running `--notify`. |
| `systemd/dynamic-ip-firewall@.timer` | Every 5 min, `Persistent=true`, 30 s jitter. |
| `README.md` | User-facing setup: OVH mode and key rights, service account, IAM role, gcloud configs, deployment. |
| `docs/plans/` | The build plans, one per phase. |
| `docs/specs/` | The design spec for OVH mode and the rename. Read it before changing OVH behavior. |
| `.gitignore` | Excludes the cached-IP files (`publicip.txt`, `publicip-*.txt`) and the OVH lock (`ovh-*.lock`). |
| `docs/REGISTER.md` | Generated engineering register — see below. |

## Environment contract

Env files live in `/etc/dynamic-ip-firewall/<instance>.env`, mode `0600 root:root`.

All providers:

- `PROVIDER`: `gcp` (default) or `ovh`. Anything else exits non-zero.
- `HEALTHCHECK_URL`: https ping URL for `--notify`. Required in OVH mode, optional for GCP.

Required for GCP:

- `CLOUDSDK_ACTIVE_CONFIG_NAME` — gcloud configuration name; selects account + project.
- `FIREWALL_RULES` — space-separated firewall rule names.

Optional:

- `STATE_DIRECTORY` — where the GCP cached IP and the OVH lock file live. systemd sets this automatically via
  `StateDirectory=`. Defaults to the script's own directory, preserving pre-systemd behavior.
- `IP_RESOLVERS` — space-separated URLs each returning a bare IPv4 address. Defaults to
  ipify, ifconfig.me, icanhazip, tried in order. GCP takes the first valid answer. OVH
  needs two different URLs to agree on a public address.

Required for OVH:

- `OVH_APPLICATION_KEY`, `OVH_APPLICATION_SECRET`, `OVH_CONSUMER_KEY`: no newlines. Never logged, never in argv.
- `OVH_IP`: the protected IPv4 address.
- `OVH_SEQUENCES`: exactly two different integers 0 to 18, no leading zeros, read with `read -r -a`.

Optional for OVH:

- `OVH_ADOPT_OPEN`: unset, `verify` or `1`. Handover of an open rule (README).
- `OVH_RUN_DEADLINE` (default 240, 1 to 270) and `OVH_POLL_INTERVAL` (default 5, 0 for tests only),
  whole seconds.
- `OVH_API_BASE`: default `https://api.us.ovhcloud.com/1.0`.

The port is fixed at 22. `CLOUDSDK_ACTIVE_CONFIG_NAME` and `FIREWALL_RULES` are not read in OVH mode.

## Commands

There is a test suite but no CI. Nothing runs these automatically, so run them
yourself before committing. All verified working:

```bash
tests/run_tests.sh                       # the suite; 371 assertions, all passing as of 2026-12-19, needs jq and flock
bash -n updater.sh setup_env.sh          # syntax check
shellcheck updater.sh setup_env.sh tests/*.sh   # all clean as of 2026-12-19
```

On a Linux deployment host:

```bash
systemd-analyze verify systemd/dynamic-ip-firewall@.service   # not available on macOS
```

### Testing updater.sh without touching real GCP

`tests/run_tests.sh` is the suite. The script shells out to `gcloud`, so the tests put a
stub `gcloud` earlier on `PATH` and drive the resolver from `file://` fixtures. That gives
full end-to-end coverage with no API calls and no mocking framework. The stub answers
`describe` with a direction derived from the rule name, so naming a rule `*egress*` in a
test exercises the egress path.

Coverage: direction-aware flag selection for ingress, egress, and mixed rule sets; a rule
whose direction cannot be read; a fresh run; an unchanged IP making zero `gcloud` calls;
resolver fallback; total resolver failure; a failing `gcloud`; and timestamped log output.
Every case asserts on the cache too, since "did not write the cache" is the invariant that
makes a failed run retry.

The OVH cases put `tests/fake_curl.sh` first on `PATH` as `curl`. It serves the resolvers
(`https://resolver-N.test/`), the ping host (`hc.test`) and a fake OVH API, and logs argv and
stdin so tests can assert that keys never reach argv. `run_ovh_env` runs the updater with
defaults and the caller's overrides. Every failing case also asserts the log names the reason.
The OVH cases cover validation, resolver quorum, rule classification and every state, create
and delete order, deadlines, the lock, HTTP errors, handover and `--notify`. `--ovh-sign`
checks the signature against a vector computed outside the script.

Add a test before changing behavior. The suite is fast and needs no credentials.

## Gotchas

- **Rule states.** An OVH rule is `ok`, `creationPending` or `removalPending`. A new rule is
  live only at `ok`. OVH refuses to delete a pending rule, so poll it to `ok` first. A 404 right
  after a POST means "not visible yet". Any other state aborts, deleting nothing. While a new
  permit is awaited, anything but our pending permit or a 404 aborts. A pending rule that goes
  before its delete counts as deleted, and one that turns foreign aborts. Any 2xx answer to a
  POST or DELETE is success.
- **Deadline.** No resolver call, POST, DELETE or `/auth/time` call starts after `OVH_RUN_DEADLINE`. Each
  resolver and OVH call's curl timeouts are capped by the time left, never below 1 s.
- **OVH keys go to curl on `-H @-`, never argv.** The ping URL goes on `-K -`. Response bodies
  are never logged. Never add `-L` or `-f` to an OVH call: `-f` hides the HTTP code.
- **`--notify` and `--ovh-sign` are dispatched before `PROVIDER` is read or anything is
  validated**, so a broken env file still produces a `/fail` ping. `--notify` never
  calls `die` and always exits 0. `--ovh-sign` is test-only.
- **`ovh_call` and `classify_slot` set globals** (`OVH_STATUS`, `OVH_BODY`, `CLASS_<n>`,
  `STATE_<n>`). Never call them inside `$( )`, or the globals are lost with the subshell.
- **bash 3.2.** The owner runs the tests on macOS. No `declare -A`, no `{fd}` redirections.
  The lock uses fixed fd 9.
- **A missing env file stops the unit before `ExecStopPost`**, so no ping is sent. Only the
  healthchecks.io missed-ping alert catches it.
- **`OVH_SEQUENCES` order is the slot choice.** The permit goes in the first slot in order that is
  absent, else removing, else stale. Of two current rules the first is kept. Step 6 also deletes an open
  rule when `OVH_ADOPT_OPEN=1`, after the permit is live.
- **Public repo.** Docs, tests and examples use only `198.51.100.0/24`, `203.0.113.0/24`,
  `2001:db8::/32` and `*.test` names.
- **`log()` must not go back to `date -Is`.** That short form is GNU-only; on macOS/BSD it
  fails and leaves every log line unprefixed, and `set -e` does not catch it because the
  failure happens inside a `$( )` in a `printf` argument. The explicit
  `date +%Y-%m-%dT%H:%M:%S%z` is deliberate. (Fixed 2026-09-01.)
- **`FIREWALL_RULES` is word-split deliberately.** Rule names cannot contain spaces
  (GCP disallows it), so the unquoted `for rule in $FIREWALL_RULES` is intentional, not
  an oversight. Same for `IP_RESOLVERS`.
- **The IP comparison is a whole-line match, not `grep`.** The original used
  `grep "$PUBLIC_IP"`, which treats `1.2.3.4` as unchanged when the cache holds
  `1.2.3.45`. Do not regress this to a substring test.
- **`is_ipv4` rejects leading zeros** (`010.1.1.1`) on purpose — they are ambiguous
  octal, and the `10#` prefix in the range check exists so `08` is not an invalid octal
  literal. It accepts `0.0.0.0` and `255.255.255.255`; it is a format check, not a
  routability check.
- **GCP rules are updated, never created.** A rule named in `FIREWALL_RULES` must already
  exist in the project, and the range is *replaced* wholesale — any other ranges on that
  rule are discarded. Use rules dedicated to this purpose.
- **Ingress and egress take different flags.** Ingress rules carry `sourceRanges`, egress
  rules carry `destinationRanges`, and gcloud rejects the wrong one. `range_flag_for()`
  reads the direction per rule via `describe`, so `FIREWALL_RULES` can mix both. This
  costs one extra API call per rule, but only on runs where the IP actually changed.
  Reading the direction requires `compute.firewalls.get`, which the documented IAM role
  already grants.
- **The service unit has no `[Install]` section** by design: enable the timer instance,
  not the service.
- **`ProtectHome=true` hides `/root`, not just `/home`.** It also hides `/run/user`, and it
  applies even when the service runs as root. This is why `CLOUDSDK_CONFIG` points at
  `/etc/dynamic-ip-firewall/gcloud` rather than a home directory. Moving it under
  `/root` makes the credentials invisible to the service, and the symptom is a gcloud
  authentication error rather than a permission error.
- **Running as root is a documented alternative**, not a broken configuration. The `User=`
  and `Group=` lines carry a comment saying so. If someone reports the units failing,
  check whether they commented those out and also moved `CLOUDSDK_CONFIG`.

## Operational model

- Work happens on a feature branch (OVH mode: `ovh-provider`) and lands by pull request. There is no CI.
- Pushing a branch or tag, and every step on a real host, asks the owner first.
- Remote: `github.com/karthicraghupathi/dynamic-ip-firewall`.
- Deployment convention in the units: script at `/opt/dynamic-ip-firewall/`,
  config and gcloud home at `/etc/dynamic-ip-firewall/`, state at
  `/var/lib/dynamic-ip-firewall/`, running as the `gcpfw` user.
- `README.md` is uppercase (renamed 2026-09-01); `license.txt` is still lowercase. On the
  case-insensitive macOS filesystem a case-only rename needs a temporary name in between
  (`git mv a a.tmp && git mv a.tmp A`), or the index keeps the old casing.
- Secrets: the GCP service-account JSON key never belongs in this repo. It lives under
  `CLOUDSDK_CONFIG` on the deployment host.

## Engineering register

`docs/REGISTER.md` tracks review findings across sessions. It is **generated** from the
issue tracker by `~/.config/dotagents/src/register/build_register.py`; the region between
the `BEGIN GENERATED` / `END GENERATED` markers is rewritten on every run and must not be
hand-edited. The `## Unfiled` section is hand-written and is where findings are captured
before they become issues.

## Glossary

- **gcloud configuration** — a named bundle of gcloud settings (account, project,
  region). Selected per-process here via `CLOUDSDK_ACTIVE_CONFIG_NAME`. One configuration
  per GCP account is the unit of multi-tenancy in this repo.
- **Firewall rule** — a named GCP VPC firewall rule. This tool only rewrites the
  `sourceRanges` field of rules that already exist.
- **State/cache file** — `publicip-<config>.txt`, holding the last IP that was
  *successfully* applied to every rule. Its absence or staleness only costs a redundant
  update; it is a no-op optimization, not a source of truth.
- **Owned sequence**: one of the two OVH rule sequences in `OVH_SEQUENCES`. The tool reads,
  creates and deletes rules there and nowhere else.
- **Slot class**: what `classify_slot` finds in an owned sequence: absent, removing,
  ours-current, ours-stale, open (source `any`, only with `OVH_ADOPT_OPEN`) or foreign.
- **Handover**: moving an existing open SSH rule under the tool with `OVH_ADOPT_OPEN`.
- **Resolver** — an external HTTP endpoint returning this host's public IP as bare text.
