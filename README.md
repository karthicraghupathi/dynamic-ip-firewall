# GCP Firewall Update for Dynamic IPs

A small script that keeps GCP firewall rules pointed at your current public IP, for hosts
on a dynamic (ISP-assigned) address.

It resolves this host's public IP, compares it against a cached value, and — only when the
IP has actually changed — rewrites `--source-ranges` on the firewall rules you name to
`<your-ip>/32`. When nothing changed it makes no API calls at all.

Supports multiple GCP accounts side by side: each gets its own gcloud configuration, its
own rule list, and its own cached-IP file.

## How it works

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

**Required:**

| Variable | Meaning |
|---|---|
| `CLOUDSDK_ACTIVE_CONFIG_NAME` | The gcloud configuration to use. Selects the account and project. |
| `FIREWALL_RULES` | Space-separated list of firewall rule names to update, e.g. `"rule1 rule2"`. |

**Optional:**

| Variable | Default | Meaning |
|---|---|---|
| `STATE_DIRECTORY` | the script's own directory | Where the cached-IP file is written. systemd sets this automatically. |
| `IP_RESOLVERS` | `https://api.ipify.org https://ifconfig.me/ip https://icanhazip.com` | Space-separated URLs that each return a bare IPv4 address, tried in order. |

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

`tests/run_tests.sh` covers the script end to end with a stubbed `gcloud` and fixture
resolvers. It makes no API calls and needs no credentials.

```bash
tests/run_tests.sh
```

## Usage

### Manual

- Complete the service account setup above.
- Clone the repository:
  ```bash
  git clone https://github.com/karthicraghupathi/gcp-firewall-dynamic-ip.git /var/tasks/gcp-firewall-dynamic-ip
  cd /var/tasks/gcp-firewall-dynamic-ip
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

The `systemd/` directory contains a templated service and timer. The instance name is the
gcloud configuration name, so you run one timer per GCP account. systemd provides the
state directory, keeps logs in the journal, and runs the updater as an unprivileged user
under a hardened sandbox.

Install:

```bash
# Dedicated unprivileged user
sudo useradd --system --no-create-home --shell /usr/sbin/nologin gcpfw

# Script
sudo install -d /opt/gcp-firewall-dynamic-ip
sudo install -m 0755 updater.sh /opt/gcp-firewall-dynamic-ip/updater.sh

# gcloud home and per-account env files
sudo install -d -o gcpfw -g gcpfw -m 0750 /etc/gcp-firewall-dynamic-ip/gcloud
printf 'FIREWALL_RULES="rule1 rule2"\n' \
  | sudo tee /etc/gcp-firewall-dynamic-ip/account1.env > /dev/null
sudo chmod 0640 /etc/gcp-firewall-dynamic-ip/account1.env

# Authenticate as the gcpfw user, into that gcloud home
sudo -u gcpfw CLOUDSDK_CONFIG=/etc/gcp-firewall-dynamic-ip/gcloud \
  gcloud config configurations create account1
sudo -u gcpfw CLOUDSDK_CONFIG=/etc/gcp-firewall-dynamic-ip/gcloud \
  CLOUDSDK_ACTIVE_CONFIG_NAME=account1 \
  gcloud auth activate-service-account --key-file=/path/to/key.json
sudo -u gcpfw CLOUDSDK_CONFIG=/etc/gcp-firewall-dynamic-ip/gcloud \
  CLOUDSDK_ACTIVE_CONFIG_NAME=account1 \
  gcloud config set project [PROJECT_ID]

# Units
sudo install -m 0644 systemd/gcp-firewall-dynamic-ip@.service /etc/systemd/system/
sudo install -m 0644 systemd/gcp-firewall-dynamic-ip@.timer   /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now gcp-firewall-dynamic-ip@account1.timer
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
sudo CLOUDSDK_CONFIG=/etc/gcp-firewall-dynamic-ip/gcloud \
  gcloud config configurations create account1
```

> [!WARNING]
> Keep `CLOUDSDK_CONFIG` at `/etc/gcp-firewall-dynamic-ip/gcloud` even as root. The unit
> sets `ProtectHome=true`, which makes `/home`, `/root`, and `/run/user` unreadable to the
> service **even when it runs as root**. Credentials written to `/root/.config/gcloud`
> would be invisible, and the failure reads as an authentication error rather than a
> permissions one.

The rest of the sandboxing still applies to a root service. `ProtectSystem=strict`,
`PrivateTmp`, and the other `Protect*` directives constrain root as well.

Add another account by creating another `.env` file and enabling another instance:

```bash
sudo systemctl enable --now gcp-firewall-dynamic-ip@account2.timer
```

Operate and inspect:

```bash
systemctl list-timers 'gcp-firewall-dynamic-ip@*'
systemctl start gcp-firewall-dynamic-ip@account1.service   # run once, now
journalctl -u gcp-firewall-dynamic-ip@account1.service -f
cat /var/lib/gcp-firewall-dynamic-ip/publicip-account1.txt
```

The timer fires every 5 minutes with a 30-second randomized delay, and `Persistent=true`
catches up a run missed while the machine was off.

> [!NOTE]
> Enable the **timer**, not the service. The service unit has no `[Install]` section by
> design — it exists to be triggered.

### Automation with cron

If you are not on systemd:

```
# shell needs to be bash; add this to the top of the crontab
SHELL=/usr/bin/bash

*/2 * * * * source /var/tasks/gcp-firewall-dynamic-ip/setup_env.sh && /var/tasks/gcp-firewall-dynamic-ip/updater.sh
```

OR

```
*/2 * * * * /usr/bin/bash -c "source /var/tasks/gcp-firewall-dynamic-ip/setup_env.sh && /var/tasks/gcp-firewall-dynamic-ip/updater.sh"
```

Under cron the cached-IP file is written next to the script, since `STATE_DIRECTORY` is
unset.

## License

See [license.txt](license.txt).
