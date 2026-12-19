# OVH provider and rename to dynamic-ip-firewall

Date: 2026-12-19. Status: approved by the owner 2026-12-19, after review panel rounds 1 to 3.

This repo is public. The design uses documentation addresses (`198.51.100.10` for a protected server, `203.0.113.7` for a home IP) and generic instance names. Deployment specifics stay in the private repos that consume the tool.

## Intent

This tool lets the owner reach their own servers over SSH from a home connection whose IPv4 address changes. Today it only knows GCP. The owner is moving an OVH VPS to the same model: SSH on port 22, allowed only from the home IP at the provider's edge firewall, with fail2ban on the host. So the tool gains an OVH mode, and the repo is renamed `dynamic-ip-firewall` (done 2026-12-19) because it is no longer GCP-only.

## Goals

- One updater, one timer per instance, two providers: GCP (behavior unchanged) and OVH.
- OVH mode keeps one tcp 22 permit from `<home IP>/32` on an OVH IP firewall, follows the home IP, and re-creates the permit if it goes missing.
- An update never removes a permit for the current home IP, and never removes a still-useful old permit before the new one is live.
- The repo, units, paths and docs carry the new name.

## Non-goals

- Other providers.
- IPv6. The OVH edge firewall filters IPv4 only. The consuming host keeps port 22 closed on IPv6 in its own firewall.
- Any change to how GCP rules are updated.
- Creating or changing the OVH firewall itself or any rule outside the two owned sequences.
- Renaming the service user. `gcpfw` stays (cut in round 1 as risk with no function).

## Anti-goals

- A key that can delete, or a code path that touches, any rule outside the two owned sequences.
- A run that deletes a rule while it cannot see the true state of the firewall.
- Breaking the running GCP instance during the rename.

## Constraints

- OVH IP firewall rules cannot be edited. A change is a create plus a delete. Rules are addressed by sequence (0 to 19) at `/ip/{ip}%2F32/firewall/{ip}/rule/{sequence}`. Creation and deletion are asynchronous: a new rule starts in `creationPending` and is live only at `ok`, and a deleted rule sits in `removalPending` until a GET returns 404. The firewall itself reports `enabled` and `state`.
- Rule shape as the API returns it: `{"sequence":5,"action":"permit","protocol":"tcp","source":"any","destinationPort":"eq 22","sourcePort":null,"tcpOption":null,"fragments":false,"state":"ok",...}`. The `source` of a /32 rule may read back as `203.0.113.7/32` or as `203.0.113.7`. Both are accepted. The list endpoint returns bare sequence numbers.
- OVH applies rules in sequence order. A rule `ok` at sequence 5 does not help if a lower sequence denies the traffic. The consumer must place the owned sequences below any rule that could match tcp 22 from the home IP. `ok` means the rule exists, not that SSH works.
- The OVH firewall is stateless. Live SSH sessions survive a swap only if the consumer keeps a `tcp established` permit, which is the consumer's job.
- OVH US API base `https://api.us.ovhcloud.com/1.0`, overridable with `OVH_API_BASE`. Requests are signed: `"$1$" + sha1_hex(AS+"+"+CK+"+"+METHOD+"+"+URL+"+"+BODY+"+"+TIMESTAMP)`. The URL is signed byte for byte as sent, including `%2F32`.
- Runtime: bash, curl, coreutils, plus `jq` and `flock` in OVH mode. Both ship with Ubuntu. Hashing uses `sha1sum`, with `shasum` as the fallback. Tests run on Linux. On macOS they need `flock` from Homebrew.
- After an IP change, access returns within one timer tick (up to 5 minutes and 30 s of jitter) plus OVH's creation time. A permit for the old IP is useless after the change, so make-before-break protects against failed updates, not against that window.

## Approaches

1. **Add an OVH mode to this repo (picked by the owner).** Reuses the timer, resolver, IP check and hardened unit.
2. A new updater in the consuming infrastructure repo. Rejected: the tool is the owner's personal tool.
3. Hand-installed code from a runbook. Rejected for the same reason.

## Design

Two changes, landed and deployed in this order, so a bug in the new provider cannot break the running GCP instance during the rename.

### Change 1: rename only

- Units become `dynamic-ip-firewall@.service` and `.timer`. Paths become `/opt/dynamic-ip-firewall/`, `/etc/dynamic-ip-firewall/` and `/var/lib/dynamic-ip-firewall/`. `CLOUDSDK_CONFIG` becomes `/etc/dynamic-ip-firewall/gcloud`. The user stays `gcpfw`.
- `ReadWritePaths=-/etc/dynamic-ip-firewall/gcloud` (the `-` lets an OVH-only host start without that directory).
- The unchanged-IP path logs one line ("unchanged, nothing to do") so a run can be confirmed in the journal.
- Sweep every old name: README, AGENTS.md (invariants, env contract, key files, line references, test count, remote), `setup_env.sh`, unit comments, `Documentation=` URLs, tests. A grep for `gcp-firewall-dynamic-ip` outside `docs/specs/` and the migration notes returns nothing at the end.
- Nothing else changes. Hardening, timeouts and the failure signal come in Change 2, after the rename has run clean.

### Change 2: OVH mode, failure signal and hardening

**Provider selection.** Optional `PROVIDER`, `gcp` (default) or `ovh`. Any other value exits non-zero. The `CLOUDSDK_ACTIVE_CONFIG_NAME` and `FIREWALL_RULES` checks move behind `PROVIDER=gcp`. GCP keeps its current flow exactly, cache and all. OVH mode has no cache: it reads the firewall on every run, because the firewall is the source of truth and a missing permit must come back without an IP change.

**Resolver trust (OVH mode).** OVH mode deletes the old permit on the strength of the IP, so one wrong answer is costly. It asks the resolvers in order, each with `-4` and `--proto =https`, and stops at the first two distinct resolver URLs that return the same public IPv4. If no two agree, the run exits non-zero and changes nothing. Non-public answers are discarded (0/8, 10/8, 100.64/10, 127/8, 169.254/16, 172.16/12, 192.168/16, 224/4 and above). GCP mode keeps first-answer-wins, with `-4` added because `is_ipv4` already rejects IPv6 answers.

**Environment** in `/etc/dynamic-ip-firewall/<instance>.env`, mode `0600 root:root` (systemd reads it as root before dropping to `gcpfw`):

- `PROVIDER=ovh`
- `OVH_APPLICATION_KEY`, `OVH_APPLICATION_SECRET`, `OVH_CONSUMER_KEY`
- `OVH_IP`, the protected IPv4. Must pass `is_ipv4`.
- `OVH_SEQUENCES`, exactly two distinct integers in 0 to 18 with no leading zeros.
- `HEALTHCHECK_URL`, required in OVH mode (silence there means a lockout later). Optional in GCP mode.
- `OVH_ADOPT_OPEN`, unset, `verify` or `1`. Any other value exits non-zero. Used only during handover (below).

The port is fixed at 22. Every check happens before any API call. Runs are started only through systemd (`systemctl start dynamic-ip-firewall@<instance>.service`), never by running the script as root, so the state directory and lock stay owned by `gcpfw`.

**Calls.** Every OVH call uses `--proto =https`, `--max-redirs 0`, `--connect-timeout` 10 s and `--max-time` 20 s (each capped at the time left before the deadline), and `-w '%{http_code}'`, and never `-L`. Headers, including the keys, go to curl on stdin (`-H @-`), so keys are never in argv or on disk. Response bodies are never logged. The server time offset is read once per run from `/auth/time`, and each request's timestamp is local time plus that offset. Status codes: 200 means present, 404 means absent, anything else (or a curl failure or unparseable JSON) aborts the run with no further writes. A POST or DELETE succeeds on any 2xx answer. A DELETE answering 404 counts as done. A POST that is refused aborts.

**Deadline.** One run has one deadline, `OVH_RUN_DEADLINE`, default 240 s, counted from script start. Every poll waits at most the time left, at a 5 s interval (`OVH_POLL_INTERVAL`, overridable for tests). No POST or DELETE starts once the deadline has passed. Passing the deadline exits non-zero with a clear log line. `OVH_RUN_DEADLINE` may not exceed 270 s, so the unit's `TimeoutStartSec=5min` sits above it.

**Lock.** The OVH run takes `flock -w` on `ovh-<OVH_IP>.lock` in the state directory, waiting at most the time left before the deadline. Keying on the IP serializes two instances that point at the same firewall. systemd never runs one instance twice at once, so contention means a second instance on the same IP, which then runs after the first. A lock wait that reaches the deadline exits non-zero, so its check reports failure, never a false success.

**Classifying the two owned sequences.** Each is one of:

- *absent*: 404
- *removing*: `removalPending`
- *ours-current*: tcp permit, `destinationPort` `eq 22`, `source` the current IP (with or without `/32`), no `sourcePort`, no `tcpOption`, `fragments` false
- *ours-stale*: the same shape with a different single-address source
- *open*: the same shape with `source` `any`. Allowed only when `OVH_ADOPT_OPEN` is `verify` or `1`. Otherwise it is foreign.
- *foreign*: anything else. The run refuses and exits non-zero, touching nothing.

A rule's state is `ok`, `creationPending` or `removalPending`. Any other state aborts the run, deleting nothing.

**The run:**

1. Read the firewall. If it is not `enabled` with state `ok`, exit non-zero and touch nothing.
2. Classify both owned sequences.
3. If one is *ours-current*: if it is `creationPending`, poll it until `ok`. Go to step 5.
4. Otherwise, find a slot for the new permit:
   - an *absent* slot, used at once;
   - else a *removing* slot, polled until absent;
   - else an *ours-stale* slot (never *open*). If it is `creationPending`, poll it to `ok` first, because OVH refuses to delete a pending rule. Delete it and poll until absent.
   - If none of these exists (for example both slots *open*), refuse and exit non-zero, deleting nothing.

   Create the permit there (body: `sequence`, `action` permit, `protocol` tcp, `destinationPort` 22, `source` `<ip>/32`). Poll until `ok`. A 404 right after the POST means "not visible yet" and is polled, not treated as absent.
5. Only once an *ours-current* rule is `ok`, handle the other slot. Any delete, here as in step 4, first polls a `creationPending` rule to `ok`, then deletes it and polls until absent:
   - *ours-stale*, or a second *ours-current*: delete it and poll until absent.
   - *open*: delete it only when `OVH_ADOPT_OPEN=1`. With `verify`, leave it and log "handover pending: permit for <ip>/32 is live, open rule kept".
6. Log what changed, or "unchanged".

A slot is deleted only when a live permit for the current IP exists, or, in step 4, when it is *ours-stale*. An *ours-stale* rule cannot permit the current IP, so its loss takes away no access the current IP has.

**Handover.** This is how a consumer moves an existing open SSH rule under the tool. While the open rule exists, a working SSH login proves nothing about the new permit, so the proof is the source address.

1. The consumer puts the open rule in one owned sequence. Set `OVH_ADOPT_OPEN=verify` and start the timer. Runs create the home-IP permit and keep the open rule.
2. The owner logs in from the machine they really SSH from and compares the session's source address on the server (`echo $SSH_CONNECTION`) with the permit's address in the log. If they differ, stop: the updater host and the SSH client leave through different IPs.
3. With that session still open, which the consumer's `tcp established` permit keeps alive, set `OVH_ADOPT_OPEN=1`. The next run deletes the open rule.
4. Open a second, new SSH login. If it fails, the first session is the way back. Re-add the open rule from it, or use the break-glass below.
5. Unset `OVH_ADOPT_OPEN`.

**Failure visibility.** A failed run otherwise only reaches the journal, and the owner would learn of it at the next IP change, as a lockout. Healthchecks.io alerts when a ping reports failure, and also when pings stop, which covers a dead timer or host.

- `--notify` is dispatched first in the script. It reads only `HEALTHCHECK_URL` and `SERVICE_RESULT`, does no other validation, and never calls `die`, so a broken env file still produces a `/fail` ping.
- The unit gets `ExecStopPost=/opt/dynamic-ip-firewall/updater.sh --notify`. systemd runs it after every run, success or failure, as the same user with the same env file, and passes `SERVICE_RESULT`. `--notify` pings `HEALTHCHECK_URL` when `SERVICE_RESULT=success`, and `HEALTHCHECK_URL/fail` otherwise (a trailing slash is stripped first). This needs no second unit and no second script.
- The URL goes to curl on stdin (`curl -K -`), because the ping URL is itself the credential. `--max-time 10`. `--notify` always exits 0.
- With `HEALTHCHECK_URL` unset (GCP only), nothing is pinged.
- Alert routing (email, ntfy and others) is set in healthchecks.io, not in this tool. Each instance has its own check, period 5 minutes, grace 10 minutes.

**Hardening** added to the unit: `TimeoutStartSec=5min`, `PrivateDevices=true`, `ProtectKernelModules=true`, `RestrictNamespaces=true`, `UMask=0077`. Checked with `systemd-analyze verify` and one real run of each instance.

**Docs.** AGENTS.md, README and `setup_env.sh` are updated in the same change: the flow per provider, the invariants (OVH has no cache and creates and deletes rules, GCP keeps "cache written last"), the env contract, gotchas, glossary and test count.

**Break-glass.** If the tool cannot restore access, the owner adds a permit in the OVH control panel (Network, Edge Network Firewall) from any browser, or uses the VPS's KVM console. The consumer's runbook records this.

### The OVH key (created by the owner)

A classic OVH application key, consumer key with no expiry, with exactly these rights (shown for `198.51.100.10` and sequences 1 and 5):

- `GET /ip/198.51.100.10%2F32/firewall/198.51.100.10` (firewall state)
- `GET /ip/198.51.100.10%2F32/firewall/198.51.100.10/rule/1` and `.../rule/5`
- `DELETE .../rule/1` and `.../rule/5`
- `POST /ip/198.51.100.10%2F32/firewall/198.51.100.10/rule`

`/auth/time` needs no right. A leaked key cannot delete the deny rule, cannot disable the firewall, and cannot touch another IP. It can still POST new rules at any free sequence, including a broad permit. OVH cannot scope a POST by its body, so this residual risk is accepted, with key-only SSH and fail2ban behind it and the key kept in a `0600 root` file. Before the owner creates the key, the exact path form OVH accepts in access rules is checked (`%2F32` against `/32`).

### Migration on the deployment host (each step asks the owner first)

Change 1:

1. Stop and disable the old timer. Copy `/etc/gcp-firewall-dynamic-ip` to `/etc/dynamic-ip-firewall` keeping owner and mode. Check that no gcloud config file holds an absolute path to the old directory. Do not copy the cache.
2. Install the new script and units, `systemctl daemon-reload`, start one run of `dynamic-ip-firewall@<gcp instance>.service`. With no cache it does a real, idempotent update of the GCP rules to the same IP, which proves credentials, paths and sandbox together. Then enable the new timer.
3. Rollback before step 4: disable the new timer, re-enable the old one. The old files are untouched until then.
4. After a day of clean runs, remove the old units and directories.

Change 2:

1. Create the healthchecks.io checks. Add `HEALTHCHECK_URL` to the GCP env file.
2. Install the new script and unit, `systemctl daemon-reload`, start one run of the GCP instance. Check the journal and that the check turned green. Rollback: reinstall the Change 1 script and unit.
3. Write the OVH env file with `OVH_ADOPT_OPEN=verify`, then follow the handover.

## Done when

- `tests/run_tests.sh` passes. Existing GCP cases pass unchanged. A stub `curl` on PATH serves every URL from fixtures, both resolvers and OVH, and records argv and stdin. Tests assert `-4` and `--proto =https` are present on OVH-mode resolver calls. Tests use the real `flock`. New cases:
  - validation: unknown `PROVIDER`, bad `OVH_IP`, `OVH_SEQUENCES` duplicate, wrong count, out of range, leading zero, bad `OVH_ADOPT_OPEN`, OVH without `HEALTHCHECK_URL`, OVH env without `FIREWALL_RULES` starts
  - resolvers: first two agree, first disagrees and the next two agree, no pair agrees, a non-public answer, an IPv6 answer, all fail
  - firewall disabled or not `ok`
  - fresh create, pending then `ok` over several polls, 404 right after the POST, deadline passed (nothing deleted)
  - unchanged with permit `ok` (no write), unchanged with permit missing (re-created)
  - IP change: create, then delete the stale rule, in that order
  - pending *ours-current* from an interrupted run is polled, never deleted
  - both slots stale, a stale rule still pending, one slot *removing*, two *ours-current*, an unknown state
  - `/32` source read back with and without the suffix
  - non-404 errors (401, 403, 500, curl failure, HTML body) abort with no writes
  - POST refused, DELETE answering 404
  - foreign rule in an owned slot (another port, `tcpOption` set, a `sourcePort`, a deny) refuses
  - `open`: refused when unset, kept with `verify` (and the "handover pending" line logged), deleted with `1`, both slots `open` refuses
  - lock held by a second instance on the same IP: waits, then runs. Lock wait reaching the deadline: exit non-zero, no API call
  - a stale rule still pending in one slot while the new permit goes to the other: polled to `ok` before the step 5 delete
  - `--notify`: runs even with an invalid env (`PROVIDER=bogus`) and pings `/fail`, success ping, `/fail` ping, trailing slash, unset URL does nothing, URL never in argv, a failing curl still exits 0
  - signing matches a pinned vector produced by an independent implementation, with a `%2F32` path and a body
  - keys never appear in argv or logs
- `bash -n` and `shellcheck` clean, run wherever shellcheck is installed. `systemd-analyze verify` passes on the deployment host.
- Live: the GCP instance runs cleanly after each change, its check is green, and the OVH instance completes the handover with the source-address check.

## Left to the builder

- Function layout. Everything stays in `updater.sh`, a single installable file, including `--notify`.
- How the curl stub fakes the OVH API.

## Calls made in review (for the owner to check)

- The service user stays `gcpfw`. The rename ships as its own change before OVH mode.
- OVH mode has no cache and reads the firewall every run.
- OVH mode needs two agreeing resolvers and a public address.
- The port is fixed at 22.
- Key rights are per sequence, with no list GET and no wildcard.
- No deployment-specific IPs or host names in this public repo.
- Failure signal is healthchecks.io (owner's choice B), pinged from `ExecStopPost=`. Alert routing lives in healthchecks.io.
- Change 1 is the rename only. Hardening and the timeout move to Change 2.
- The handover is proven by comparing the SSH session's source address with the permit, not by a working login.
- `HEALTHCHECK_URL` is required in OVH mode.
- The lock is keyed on `OVH_IP` and waits within the deadline.
- `CapabilityBoundingSet=` is left out, so the documented run-as-root option keeps working.
