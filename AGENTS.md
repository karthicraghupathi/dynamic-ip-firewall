# AGENTS.md

Guide for AI agents working in this repo. Canonical source of project context;
`CLAUDE.md` is only a pointer to this file.

## What this is

A single-purpose bash utility that keeps GCP firewall rules pointed at the current
public IP of a host on a dynamic (residential/ISP-assigned) address. It resolves the
host's public IP, compares it to a cached value, and — only when it changed — rewrites
`--source-ranges` on a named set of `gcloud compute firewall-rules` to `<ip>/32`.

There is no application, no build step, no package manager, and no dependency tree.
The whole product is `updater.sh` plus deployment scaffolding.

## Architecture

One script, one linear flow. There are no modules or indirection to trace.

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

### Two invariants worth preserving

**The cache is written last, and only on total success** (`updater.sh:90-92`). A partial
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
| `setup_env.sh` | Hand-edited env stub for manual/cron use. Meant to be `source`d, not executed. |
| `systemd/gcp-firewall-dynamic-ip@.service` | Templated oneshot unit; hardened, runs as `gcpfw`, gets `StateDirectory`. |
| `systemd/gcp-firewall-dynamic-ip@.timer` | Every 5 min, `Persistent=true`, 30 s jitter. |
| `README.md` | User-facing setup: service account, IAM role, gcloud configs, deployment. |
| `.gitignore` | Excludes the cached-IP files (`publicip.txt`, `publicip-*.txt`). |
| `docs/REGISTER.md` | Generated engineering register — see below. |

## Environment contract

Required:

- `CLOUDSDK_ACTIVE_CONFIG_NAME` — gcloud configuration name; selects account + project.
- `FIREWALL_RULES` — space-separated firewall rule names.

Optional:

- `STATE_DIRECTORY` — where the cached IP lives. systemd sets this automatically via
  `StateDirectory=`. Defaults to the script's own directory, preserving pre-systemd behavior.
- `IP_RESOLVERS` — space-separated URLs each returning a bare IPv4 address. Defaults to
  ipify, ifconfig.me, icanhazip, tried in order.

## Commands

There is a test suite but no CI. Nothing runs these automatically, so run them
yourself before committing. All verified working:

```bash
tests/run_tests.sh                       # the suite; 23 assertions, all passing
bash -n updater.sh setup_env.sh          # syntax check
shellcheck updater.sh setup_env.sh tests/run_tests.sh   # all clean as of 2026-09-01
```

On a Linux deployment host:

```bash
systemd-analyze verify systemd/gcp-firewall-dynamic-ip@.service   # not available on macOS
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

Add a test before changing behavior. The suite is fast and needs no credentials.

## Gotchas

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
- **Rules are updated, never created.** A rule named in `FIREWALL_RULES` must already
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
  `/etc/gcp-firewall-dynamic-ip/gcloud` rather than a home directory. Moving it under
  `/root` makes the credentials invisible to the service, and the symptom is a gcloud
  authentication error rather than a permission error.
- **Running as root is a documented alternative**, not a broken configuration. The `User=`
  and `Group=` lines carry a comment saying so. If someone reports the units failing,
  check whether they commented those out and also moved `CLOUDSDK_CONFIG`.

## Operational model

- Single `main` branch, direct commits, no PR workflow or CI in the repo's history.
- Remote: `github.com/karthicraghupathi/gcp-firewall-dynamic-ip`.
- Deployment convention in the units: script at `/opt/gcp-firewall-dynamic-ip/`,
  config and gcloud home at `/etc/gcp-firewall-dynamic-ip/`, state at
  `/var/lib/gcp-firewall-dynamic-ip/`, running as the `gcpfw` user.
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
- **Resolver** — an external HTTP endpoint returning this host's public IP as bare text.
