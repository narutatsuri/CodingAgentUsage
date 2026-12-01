# TODO

## Follow-up

- Observe agy quotas after the user upgrades from free to Google AI Pro; parsing
  already handles account-reported windows without any plan-specific allowance.

- Observe the installed app through normal expiry and sustained usage; an explicit
  live renewal succeeded, but a multi-day soak has not been performed.
- Recheck refresh protocol and lock compatibility after major Claude Code upgrades.
- Codex token renewal remains delegated to its CLI; outside this Claude expiry fix.
- Credentials too long for one `security -i` line are written via argv (as Claude
  Code does); revisit if an argv-free path through /usr/bin/security appears.
- build.sh signs ad-hoc (`--sign -`) while AGENTS.md says the fixed "VoiceBridge
  Local Signing" identity; reconcile.

## Completed — 2026-12-01

- Six verified bugs fixed with revert-checked selftests; released as 1.3.2.

## Completed — 2026-10-27

- Google/agy quota support using the built-in JSON usage command with CLI-owned login.
- Compact C/X/G menu bar label with full names/units in panel and hover help.
- Free/paid quota, parsing, cache/backoff, and width regression tests.

## Completed — 2026-10-17

- Automatic Claude OAuth renewal, rotated credential persistence, one 401 retry.
- Shared Claude refresh locks, heartbeat, stale-lock recovery, concurrent login guard.
- Coalesced refreshes; panel opens share routine cadence; manual cooldown/backoff honored.
- Full Retry-After support and conservative 429 backoff; readings/deadlines persist.
- Offline regression coverage and successful live Keychain renewal verification.
