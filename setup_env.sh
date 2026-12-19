#!/usr/bin/env bash

export CLOUDSDK_ACTIVE_CONFIG_NAME="account1"
export FIREWALL_RULES="rule1 rule2 rule3"

# GCP only. OVH mode runs only through the systemd unit with a 0600 env file under /etc/dynamic-ip-firewall (see README.md), because only the unit's ExecStopPost sends the failure signal.
