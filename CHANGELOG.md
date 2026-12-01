# Changelog

All releases of CodingAgentUsage. Versions follow semver; each is a git tag and a GitHub release.

## 1.3.2 — 2026-12-01

- Claude logins larger than about 2 KB (for example with MCP server sign-ins stored alongside) are now saved to the Keychain intact instead of truncated.
- A renewed Claude login is no longer lost if saving it to the Keychain hiccups: the app retries, keeps using the new login, and shows a note until it is saved.
- Gemini usage can no longer get stuck refreshing forever when `agy` leaves a background helper running.
- A Mac without a `~/.claude` folder no longer shows "Claude is refreshing its login" indefinitely.
- Claude logins containing accented or other non-ASCII characters can be read again after being saved.
- Two unnamed per-model weekly Claude limits now show as separate rows.

## 1.3.1 — 2026-11-24

- Claude token renewal, polling reliability, and Google Antigravity quotas

## 1.1.1 — 2026-09-23

- Rate-limit-aware cadence, a refresh button that refreshes, one Codex login

## 1.1.0 — 2026-07-30

- Initial commit: CodingAgentUsage
