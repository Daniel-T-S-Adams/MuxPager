# Changelog

All notable changes to MuxPager are documented here. The project uses
[Semantic Versioning](https://semver.org/).

## [Unreleased]

### Added

- `./install.sh --no-telegram` keeps the tmux console and agent status without
  Telegram: it stops and disables the bridge, unregisters the choice-question
  tool, leaves out the hooks that route single-choice questions to it, and
  stops queuing local prompts for mirroring. Credentials and topic state are
  kept. Later installs remember the choice, `./install.sh --telegram` restores
  Telegram, and `scripts/doctor.sh` skips the Telegram checks while it is off.
- `./install.sh --auto-attach` opens tmux automatically in every new
  interactive SSH terminal, including editor terminals connected over
  Remote-SSH, through one managed block in `~/.bashrc` or `~/.zshrc`. It is
  opt-in, remembered by later installs, skipped inside tmux and for
  non-interactive or editor-agent shells, and removed by
  `./install.sh --no-auto-attach` or the uninstaller.
- `/resume [SEARCH]` in Telegram Control, with bounded closed-conversation
  selection, safe local metadata backfill, a dedicated tmux session, exact
  Codex/Claude resume syntax, and automatic reopening of the original topic.
- `/prune legacy` in Telegram Control, with a short-lived confirmation before
  deleting closed pre-upgrade topics and their obsolete local mappings.
- `/new [SEARCH]` in Telegram Control, with a bounded repository picker rooted
  at the service user's home (`/root` on this server), Codex/Claude selection,
  detached tmux startup, and automatic handoff to the new conversation topic.
- `prefix + C` now provides an fzf repository picker, then starts a named tmux
  session in the selected checkout. MuxPager creates no Git branch or worktree
  for it; `.muxpager/worktrees/` directories made by earlier development
  versions are left in place.
- Single-choice questions from Codex or Claude appear as inline buttons in the
  matching Telegram topic, with durable first-answer-wins delivery back to the
  exact agent pane. The agent also writes each question and its numbered
  options in its terminal reply, so it can be read and answered in tmux too.
- A shared local MCP question tool, automatic Codex/Claude registration,
  restart-safe choice storage, and direct-tmux-answer cancellation.
- A release-readiness fault register covering Telegram choice edge cases,
  stale agent states, approval prompts, long jobs, and broader hardening work.

### Changed

- Telegram agent topics now receive a human-readable title once and are never
  automatically renamed. Opaque conversation-ID suffixes are no longer shown,
  volatile tmux window names cannot cause title churn, and manual topic names
  are preserved.
- Telegram topics now follow the stable Codex or Claude conversation session
  ID instead of a tmux position. Resuming a conversation in another pane keeps
  its topic, while starting a new conversation in the same pane creates a new
  topic; legacy open topics migrate safely on the next hook event.
- Local prompt/final-message caches and choice requests are scoped to the same
  conversation identity, and ambiguous duplicate resumes pause delivery.
- Removed the timed manual Wait/snooze state and its `prefix + W`, sidebar, and
  switcher controls. Agents now remain at `?` until answered or can be parked
  indefinitely with `p`.
- Existing Wait markers are migrated to normal ready state when MuxPager is
  reloaded.
- Clarified the intended always-on server setup, reworded the feature list for
  first-time readers, and labeled Telegram setup steps by whether they happen in
  Telegram or in the terminal.

### Fixed

- The Telegram topic of a live but quiet agent no longer closes on its own.
  The agent listing took a process's start time from the mtime of
  `/proc/<pid>`, which inside the bridge's systemd sandbox is far later than
  the real start, so the conversation identity looked stale. It now reads the
  true start time from `/proc/<pid>/stat`.
- `/new` and `/resume` work again with Claude Code's native installer, which
  links `~/.local/bin/claude` to `.../claude/versions/<version>`. The bridge
  launched the resolved target, so the process was named after the version
  number and never recognised as Claude. It now launches the `claude` link,
  and a process started from the versioned path is detected as Claude too.

## [0.1.0] - 2026-07-23

### Added

- Self-contained tmux configuration with a vendored agent-status core.
- Permanent sidebar and hierarchical session/window/pane switcher.
- Hook-based Codex and Claude working/waiting state.
- Process-tree liveness validation that distinguishes agents from Bash panes.
- Private Telegram forum topics mapped to live agent panes.
- Safe Telegram-to-tmux message delivery and exact final-response notifications.
- Automatic Telegram topic close/reopen lifecycle.
- Relocatable, idempotent unified installer and conservative uninstaller.
- Machine diagnostics, documentation, and consolidated regression runner.

[Unreleased]: https://github.com/Daniel-T-S-Adams/MuxPager/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/Daniel-T-S-Adams/MuxPager/releases/tag/v0.1.0
