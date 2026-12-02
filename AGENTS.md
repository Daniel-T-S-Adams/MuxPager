# Agent workflow

Rules for AI coding agents in this repository. [CONTRIBUTING.md](CONTRIBUTING.md)
covers tests, the vendored plugin, and security-sensitive changes.

## Safety

- An installed checkout is live: `install.sh` points `~/.tmux.conf`, the agent
  hooks, the question tool, and the Telegram bridge at it. Develop and test in
  a separate clone or worktree, and leave the installed checkout on `main`.
- Never test against the user's tmux server, Telegram group, or saved state.
  Use a private tmux socket (`tmux -S`) and temporary `HOME`,
  `MUXPAGER_CHOICE_DIR`, and `MUXPAGER_STATUS_DIR`. `tests/run-all.sh` is
  isolated and safe to run.
- Never commit credentials, chat IDs, or runtime state. The repository is
  public.

## Workflow

1. Check open pull requests and unmerged branches for existing work first.
2. Branch from `main`. Keep the change focused, add a regression test, and
   update the README, `docs/`, and `CHANGELOG.md` when behavior changes.
3. Run `tests/run-all.sh` and `git diff --check`.
4. Commit, push, and merge only when the user asks, and merge only after CI
   passes.
5. After merging, run `git pull --ff-only` in the installed checkout, then
   apply what a pull does not:
   - `telegram/bridge.py`: `systemctl --user restart tmux-telegram-bridge`.
   - `.tmux.conf`: load only the changed lines with `tmux source-file`; a full
     reload makes the plugin append its hooks again.
   - `questions/mcp_server.py`: running agents keep the copy they started
     with, so tell the user to restart them.
6. A change is finished when it is merged and running, or when the user knows
   exactly what is still needed. An open pull request is not finished.

## Product rules

- Terminal first: whatever goes to Telegram must also be readable and
  answerable in the terminal.
- Text written for agents (MCP instructions, tool descriptions and results,
  hook messages) is behavior. Check changes to it with real agent runs, before
  and after, on a small model as well as a large one.
