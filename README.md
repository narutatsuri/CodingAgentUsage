# Coding Agent Usage

Menu bar app showing Claude, Codex, and Google Antigravity (`agy` / Gemini) usage
against account quotas.

Built 2026-07-30. Authentication and polling hardened 2026-10-17. Gemini support added 2026-10-27.

## Build & install

```sh
./build.sh          # compiles, renders icon, installs to /Applications, launches
```

Requires only Command Line Tools — there is no Xcode on this machine, and no
`.xcodeproj`. `swift-tools-version` is pinned to 5.9 deliberately: 6.0 turns on
strict concurrency, which fights the `@MainActor @Observable` singletons here.

## Where the data comes from

Claude and Codex expose usage endpoints callable with existing local credentials.
Google usage comes from the installed `agy` CLI, which maintains its own login:

| | Endpoint | Auth |
|---|---|---|
| Claude | `GET https://api.anthropic.com/api/oauth/usage` | keychain item `Claude Code-credentials`, plus header `anthropic-beta: oauth-2025-04-20` |
| Codex | `GET https://chatgpt.com/backend-api/wham/usage` | `auth.json` in `~/.codex` and every `~/.codex-<name>`, plus header `chatgpt-account-id` |
| Google / agy | `agy -p /usage --output-format json` | CLI-owned login and token refresh |

Rejected alternatives, for the record: `~/.claude.json → cachedUsageUtilization` has
the right shape but only refreshes while Claude Code runs (it was 12 days stale when
checked), and Codex's `state_5.sqlite` has raw `tokens_used` per thread but nothing
that maps to a plan percentage.

## Files

| File | Role |
|---|---|
| `ClaudeClient.swift` | Anthropic usage endpoint, one 401 recovery, parses usage meters |
| `ClaudeCredentials.swift` | automatic OAuth renewal, Keychain persistence, Claude-compatible refresh locks |
| `CodexClient.swift` | `auth.json` read + ChatGPT endpoint |
| `AgyClient.swift` | CLI discovery, bounded read-only quota command, structured group/window parsing |
| `UsageStore.swift` | single in-flight poll, per-provider schedules, persisted usage/backoff |
| `Schedule.swift` | cadence, manual cooldown, HTTP 429 backoff |
| `SelfTest.swift` / `ReliabilityTests.swift` | offline scheduling, concurrency, token rotation, restart regression checks |
| `PopoverView.swift` | the panel |
| `Model.swift` | `Meter`/`ProviderSnapshot`, severity thresholds |
| `Tools/MakeIcon.swift` | renders `AppIcon.iconset` via Core Graphics; no asset catalog |

## Maintenance notes

**These endpoints are undocumented.** They can change without notice. The refresh
protocol and lock locations were checked against the installed Claude Code
2.1.296. Never log credential bodies or put tokens in command arguments.

**Polling is approximately every 15 minutes per account (12–18 minutes with
jitter).** Opening the panel only checks whether that schedule is due. Background,
panel, and button refreshes share one in-flight operation. Manual refresh requires
at least 60 seconds since the last attempt and never bypasses an active backoff.
An additional app instance exits instead of starting another poller.

**A 429 waits at least 15 minutes**, doubling to a four-hour local cap on repeated
failures. Positive `Retry-After` values, including HTTP dates, are minimum waits;
they are never shortened by the local cap. Ordinary failures start at one minute
and double to 30 minutes. Each provider has its own schedule. Last-good readings
and deadlines are saved in UserDefaults, so relaunching preserves the cooldown.
No credentials are stored in this cache. The panel displays the retry time.

**Claude tokens renew automatically.** When a scheduled request finds a token
within five minutes of expiry, the app uses the existing refresh token, preserves
unrelated Keychain metadata, and saves the rotated pair. A 401 gets one renewal
and one retry. Refreshes take the same current and legacy directory locks as
Claude Code, reread credentials under the lock, and defer to concurrent login
changes. Lock heartbeats and abandoned-lock recovery cover slow operations and
crashes. `/usr/bin/security` reads and writes the existing item; writes pass data
through stdin, never process arguments. A revoked/unrefreshable login still
requires `claude auth login`. Codex token renewal still belongs to its CLI.

**A failed refresh keeps the last good values** and marks them stale. Preserve that
behaviour if you rewrite `UsageStore.apply` — blanking the panel on a transient 429
is worse than showing numbers a few minutes old.

## Troubleshooting

| Symptom | Cause |
|---|---|
| `Rate limited — backing off` | server refused the usage request; cached values remain and the panel shows when it will retry |
| `Claude login could not be renewed` | refresh credential rejected; run `claude auth login` |
| Codex `Token expired` | run the Codex command named in that account’s section |
| Keychain prompt on launch | approve once with *Always Allow*; the app shells out to `/usr/bin/security` rather than calling `SecItemCopyMatching` precisely so this survives rebuilds |
| `Error registering app with intents framework` in logs | benign; every ad-hoc-signed SwiftUI app emits it |

## Two Codex accounts

`codex login` keeps one credential per home and *replaces* it — logging into a
second account overwrites the first. `CODEX_HOME` gives each account a home of
its own, and the app shows every home it finds:

    ~/.codex             the default — plain `codex` uses this one
    ~/.codex-personal    CODEX_HOME=~/.codex-personal codex login

Each becomes its own section (labelled by email) and its own part of the menu
bar text: `X` for the default home, `Xp` for `.codex-personal`, and so on.

The CLI only refreshes the token of the home it is run against, and access
tokens last ten days — if a section says "token expired", run the command it
names once (`CODEX_HOME=~/.codex-personal codex`). An alias saves typing:

    alias codexp='CODEX_HOME=~/.codex-personal codex'

## Validation

```sh
swift build -c release
.build/release/CodingAgentUsage --selftest   # offline; fake network, credentials, clock
```

`--check-claude-auth` is an explicit live diagnostic: it rotates the current
Claude credential, verifies the saved pair, and prints only boolean results.
It does not send an inference prompt. Use it only when investigating renewal.
`CAU_DUMP=1` prints a usage summary after startup; do not run it alongside another
copy of the app or repeatedly against a rate-limited endpoint.

## Google / Gemini (agy)

The app finds `agy` in `~/.local/bin`, Homebrew locations, or PATH and runs its
built-in `/usage` command roughly every 15 minutes, under the same persistent
backoff and single in-flight guard as the other providers. `agy` owns login and
credential renewal. The verified command returned `num_turns: 0` and zero token
usage; it checks account quota rather than sending an inference prompt.

Quota groups, windows, remaining fractions, and reset dates come directly from
`command.data.groups[].buckets[]`. The panel converts remaining fractions to
**percent used**, matching Claude and Codex. Both free and paid accounts use the
same parsing: upgrading to Google AI Pro requires no app setting or hard-coded
allowance. The next successful poll discovers whatever windows that account
reports for Gemini models. The Google section and `G` value use Gemini quotas only.

The menu bar uses `C12 X40 G0`: C = Claude, X = Codex, G = Google/agy. Values are
rounded percentages used; each provider shows its highest quota utilization.
The gauge icon, repeated `%` signs and extra padding are removed. Full labels,
units, window details and errors are in the panel and hover help.

`--render-preview /tmp/usage.png` renders the cached panel without polling.

Protocol references: [Google's quota command documentation](https://antigravity.google/docs/cli/commands/usage/)
and [headless mode](https://antigravity.google/docs/cli/headless/). Structured quota
output was verified against the installed agy binary on 2026-10-27.
