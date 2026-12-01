# Working on CodingAgentUsage

These instructions are for any coding agent (Claude Code, Codex, Gemini CLI, …)
changing this app. `CLAUDE.md` and `GEMINI.md` are symlinks to this file.

`~/Developer/CodingAgentUsage` is the only working copy, and it is a git repo whose
`origin` is https://github.com/narutatsuri/CodingAgentUsage (public). There is no mirror
to sync any more: `~/Developer/apps` is retired. Every change made here must
end up committed **and pushed** to that repo.

## Every change

1. Make the change in small, logical commits — one idea per commit, with a
   message that says what changed, why, and how it was verified.
2. Before committing a behaviour change: `./build.sh` (builds, installs to
   `/Applications`, relaunches) and `"/Applications/Coding Agent Usage.app/Contents/MacOS/CodingAgentUsage" --selftest`.
   A fix you could not verify is reported as unverified, not as done.
3. Push. A post-commit hook (`.githooks/post-commit`, enabled by
   `git config core.hooksPath .githooks`) pushes every commit in the
   background. If it could not push (offline, auth), failures are logged to
   `.git/push-failures.log`; push by hand with `git push --follow-tags`.
   **Never end a session with commits or tags that are not on GitHub** —
   check with `git status -sb` (no `ahead`) before finishing.

## Shipping a release

When a user-visible change is ready (a feature or a fix — not a docs-only or
tooling commit):

1. Pick the version by semver from the last tag (`git describe --tags --abbrev=0`):
   patch for fixes, minor for features, major for a rewrite or breaking change.
2. In `build.sh`, set `CFBundleShortVersionString` to it and increment
   `CFBundleVersion` by one.
3. Add a section at the top of `CHANGELOG.md`: `## X.Y.Z — YYYY-MM-DD`, one
   bullet per change, written for someone using the app.
4. Commit as `Release X.Y.Z`, then tag and publish:

   ```sh
   git tag -a vX.Y.Z -m "CodingAgentUsage X.Y.Z"
   git push --follow-tags
   gh release create vX.Y.Z --title "CodingAgentUsage X.Y.Z" --notes "<that CHANGELOG section>"
   ```

## Conventions

- No Xcode on this machine: an SPM package plus a hand-assembled `.app` from
  `build.sh`. `swift-tools-version: 5.9` is pinned on purpose (6.0's strict
  concurrency fights the `@MainActor` singletons).
- App data lives in `~/Library/Application Support/<App>`, never in the repo
  and never inside the `.app` bundle (rebuilt on every `build.sh`).
- Sign with the fixed `"VoiceBridge Local Signing"` identity so permission
  grants survive rebuilds; `build.sh` deletes its staging bundle after install.
- Every app has `--selftest`; prefer tests that fail when the fix is reverted.
- The repo is public: never commit credentials, tokens, personal notes or
  downloaded models.
- The history of these conventions, and the gotchas behind them, is in
  `~/Developer/apps/HANDOFF.md` (the retired mirror, now a private archive).
  Read it there; do not edit or sync that folder.
