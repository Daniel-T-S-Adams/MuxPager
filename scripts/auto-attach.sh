# shellcheck shell=sh
#
# Open tmux automatically when an interactive terminal connects over SSH.
#
# This file is SOURCED from ~/.bashrc or ~/.zshrc by the managed block that
# `./install.sh --auto-attach` adds; it is never executed. It therefore must
# stay valid in both Bash and zsh, must not exit, and must not leave helper
# names behind in the user's shell.
#
# tmux is started as a child, not with exec: detaching (prefix + d) returns to
# an ordinary shell, and a broken tmux can never lock anyone out of the server.

__muxpager_auto_attach() {
    # Only interactive shells that own a real terminal on both ends. This
    # excludes scp, rsync, `ssh host command`, cron, and tool-spawned shells.
    case $- in
        *i*) ;;
        *) return 0 ;;
    esac
    [ -t 0 ] && [ -t 1 ] || return 0

    # Already inside tmux: attaching again would nest the session in itself.
    [ -z "${TMUX:-}" ] || return 0

    # Per-shell opt-out, e.g. `MUXPAGER_NO_AUTO_ATTACH=1 bash`.
    [ -z "${MUXPAGER_NO_AUTO_ATTACH:-}" ] || return 0

    # Remote terminals only. A local console stays a plain shell so that a
    # provider's rescue console is unaffected. Editor terminals opened over
    # Remote-SSH set SSH_CONNECTION but not SSH_TTY, so accept either.
    [ -n "${SSH_CONNECTION:-}${SSH_TTY:-}" ] || return 0

    # Shells an editor starts for itself rather than for a person: Cursor's
    # agent command runner and the VS Code/Cursor login-environment probe.
    [ -z "${CURSOR_AGENT:-}" ] || return 0
    [ -z "${VSCODE_RESOLVING_ENVIRONMENT:-}" ] || return 0

    command -v tmux >/dev/null 2>&1 || return 0

    if tmux has-session 2>/dev/null; then
        tmux attach-session
    else
        tmux new-session
    fi
}

__muxpager_auto_attach
unset -f __muxpager_auto_attach
