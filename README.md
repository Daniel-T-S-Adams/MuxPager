# MuxPager

[![CI](https://github.com/Daniel-T-S-Adams/MuxPager/actions/workflows/ci.yml/badge.svg)](https://github.com/Daniel-T-S-Adams/MuxPager/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

MuxPager is designed to run on an always-on Linux server. Keep Codex and Claude
inside persistent tmux sessions there, then use a private Telegram group to read
their replies and send new messages from your phone—even while your laptop is
off.

It also works on a local Linux machine, but the intended setup is a server that
stays online so your tmux sessions and agents remain reachable.

The tmux interface and Telegram topics are two views of the same live agent
state. Both use the same process-liveness checks and exact end-of-turn messages,
so a shell is never presented as an agent and a long-running agent is not
mistaken for a dead one.

```text
tmux                                        Telegram
┌─────────────────────────────────────┐     My tmux agents
│ project session                     │     ├── Control
│ ┌─────────────────┬───────────────┐ │     ├── api · codex #0
│ │ Codex / Claude  │ SESSIONS      │ │     └── web · claude #1
│ │                 │ ? api         │ │
│ │                 │ ⠋ web         │ │     Messages and replies stay
│ └─────────────────┴───────────────┘ │     inside the matching topic.
└─────────────────────────────────────┘
```

## Features

- An always-visible session sidebar and a searchable keyboard-driven screen for
  jumping between tmux sessions, windows, and panes.
- Clear indicators showing whether each Codex or Claude agent is working,
  waiting for you, or parked for later.
- Live-process checks so a pane returns to being shown as an ordinary terminal
  after its agent exits, rather than displaying stale agent activity.
- A private Telegram group with one persistent topic for each actual Codex or
  Claude conversation, even when that conversation resumes in another pane.
- Phone-to-agent messaging that delivers text only to the selected live agent;
  Telegram messages are never constructed as shell commands.
- Complete prompts submitted locally in tmux are mirrored silently into the
  matching Telegram topic, without duplicating prompts sent from Telegram.
- Telegram notifications containing the agent's exact final response.
- Telegram buttons for a Codex or Claude question that has one answer chosen
  from a short list; the selected answer returns to the correct agent pane.
- A searchable Telegram repository picker that can start a fresh Codex or
  Claude conversation in detached tmux without first opening a laptop.
- A searchable Telegram conversation picker that resumes a closed Codex or
  Claude session in its own detached tmux session and reopens its original
  topic.
- Topics that close when an agent exits, retain their history, and reopen when
  the same logical agent returns.
- Self-contained tmux setup: every required tmux component ships in this
  repository, so starting tmux never downloads code or requires a plugin
  manager.

## Requirements

- Linux with tmux, systemd user services, Python 3, Bash 4+, Git, `fzf`, `ps`,
  and `pgrep`.
- Codex CLI, Claude Code, or both.
- A Telegram account for the phone interface.

Install the system dependencies first with the command for your distribution.
On Ubuntu or Debian:

```bash
sudo apt update
sudo apt install git tmux fzf procps python3
```

On Fedora:

```bash
sudo dnf install git tmux fzf procps-ng python3
```

On Arch Linux:

```bash
sudo pacman -S --needed git tmux fzf procps-ng python
```

The installer checks every required command before changing your configuration.
Run `scripts/doctor.sh` after installation for an exact machine-level report.

## Install

Clone the repository anywhere and run the unified installer:

```bash
git clone https://github.com/Daniel-T-S-Adams/MuxPager.git
cd MuxPager
./install.sh
```

The installer:

- Adds one managed source block to `~/.tmux.conf` without replacing unrelated
  tmux settings.
- Merges the project hooks into `~/.codex/hooks.json` and
  `~/.claude/settings.json` without removing unrelated settings or hooks.
- Registers MuxPager's local choice-question tool with installed Codex and
  Claude CLIs.
- Installs stable runtime links so the checkout can be moved and reinstalled.
- Installs the Telegram bridge, private environment file, and systemd user
  service.
- Starts Telegram automatically when a token is already configured.
- Leaves your shell startup files alone unless you ask for
  [auto-attach](#open-tmux-automatically-when-you-connect).
- Leaves Telegram out entirely if you ask for
  [the tmux console only](#use-the-tmux-console-without-telegram).

It is idempotent: rerunning it updates paths and hooks without duplicating them.
After the first install:

1. Start a new tmux session, or reload the current server with
   `tmux source-file ~/.tmux.conf`.
2. Restart any Codex and Claude processes that were already open.
3. In Codex, open `/hooks`, review the MuxPager user hooks, and trust them.
   Codex hooks are enabled by default; if you previously set
   `[features] hooks = false`, remove that override.
4. In Claude Code, open `/hooks` and confirm the MuxPager user hooks appear.
5. Run the machine checks:

```bash
scripts/doctor.sh
```

See the official [Codex hooks documentation](https://learn.chatgpt.com/docs/hooks.md)
and [Claude Code hooks documentation](https://code.claude.com/docs/en/hooks)
for the agent-specific hook controls.

### Open tmux automatically when you connect

To land in tmux every time you open a terminal on the server, opt in when
installing:

```bash
./install.sh --auto-attach
```

This adds one managed block to `~/.bashrc`, or to `~/.zshrc` when zsh is your
login shell. Each new interactive SSH terminal, including an editor's
integrated terminal connected over Remote-SSH, then attaches to your most
recently used tmux session, or starts one when none exists. Detach with
`prefix + d` to return to an ordinary shell.

Nothing happens inside tmux, on a local console, in non-interactive shells
such as `scp` or `ssh host command`, or in shells that Cursor's agent starts
for itself. Set `MUXPAGER_NO_AUTO_ATTACH=1` to skip it for a single shell.
Later `./install.sh` runs keep the choice; turn it off with
`./install.sh --no-auto-attach`.

### Use the tmux console without Telegram

To keep the sidebar, switcher, and agent status but not Telegram, install with:

```bash
./install.sh --no-telegram
```

This stops and disables the Telegram bridge service and does not set it up. It
unregisters the choice-question tool and leaves out the hooks that send a
Codex or Claude single-choice question to it, so agents ask in the terminal as
usual. The hooks stop queuing your local prompts for Telegram to mirror. Your
Telegram credentials and topic state are kept. Later `./install.sh` runs keep
the choice; turn Telegram back on with `./install.sh --telegram`. Restart
running Codex and Claude processes afterwards: each keeps the tools it started
with.

## Connect Telegram

Telegram is part of the main workflow, but its credentials must be created by
you and remain outside Git. Skip this section if you installed with
`--no-telegram`:

1. **In Telegram:** Open `@BotFather`, run `/newbot`, and create one bot for
   this project.
2. **In your terminal:** Edit `~/.config/tmux-telegram-bridge/env` and set
   `TMUX_TELEGRAM_BOT_TOKEN`.
3. **In your terminal:** Start the bridge:

   ```bash
   systemctl --user enable --now tmux-telegram-bridge
   ```

4. **In Telegram:** Direct-message your new bot with `/id`. **Back in your
   terminal:** copy the returned numeric ID into
   `TMUX_TELEGRAM_ALLOWED_USER_ID`, save the file, and restart the service:

   ```bash
   systemctl --user restart tmux-telegram-bridge
   ```

5. **In Telegram:** Create a private group containing exactly you and the bot.
   If Telegram makes you add another person to create it, remove that person
   before `/setup`.
6. **In Telegram:** Enable Topics, then make the bot an administrator with
   **Manage Topics**.
7. **In Telegram:** Send `/setup` in the group's General topic, then send
   `/status` in Control.

`General` becomes `Control`, and the bridge creates one topic for every live
Codex or Claude conversation. Text in an agent topic goes only to the pane
currently running that conversation; a 👍 confirms delivery. Completed replies
arrive as new messages in the same topic. Privacy
Mode can stay enabled because the bot is an administrator. If the bot cannot be
added to the group, use BotFather's `/setjoingroups` to allow it. Unmute the
group or its agent topics if you want phone notifications.

When Codex or Claude needs one answer from two to six choices, MuxPager posts
the question as buttons in that agent's existing topic. Tap one button and the
selection becomes the agent's next user message. The agent also writes the
question and its numbered options in its terminal reply, so you can answer
there instead by typing a number. This uses the same bot and group; no
additional BotFather setup is required.

See [docs/telegram.md](docs/telegram.md) for lifecycle behavior, testing, privacy
checks, notifications, and troubleshooting.

## Use the console

| Key | Action |
| --- | --- |
| `prefix + S` | Open the hierarchical session/window/pane switcher |
| `prefix + o` | Focus or recreate the sidebar |
| `prefix + N` | Jump to the next agent waiting for attention |
| `prefix + p` | Park the current session for later |
| `prefix + C` | Choose a repository and create a named session |

`prefix + C` first opens an fzf list of Git repositories near the MuxPager
checkout. Type part of a name such as `tig-swarm-demo`, press Enter, then enter
the new tmux session name. MuxPager creates a detached tmux session that starts
in the selected repository's own directory.

MuxPager does not create a Git branch or worktree for the session. Sessions
opened on the same repository share its working tree, including uncommitted
changes, and closing a session leaves nothing behind. An agent that should not
touch another agent's files can create and manage its own worktree.

Session names must start with a letter or number and may contain letters,
numbers, hyphens, and underscores.

Earlier development versions created a worktree per session under
`.muxpager/worktrees/`. See
[troubleshooting](docs/troubleshooting.md#a-repository-has-a-muxpagerworktrees-directory)
to remove them.

Inside the sidebar, select a session, window, or pane and press `p` to park or
unpark that exact target. In the popup switcher, use `Ctrl-P`. Sending a new
prompt to a parked agent also unparks it.

The interface uses these semantics:

| Indicator | Meaning |
| --- | --- |
| yellow spinner | A live agent is working, including waiting on a subprocess |
| red `?` | A live agent is asking for input or waiting at its prompt |
| green `✓` | No live agent is present; the pane is a normal shell or program |
| `P` | The target is parked |

In the Telegram `Control` topic:

- `/sync` reconciles topics with live tmux agents immediately.
- `/status` lists live agents and their states.
- `/new [SEARCH]` searches Git repositories beneath the configured root
  (`/root` on this server), then starts a new Codex or Claude conversation in
  the selected repository and opens its topic.
- `/resume [SEARCH]` finds a closed conversation, starts its exact agent session
  in a new dedicated tmux session, and reopens its existing Telegram topic.
- `/prune legacy` previews closed position-based Codex/Claude topics left by an
  older MuxPager release, then offers an explicit confirmation before
  permanently deleting their Telegram history and local mappings.
- `/help` displays the bot command guide.

## How it works

Agent hooks record lifecycle state and stable conversation IDs, queue exact
locally submitted prompts, and cache exact final messages under
`~/.cache/tmux-agent-status`. The collector
validates those records against the live tmux pane process tree. The sidebar,
switcher, status line, and Telegram bridge all consume that validated state.

`bin/muxpager-agent-list` is the stable integration boundary. It emits one
tab-separated row per live agent pane; Telegram does not depend directly on
collector internals.

See [docs/architecture.md](docs/architecture.md) for the data flow, state model,
and extension boundary.

## Security

- The bridge accepts messages only from one configured Telegram user ID.
- `/setup` requires a private forum supergroup containing exactly the user and
  bot, with no public username.
- Telegram text is loaded into a private tmux buffer, the destination pane is
  revalidated, and the buffer is pasted literally. It is never interpolated
  into a shell command.
- Messages are rejected when the mapped agent has exited, even if its Bash pane
  remains open.
- Local prompt queue files use mode `0600`, are removed after Telegram accepts
  them, and contain the complete prompt text. Treat the private Telegram group
  as part of the prompt-data trust boundary.
- Bot credentials and learned topic IDs live in mode-`0600` files outside the
  repository.

Do not paste a bot token into an issue, commit, terminal command argument, or
chat transcript. See [docs/security.md](docs/security.md) for the complete trust
model and incident steps.

## Update or remove

Pull project updates and rerun the installer:

```bash
git pull
./install.sh
```

To remove managed tmux configuration, agent hooks, the auto-attach block, the
local agent choice-tool registrations, runtime links, and the Telegram service:

```bash
./uninstall.sh
```

The uninstaller preserves Telegram credentials, topic state, and choice
history. It also preserves all unrelated tmux, shell, Codex, and Claude
settings.

The agent-status core is vendored from `samleeney/tmux-agent-status` with
`git subtree`. Maintainers can refresh it with:

```bash
git remote add upstream https://github.com/samleeney/tmux-agent-status.git
git subtree pull --prefix plugins/tmux-agent-status upstream main --squash
```

## Develop

Run the complete local validation:

```bash
tests/run-all.sh
```

The suite covers the Telegram bridge, relocated installations, safe
install/uninstall behavior, and the vendored plugin's shell regressions.

For common failures, see [docs/troubleshooting.md](docs/troubleshooting.md).
For pre-release fault modes and hardening work, see
[docs/release-readiness.md](docs/release-readiness.md).

The project is released under the [MIT License](LICENSE). The vendored
agent-status core retains upstream attribution in
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
