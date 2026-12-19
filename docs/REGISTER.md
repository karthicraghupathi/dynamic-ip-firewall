# Engineering Register
Generated: 2026-12-19T19:42Z · source of truth: GitHub issues

Review findings for this repo, carried across sessions. The issue tracker is the source
of truth; the generated table below is a view of it and is rewritten in place by
`~/.config/dotagents/src/register/build_register.py`. Do not hand-edit inside the
BEGIN GENERATED / END GENERATED markers.

The `Unfiled` section below is hand-written: capture findings there immediately, then
promote them with `build_register.py --promote --yes`.

## Unfiled

- [ ] `updater.sh` `ovh_call`: `OVH_API_BASE` is not checked against the OVH API hosts, so a wrong value sends signed requests elsewhere type::follow-up severity::warning — Codex, panel round 3 on PR #2, 2026-12-19, parked by owner
- [ ] `updater.sh` `notify`: a 3xx from the healthchecks ping URL counts as failure because curl does not follow redirects type::follow-up severity::info — final panel on PR #2, 2026-12-19, parked
- [ ] `updater.sh`: globbing is on (`set -f` not set), so an unquoted expansion could glob type::follow-up severity::info — final panel on PR #2, 2026-12-19, parked
- [ ] `updater.sh` `ovh_sign`: no `--ovh-sign` self-test flag and no `shasum` fallback when `sha1sum` is missing type::follow-up severity::info — final panel on PR #2, 2026-12-19, parked
- [ ] `updater.sh` `resolve_quorum_ip`: resolver URLs are de-duplicated by exact string, so `https://a/` and `https://a` count as two resolvers type::follow-up severity::info — panel round 3 on PR #2, 2026-12-19
- [ ] `updater.sh` `run_ovh`: the other slot is deleted on its step-2 classification without a re-read, so a hand edit during a long wait could be lost type::follow-up severity::info — panel round 3 on PR #2, 2026-12-19
- [ ] `systemd/dynamic-ip-firewall@.service`: add `RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX` type::follow-up severity::info — panel round 3 on PR #2, 2026-12-19
- [ ] `README.md` flow step 5 says "free or stale slot"; AGENTS.md has the full order (absent, removing, stale) type::follow-up severity::info — re-review of 6cff14b, 2026-12-19

<!-- BEGIN GENERATED — do not edit; run ~/.config/dotagents/src/register/build_register.py -->
| # | Item | Type | Sev | Validity | Status | Fixed by | Updated |
|---|---|---|---|---|---|---|---|
| — | *nothing outstanding* | — | — | — | — | — | — |
<!-- END GENERATED -->
