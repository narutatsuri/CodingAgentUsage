# General Log

Newest first; detailed commands and evidence live in DETAILED_LOGS.

## 2026-12-01 — Six reliability fixes (1.3.2)

Fixed: Claude credentials over one `security -i` line (~2 KB of JSON) were saved
truncated (now stdin when it fits, else argv like Claude Code; byte-exact
read-back check); a token pair rotated by the server could be dropped (now
retried, held in memory and flagged when unsaved); agy helpers holding stdout
hung polling (deadline-bounded async read); missing ~/.claude looked like a
refresh in progress forever; hex `security -w` output for non-ASCII credentials;
duplicate Claude meter ids. Each fix has selftests that fail when reverted.
In-process SecItemUpdate was rejected: it re-partitions Claude Code's item away
from /usr/bin/security. Keychain tests use a modelled `security`, not real items.

## 2026-11-24 — Gemini quotas only in the Google section

The Google section and its `G` value use only Gemini model groups from `agy`.
Filter previously cached rows at launch, preserving Gemini readings and the
saved retry schedule. Standalone Claude and Codex are independent of this filter.

## 2026-10-27 — Google/agy quotas and compact menu bar

Added Google Antigravity (`agy` / Gemini) via the CLI's built-in `/usage` JSON
command. Live command returned structured free-plan weekly quota groups with
zero turns/tokens. The CLI owns authentication; no Google credential extraction
or additional inference is needed. All groups, windows, reset dates and remaining
fractions are read dynamically, so the planned AI Pro upgrade needs no setting.
Percentages are converted to used, matching the other providers.

Agy shares independent persistent backoff and in-flight coordination. Menu bar
now reads C12 X40 G0, with no gauge/repeated percent signs/padding; full details
remain in the panel and tooltip. Offline free/paid fixtures and scheduler/cache
checks pass; the three-provider label measures narrower than the old two-provider
item. UI automation of the menu-only app timed out; cached panel rendering and
installed data checks provide validation. See dated log for exact results.

## 2026-10-17 — Claude expiry and polling reliability

The daily `claude` workaround was required by the app: it read only accessToken
and never attempted refresh. Added automatic OAuth renewal with rotated-pair
persistence in the existing Keychain item, coordination with Claude's current and
legacy refresh locks, and one recovery attempt for HTTP 401. Verified a real
refresh changed the token, saved it, and left a valid credential.

The prior 15-minute scheduler still allowed overlapping async polls, panel-open
acceleration, manual backoff bypass, one-minute retries after 429, and truncated
server waits. Centralized scheduling now enforces in-flight exclusion, 60-second
manual cooldown, 15-minute increasing 429 backoff, full Retry-After minimums, and
persistent last-good values/deadlines. Additional GUI instances exit.

Source remains in the working copy with a targeted mirror in `~/Developer/apps`.
Existing uncommitted changes predated this work and must be preserved. The older
handoff records the 2026-08 cadence/multiple-Codex-account work. Endpoints/lock
protocol remain internal; multi-day behavior needs observation.
