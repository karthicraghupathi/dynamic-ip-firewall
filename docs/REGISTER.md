# Engineering Register
Generated: 2026-12-19T20:34Z · source of truth: GitHub issues

Review findings for this repo, carried across sessions. The issue tracker is the source
of truth; the generated table below is a view of it and is rewritten in place by
`~/.config/dotagents/src/register/build_register.py`. Do not hand-edit inside the
BEGIN GENERATED / END GENERATED markers.

The `Unfiled` section below is hand-written: capture findings there immediately, then
promote them with `build_register.py --promote --yes`.

## Unfiled


<!-- BEGIN GENERATED — do not edit; run ~/.config/dotagents/src/register/build_register.py -->
| # | Item | Type | Sev | Validity | Status | Fixed by | Updated |
|---|---|---|---|---|---|---|---|
| #3 | 'updater.sh' 'ovh_call': 'OVH_API_BASE' is not checked against the OVH API hosts, so a wrong value sends signed requests elsewhere | follow-up | warning | confirmed | open | — | 2026-12-19 |
| #4 | 'updater.sh' 'notify': a 3xx from the healthchecks ping URL counts as failure because curl does not follow redirects | follow-up | info | confirmed | open | — | 2026-12-19 |
| #5 | 'updater.sh': globbing is on ('set -f' not set), so an unquoted expansion could glob | follow-up | info | confirmed | open | — | 2026-12-19 |
| #6 | 'updater.sh' 'ovh_sign': no '--ovh-sign' self-test flag and no 'shasum' fallback when 'sha1sum' is missing | follow-up | info | confirmed | open | — | 2026-12-19 |
| #7 | 'updater.sh' 'resolve_quorum_ip': resolver URLs are de-duplicated by exact string, so 'https://a/' and 'https://a' count as two resolvers | follow-up | info | confirmed | open | — | 2026-12-19 |
| #8 | 'updater.sh' 'run_ovh': the other slot is deleted on its step-2 classification without a re-read, so a hand edit during a long wait could be lost | follow-up | info | confirmed | open | — | 2026-12-19 |
| #9 | 'systemd/dynamic-ip-firewall@.service': add 'RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX' | follow-up | info | confirmed | open | — | 2026-12-19 |
| #10 | 'README.md' flow step 5 says "free or stale slot"; AGENTS.md has the full order (absent, removing, stale) | follow-up | info | confirmed | open | — | 2026-12-19 |
<!-- END GENERATED -->
