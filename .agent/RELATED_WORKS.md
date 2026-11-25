# Related Systems

## Google Antigravity CLI quotas

- [Google quota command docs](https://antigravity.google/docs/cli/commands/usage/)
  and [headless mode](https://antigravity.google/docs/cli/headless/).
- Installed `~/.local/bin/agy`, verified on 2026-10-27, supports
  `-p /usage --output-format json`: status, num_turns=0, usage.total_tokens=0,
  command.name=usage, command.data.groups[].buckets[]. Each bucket reports id,
  window, remaining_fraction and reset_time. The free account currently reports
  Gemini Models and Claude/GPT weekly groups. Do not hard-code plan limits.
- This is Antigravity account quota, distinct from Gemini API-key billing and
  from inference token counts in the top-level usage object.

## Claude Code authentication

- [Official authentication documentation](https://code.claude.com/docs/en/authentication)
  and [CLI reference](https://code.claude.com/docs/en/cli-reference): login workflow
  and recovery command `claude auth login`.
- Installed Claude Code 2.1.296 at `~/.local/share/claude/versions/2.1.296` was the
  primary implementation reference for OAuth client ID, token endpoint, scopes,
  millisecond expiry, five-minute refresh margin, and directory-lock protocol.
  The usage/refresh integration is not a supported public API contract.
- Lock details: `~/.claude/.oauth_refresh.lock` plus resolved `~/.claude.lock`,
  mkdir acquisition, heartbeat every 5s, CLI stale threshold 60s. Our stale
  recovery waits 120s and only removes an empty unchanged directory.
