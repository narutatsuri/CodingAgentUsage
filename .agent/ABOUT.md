# Coding Agent Usage

Native macOS menu bar app displaying Claude, Codex, and Google/agy quota usage. SwiftUI/SPM,
macOS 14+, Swift tools 5.9; Command Line Tools suffice (no Xcode project).

This directory (`~/Developer/CodingAgentUsage`) is the working copy.
`~/Developer/apps/CodingAgentUsage` is its source mirror. The shared historical
handoff is `~/Developer/apps/HANDOFF.md`, section “Coding Agent Usage”. Preserve
existing unrelated work in both repos. Sync only this app when maintaining it.

## Commands

- `swift build -c release`
- `.build/release/CodingAgentUsage --selftest`: offline regression suite.
- `./build.sh`: builds, installs `/Applications/Coding Agent Usage.app`, restarts it,
  unregisters/deletes staging bundle. Ad-hoc signing; Keychain uses `/usr/bin/security`.
- `--check-claude-auth`: explicit live credential rotation diagnostic, no inference.
  Prints booleans only; do not run repeatedly as routine validation.
- `CAU_DUMP=1`: one startup usage summary; stop the existing app first.
- `--render-preview <png>`: render cached panel without network traffic.

## Source map

- `ClaudeCredentials.swift`: refresh protocol, shared CLI locks, Keychain read/write.
- `ClaudeClient.swift`, `CodexClient.swift`: usage endpoints and parsing.
- `AgyClient.swift`: installed CLI quota command, timeout and structured quota parsing.
- `AgyTests.swift`: free/paid quota fixtures, independent scheduling/cache, compact label width.
- `Schedule.swift`, `UsageStore.swift`: cadence, persistent cache/backoff, single-flight guard.
- `SelfTest.swift`, `ReliabilityTests.swift`: offline tests with fake clock/network/storage.
- `App.swift`, `PopoverView.swift`, `Model.swift`: app lifecycle, presentation, models.

## Invariants

- Never log tokens, put them in process arguments, or cache them in UserDefaults.
- Claude refresh uses the installed CLI's current + legacy directory locks, rereads
  under the lock, preserves metadata, and yields to concurrent login changes.
- Panel opens never accelerate polling; manual refresh never bypasses cooldown.
- Keep last-good readings and persist deadlines across restart.
- These usage endpoints and Claude's lock format are internal and may change.
- Codex still relies on its CLI for token renewal; do not imply otherwise.
- agy owns its own credentials. Run only its built-in quota command, never a model
  prompt. Read command.data.groups/buckets, not the inference token counters.
- Google plan upgrades require no fixed allowances. Use all reported Gemini windows.
- Menu bar is compact C12 X40 G0; full names and percent units live in panel/help.

## Memory

Read ABOUT, then TODO and GENERAL_LOG for nontrivial work. Keep newest entries
first; record implementation/checks in dated DETAILED_LOGS, durable decisions in
GENERAL_LOG, and update TODO when status changes. Preserve historical handoffs.
