#!/usr/bin/env bash

export CLOUDSDK_ACTIVE_CONFIG_NAME="account1"
export FIREWALL_RULES="rule1 rule2 rule3"

# OVH mode instead of GCP (needs jq and flock). Uncomment and fill in.
# export PROVIDER=ovh
# export OVH_APPLICATION_KEY="..."
# export OVH_APPLICATION_SECRET="..."
# export OVH_CONSUMER_KEY="..."
# export OVH_IP="198.51.100.10"
# export OVH_SEQUENCES="1 5"
# export HEALTHCHECK_URL="https://hc-ping.com/<uuid>"
