# dynamic-ip-firewall

Renamed from gcp-firewall-dynamic-ip.

A small script that keeps firewall rules pointed at your current public IP, for hosts
on a dynamic (ISP-assigned) address. It supports two providers: GCP firewall rules (the
default) and an OVH IP firewall (see [OVH mode](#ovh-mode)).

In GCP mode it resolves this host's public IP, compares it against a cached value, and, only when the
IP has actually changed, rewrites `--source-ranges` on the firewall rules you name to
`<your-ip>/32`. When nothing changed it makes no API calls at all.

Supports multiple GCP accounts side by side: each gets its own gcloud configuration, its
own rule list, and its own cached-IP file.

## How it works

This section is GCP mode.

```
1. Resolve public IP        try each URL in IP_RESOLVERS until one returns a valid IPv4
2. Compare to cache         same as last successful run? exit 0, do nothing
3. Read each rule           direction decides --source-ranges or --destination-ranges
4. Update each rule         gcloud compute firewall-rules update <rule> <flag>=<ip>/32
5. Write cache              only after EVERY rule succeeded
```

Step 5 is deliberate: if any rule fails, the cache is left untouched so the next run
retries rather than recording a partial update as done.

> [!IMPORTANT]
> The script **updates existing rules; it never creates them.** Every rule you name must
> already exist, and its range is **replaced wholesale** — any other ranges on that rule
> are discarded. Point this at firewall rules dedicated to the purpose.

Both directions are supported. Ingress rules have `sourceRanges` and egress rules have
`destinationRanges`, so the script reads each rule's direction and passes the matching
flag. You can mix both in `FIREWALL_RULES` without labelling them.

## OVH mode

`PROVIDER=ovh` keeps one tcp port 22 permit from `<your-ip>/32` on an OVH IP firewall. It is for a server that allows SSH only from your home IP at the OVH edge firewall, with key-only SSH and fail2ban on the host. The examples use `198.51.100.10` for the protected server and `203.0.113.7` for your home IP.

OVH mode has no cache. It reads the firewall on every run, so a permit that goes missing comes back without an IP change. It needs `jq` and `flock` as well as `curl`.

```
1. Validate and lock        check every variable, then take a lock per OVH_IP
2. Resolve public IP        two different resolvers must agree on a public IPv4
3. Read the firewall        it must be enabled with state ok, else touch nothing
4. Classify both slots      the two sequences in OVH_SEQUENCES: absent, removing, ours-current,
                            ours-stale, open or foreign
5. Make the permit live     create it in a free or stale slot and poll until it is ok
6. Clean up the other slot  delete a stale or duplicate rule once the permit is ok.
                            With OVH_ADOPT_OPEN=1 it also deletes an open rule then
```

OVH rules cannot be edited, so a change is a create plus a delete. When a slot is free (absent or being removed), the new permit goes live before the old rule is deleted. When no slot is free, the stale permit is deleted first and the new one is created in its place. That happens when both slots hold stale permits, or one holds an open rule and the other a stale permit. It costs no access, because a stale permit does not admit your new IP. A rule in either owned sequence that this tool did not make (another port, a deny, a `sourcePort`, a `tcpOption`) is *foreign*. The run refuses and exits non-zero without touching anything. The same happens when the firewall is off or not `ok`, when OVH answers anything unexpected (including 429), or when no two resolvers agree.

Creation and deletion are asynchronous. A run polls every `OVH_POLL_INTERVAL` seconds and gives up at `OVH_RUN_DEADLINE` seconds from its start, exiting non-zero. An interrupted run is safe: the next run polls a pending permit until it is ok. It never deletes a pending permit for the current IP. A pending stale permit is polled to ok and then deleted.

> [!IMPORTANT]
> OVH applies rules in sequence order. Put the two owned sequences below any rule that could match tcp 22 from your IP. A permit that is `ok` only means the rule exists, not that SSH works. The firewall is stateless, so keep a `tcp established` permit if live sessions must survive a swap. That rule is yours, not this tool's.

### OVH env file

Create `/etc/dynamic-ip-firewall/<instance>.env`, mode `0600`, owner `root:root`. It holds credentials. systemd reads it as root before it drops to the service user.

```bash
sudo install -m 0600 -o root -g root /dev/null /etc/dynamic-ip-firewall/ovh1.env
sudo tee /etc/dynamic-ip-firewall/ovh1.env > /dev/null <<'EOF'
PROVIDER=ovh
OVH_APPLICATION_KEY=...
OVH_APPLICATION_SECRET=...
OVH_CONSUMER_KEY=...
OVH_IP=198.51.100.10
OVH_SEQUENCES="1 5"
HEALTHCHECK_URL=https://hc-ping.com/<uuid>
EOF
```

| Variable | Meaning |
|---|---|
| `PROVIDER` | `gcp` (default) or `ovh`. Any other value exits non-zero. |
| `OVH_APPLICATION_KEY`, `OVH_APPLICATION_SECRET`, `OVH_CONSUMER_KEY` | The OVH API credentials. Required. They go to curl on stdin and never appear in argv or logs. |
| `OVH_IP` | The protected IPv4 address. |
| `OVH_SEQUENCES` | Exactly two different integers from 0 to 18 with no leading zeros, such as `"1 5"`. The first is used first. Sequence 19 is left for the deny-all rule, so sequences stop at 18. |
| `HEALTHCHECK_URL` | Required in OVH mode. An `https://` URL with no quote, backslash or whitespace. |
| `OVH_ADOPT_OPEN` | Unset, `verify` or `1`. Used only for the handover below. |
| `OVH_RUN_DEADLINE` | Seconds a run may take, from 1 to 270. Default 240. No resolver call or write starts after it, and each resolver and OVH call's timeout is capped by the time left. |
| `OVH_POLL_INTERVAL` | Seconds between polls, from 0 to 999. Default 5. 0 is for tests only. |
| `OVH_API_BASE` | Default `https://api.us.ovhcloud.com/1.0`. |

The port is fixed at 22. Start runs only through systemd (`systemctl start dynamic-ip-firewall@ovh1.service`), never by running the script as root, so the state directory and the lock stay owned by `gcpfw`. Two instances on the same `OVH_IP` share one lock and run one after the other.

### The OVH API key

Create a classic OVH application key and a consumer key with no expiry and exactly these rights, shown for `198.51.100.10` and sequences 1 and 5:

- `GET /ip/198.51.100.10%2F32/firewall/198.51.100.10`
- `GET /ip/198.51.100.10%2F32/firewall/198.51.100.10/rule/1` and `.../rule/5`
- `DELETE /ip/198.51.100.10%2F32/firewall/198.51.100.10/rule/1` and `.../rule/5`
- `POST /ip/198.51.100.10%2F32/firewall/198.51.100.10/rule`

`/auth/time` needs no right. Before you create the key, check which path form OVH accepts in access rules, `%2F32` or `/32`. The tool signs and sends `%2F32`, so a rule written the other way fails with 403.

A leaked key cannot delete the deny rule, disable the firewall or touch another IP. It can still POST new rules at any free sequence, including a broad permit, because OVH cannot scope a POST by its body. Accept that risk only with key-only SSH and fail2ban behind it, and keep the key in the `0600` env file.

### Failure signal

A failed run otherwise reaches only the journal. You would learn of it at the next IP change, as a lockout. So the unit runs `updater.sh --notify` from `ExecStopPost=` after every run. It pings `HEALTHCHECK_URL` on success and `HEALTHCHECK_URL/fail` on failure. It always exits 0. A trailing slash on the URL is handled, and a query string stays at the end. The URL is a credential, so it goes to curl on stdin.

Create one check per instance on healthchecks.io with period 5 minutes and grace 10 minutes. Route the alerts there. It alerts on a `/fail` ping and when pings stop, which covers a dead timer or host.

`HEALTHCHECK_URL` is optional for GCP. With it unset nothing is pinged.

> [!NOTE]
> A missing env file stops the unit before `--notify` can read it, so no ping is sent. Only the missed-ping alert catches that.

### Handover from an open SSH rule

This moves an existing open SSH rule under the tool. While the open rule exists, a working SSH login proves nothing about the new permit. The proof is the source address.

1. Put the open rule in one of the two owned sequences. Set `OVH_ADOPT_OPEN=verify` and enable the timer. Runs create the permit for your IP and keep the open rule. The log says `handover pending`.
2. SSH in from the machine you really use. On the server run `echo $SSH_CONNECTION` and compare the first address with the permit's address in the log. If they differ, stop. The updater host and your SSH client leave through different IPs.
3. With that session still open, set `OVH_ADOPT_OPEN=1`. The next run deletes the open rule.
4. Open a second, new SSH login. If it fails, use the first session to re-add the open rule, or use the break-glass below.
5. Unset `OVH_ADOPT_OPEN`.

### Break-glass

If the tool cannot restore access, add a permit in the OVH control panel (Network, Edge Network Firewall) from any browser, or use the VPS's KVM console.

## Setup Service Account

### Create a Service Account

- Open the [Google Cloud Console](https://console.cloud.google.com/).
- Navigate to **IAM & Admin > Service Accounts**.
- Click **Create Service Account**.
- Provide a name and description (e.g., `firewall-updater`).
- Click **Create and Continue**.

### Create a Custom Role

- Go to **IAM & Admin > Roles**.
- Click **Create Role**.
- Name the role (e.g., `FirewallUpdater`).
- Add the following permissions:
  - `compute.firewalls.get`
  - `compute.firewalls.list`
  - `compute.firewalls.update`
  - `compute.networks.updatePolicy`
- Save the role.

> [!NOTE]
> Those four are all the script itself needs. The optional verification step below also
> creates and deletes a throwaway rule; if you want to run it, add
> `compute.firewalls.create` and `compute.firewalls.delete` temporarily, then remove them.

### Assign Permissions to the Service Account

- Go to **IAM & Admin > IAM**.
- Click **Add**.
- Add the service account email.
- Assign the custom role (e.g., `FirewallUpdater`).
- If using predefined roles: assign **Compute Network Admin**, which includes
  `compute.firewalls.*` (all permissions for managing firewalls). This is considerably
  broader than the custom role above.

### Authenticate the Google Cloud SDK

On the machine where the script will run:

- Install the Google Cloud SDK. These instructions are for Debian / Ubuntu systems. Find the correct instructions for your OS at https://cloud.google.com/sdk/docs/install.
  ```bash
  sudo apt update && sudo apt install apt-transport-https ca-certificates gnupg curl

  curl https://packages.cloud.google.com/apt/doc/apt-key.gpg | sudo gpg --dearmor -o /usr/share/keyrings/cloud.google.gpg

  echo "deb [signed-by=/usr/share/keyrings/cloud.google.gpg] https://packages.cloud.google.com/apt cloud-sdk main" | sudo tee -a /etc/apt/sources.list.d/google-cloud-sdk.list

  sudo apt update && sudo apt install google-cloud-cli
  ```
- Authenticate as the Service Account:
  - Download the service account's JSON key from the Google Cloud Console.
  - Authenticate using the key:
    ```bash
    gcloud auth activate-service-account --key-file=/path/to/service-account-key.json
    ```
- Set the Active Project:
  ```bash
  gcloud config set project [PROJECT_ID]
  ```

> [!WARNING]
> The service account key is a credential. Keep it outside this repository, readable only
> by the user the updater runs as.

### Verify the Setup

Confirm the permissions are configured correctly:

```bash
gcloud compute firewall-rules list
```

Attempt creating a temporary firewall rule:

```bash
gcloud compute firewall-rules create test-rule --allow tcp:80 --source-ranges="1.2.3.4/32" --network default
```

If it works, delete the rule:

```bash
gcloud compute firewall-rules delete test-rule
```

## Multiple Accounts

### Understand `gcloud` Configurations

A configuration in gcloud stores:
- Active account (user or service account).
- Active project.
- Compute region/zone.
- Other SDK settings.

The updater selects a configuration through the `CLOUDSDK_ACTIVE_CONFIG_NAME` environment
variable, which `gcloud` honors per-process. The script therefore **never** runs
`gcloud config configurations activate` and never changes your global gcloud state — which
is what makes it safe to run several instances at once against different accounts.

### Create a New Configuration for Each Account

#### For each GCP account:

- Create a new configuration:
  ```bash
  gcloud config configurations create [CONFIG_NAME]
  ```
- Replace `[CONFIG_NAME]` with a descriptive name (e.g., `account1`, `project-dev`).

#### Set the active account:

```bash
gcloud auth activate-service-account --key-file=/path/to/service-account-key.json
```

#### Set the active project:

```bash
gcloud config set project [PROJECT_ID]
```

#### Set a default compute region/zone (Optional):

```bash
gcloud config set compute/region [REGION]
gcloud config set compute/zone [ZONE]
```

### List Configurations

To view all configurations and their current settings:

```bash
gcloud config configurations list
```

## Environment Variables

**Required for GCP (the OVH variables are in [OVH mode](#ovh-env-file)):**

| Variable | Meaning |
|---|---|
| `CLOUDSDK_ACTIVE_CONFIG_NAME` | The gcloud configuration to use. Selects the account and project. |
| `FIREWALL_RULES` | Space-separated list of firewall rule names to update, e.g. `"rule1 rule2"`. |

**Optional:**

| Variable | Default | Meaning |
|---|---|---|
| `PROVIDER` | `gcp` | `gcp` or `ovh`. |
| `HEALTHCHECK_URL` | unset | An `https://` ping URL. With it unset nothing is pinged. See [Failure signal](#failure-signal). |
| `STATE_DIRECTORY` | the script's own directory | Where the GCP cached-IP file and the OVH lock file are written. systemd sets this automatically. |
| `IP_RESOLVERS` | `https://api.ipify.org https://ifconfig.me/ip https://icanhazip.com` | Space-separated URLs that each return a bare IPv4 address, tried in order. Do not put credentials in these URLs, because they are logged. |

The cache file is named per configuration — `publicip-<CLOUDSDK_ACTIVE_CONFIG_NAME>.txt` —
so accounts never overwrite each other's state. These files are gitignored.

To set the variables for a manual run:

```bash
export CLOUDSDK_ACTIVE_CONFIG_NAME=account1
export FIREWALL_RULES="rule1 rule2"
```

There is a helper script `setup_env.sh` you can edit with your own values. It is meant to
be `source`d, not executed.

## Tests

`tests/run_tests.sh` covers the script end to end with a stubbed `gcloud`, a stub `curl`
that plays the OVH API, and fixture resolvers. It makes no API calls and needs no
credentials. It needs `jq` and `flock` (on macOS, `flock` comes from Homebrew).

```bash
tests/run_tests.sh
```

## Usage

### Manual

- Complete the service account setup above.
- Clone the repository:
  ```bash
  git clone https://github.com/karthicraghupathi/dynamic-ip-firewall.git /var/tasks/dynamic-ip-firewall
  cd /var/tasks/dynamic-ip-firewall
  ```
- Edit `setup_env.sh` with your values and source it:
  ```bash
  source ./setup_env.sh
  ```
- Run the updater:
  ```bash
  ./updater.sh
  ```

The script writes all diagnostics to stderr and exits non-zero if the IP cannot be
determined or if any rule fails to update.

### Automation with systemd (recommended)

The `systemd/` directory contains a templated service and timer. For GCP the instance name
is the gcloud configuration name, so you run one timer per GCP account. For OVH the instance
name is only a label for the env file. Env files are `0600 root:root`. systemd provides the
state directory, keeps logs in the journal, and runs the updater as an unprivileged user
under a hardened sandbox.

Install:

```bash
# Dedicated unprivileged user
sudo useradd --system --no-create-home --shell /usr/sbin/nologin gcpfw

# Script
sudo install -d /opt/dynamic-ip-firewall
sudo install -m 0755 updater.sh /opt/dynamic-ip-firewall/updater.sh

# gcloud home and per-account env files
sudo install -d -o gcpfw -g gcpfw -m 0750 /etc/dynamic-ip-firewall/gcloud
printf 'FIREWALL_RULES="rule1 rule2"\n' \
  | sudo tee /etc/dynamic-ip-firewall/account1.env > /dev/null
sudo chmod 0600 /etc/dynamic-ip-firewall/account1.env   # root:root, read by systemd as root

# Authenticate as the gcpfw user, into that gcloud home
sudo -u gcpfw CLOUDSDK_CONFIG=/etc/dynamic-ip-firewall/gcloud \
  gcloud config configurations create account1
sudo -u gcpfw CLOUDSDK_CONFIG=/etc/dynamic-ip-firewall/gcloud \
  CLOUDSDK_ACTIVE_CONFIG_NAME=account1 \
  gcloud auth activate-service-account --key-file=/path/to/key.json
sudo -u gcpfw CLOUDSDK_CONFIG=/etc/dynamic-ip-firewall/gcloud \
  CLOUDSDK_ACTIVE_CONFIG_NAME=account1 \
  gcloud config set project [PROJECT_ID]

# Units
sudo install -m 0644 systemd/dynamic-ip-firewall@.service /etc/systemd/system/
sudo install -m 0644 systemd/dynamic-ip-firewall@.timer   /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now dynamic-ip-firewall@account1.timer
```

#### Running as root instead

The steps above use a dedicated `gcpfw` user. That is the default, but it is not
required, and plenty of comparable daemons run as root.

The service user is worth understanding before you decide. It does not protect the
service-account key, because the updater has to read that key to work. What it protects
is everything else: if `curl`, `gcloud`, or the script is ever exploited, the attacker
holds an account with no shell and no sudo rather than holding root. What actually bounds
the damage from a stolen key is the IAM role, and that is the same either way.

To run as root, comment out these two lines in the service unit:

```ini
# User=gcpfw
# Group=gcpfw
```

Then skip the `useradd` step, and drop `-u gcpfw` from the authentication commands while
keeping `CLOUDSDK_CONFIG` set:

```bash
sudo CLOUDSDK_CONFIG=/etc/dynamic-ip-firewall/gcloud \
  gcloud config configurations create account1
```

> [!WARNING]
> Keep `CLOUDSDK_CONFIG` at `/etc/dynamic-ip-firewall/gcloud` even as root. The unit
> sets `ProtectHome=true`, which makes `/home`, `/root`, and `/run/user` unreadable to the
> service **even when it runs as root**. Credentials written to `/root/.config/gcloud`
> would be invisible, and the failure reads as an authentication error rather than a
> permissions one.

The rest of the sandboxing still applies to a root service. `ProtectSystem=strict`,
`PrivateTmp`, and the other `Protect*` directives constrain root as well.

Add another account by creating another `.env` file and enabling another instance:

```bash
sudo systemctl enable --now dynamic-ip-firewall@account2.timer
```

Operate and inspect:

```bash
systemctl list-timers 'dynamic-ip-firewall@*'
systemctl start dynamic-ip-firewall@account1.service   # run once, now
journalctl -u dynamic-ip-firewall@account1.service -f
cat /var/lib/dynamic-ip-firewall/publicip-account1.txt
```

The timer fires every 5 minutes with a 30-second randomized delay, and `Persistent=true`
catches up a run missed while the machine was off.

> [!NOTE]
> Enable the **timer**, not the service. The service unit has no `[Install]` section by
> design — it exists to be triggered.

### Automation with cron

Cron is for GCP mode only, on hosts without systemd. OVH mode runs only through the systemd unit, with the `0600` env file under `/etc/dynamic-ip-firewall` (see [OVH env file](#ovh-env-file)), because only the unit's `ExecStopPost=` sends the failure signal.

```
# shell needs to be bash; add this to the top of the crontab
SHELL=/usr/bin/bash

*/2 * * * * source /var/tasks/dynamic-ip-firewall/setup_env.sh && /var/tasks/dynamic-ip-firewall/updater.sh
```

OR

```
*/2 * * * * /usr/bin/bash -c "source /var/tasks/dynamic-ip-firewall/setup_env.sh && /var/tasks/dynamic-ip-firewall/updater.sh"
```

Under cron the cached-IP file is written next to the script, since `STATE_DIRECTORY` is
unset.

## License

See [license.txt](license.txt).
