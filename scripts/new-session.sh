#!/usr/bin/env bash

# Create a detached tmux session that starts in the requested directory.
# MuxPager deliberately creates no Git branch or worktree for it: sessions
# opened on one checkout share its working tree, and an agent that needs
# isolation manages its own worktrees.

set -uo pipefail

TMUX_BIN="${MUXPAGER_TMUX_BIN:-tmux}"
SOURCE_PANE="${TMUX_PANE:-}"
SOURCE_SESSION=""
SESSION_NAME=""
SOURCE_CWD=""
PROMPT_OPTION="@muxpager-new-session-name"
PROMPT_CWD_OPTION="@muxpager-new-session-cwd"

usage() {
    cat <<'EOF'
Usage:
  new-session.sh
  new-session.sh --name SESSION --cwd DIRECTORY [--source-pane PANE]
  new-session.sh --source-session SESSION_ID

With no arguments, the script reads the session name stored by MuxPager's tmux
prompt and resolves the source directory from that pane. --source-session reads
both values from the stable session-scoped prompt handoff.
EOF
}

tmux_cmd() {
    "$TMUX_BIN" "$@"
}

notify() {
    local message="$1"
    if [ -n "$SOURCE_PANE" ]; then
        tmux_cmd display-message -d 7000 -t "$SOURCE_PANE" "MuxPager: $message" \
            >/dev/null 2>&1 || true
    elif [ -n "$SOURCE_SESSION" ]; then
        tmux_cmd display-message -d 7000 -t "$SOURCE_SESSION:" "MuxPager: $message" \
            >/dev/null 2>&1 || true
    else
        tmux_cmd display-message -d 7000 "MuxPager: $message" \
            >/dev/null 2>&1 || true
    fi
}

fail() {
    local message="$1"
    notify "$message"
    printf 'MuxPager: %s\n' "$message" >&2
    exit 1
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --name)
            [ "$#" -ge 2 ] || fail "--name requires a value"
            SESSION_NAME="$2"
            shift 2
            ;;
        --cwd)
            [ "$#" -ge 2 ] || fail "--cwd requires a value"
            SOURCE_CWD="$2"
            shift 2
            ;;
        --source-pane)
            [ "$#" -ge 2 ] || fail "--source-pane requires a value"
            SOURCE_PANE="$2"
            shift 2
            ;;
        --source-session)
            [ "$#" -ge 2 ] || fail "--source-session requires a value"
            SOURCE_SESSION="$2"
            SOURCE_PANE=""
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            fail "unknown argument: $1"
            ;;
    esac
done

# The live binding writes into session-scoped options rather than interpolating
# user input into a shell command. A session remains stable even if the sidebar
# pane that opened the prompt is rebuilt before Enter is pressed.
if [ -n "$SOURCE_SESSION" ]; then
    if [ -z "$SESSION_NAME" ]; then
        SESSION_NAME=$(tmux_cmd show-option -qv -t "$SOURCE_SESSION:" \
            "$PROMPT_OPTION" 2>/dev/null || true)
    fi
    if [ -z "$SOURCE_CWD" ]; then
        SOURCE_CWD=$(tmux_cmd show-option -qv -t "$SOURCE_SESSION:" \
            "$PROMPT_CWD_OPTION" 2>/dev/null || true)
    fi
    tmux_cmd set-option -u -t "$SOURCE_SESSION:" "$PROMPT_OPTION" \
        >/dev/null 2>&1 || true
    tmux_cmd set-option -u -t "$SOURCE_SESSION:" "$PROMPT_CWD_OPTION" \
        >/dev/null 2>&1 || true
fi

# Keep the pane-scoped handoff for compatibility with direct helper callers.
if [ -z "$SESSION_NAME" ] && [ -z "$SOURCE_SESSION" ]; then
    [ -n "$SOURCE_PANE" ] || fail "cannot identify the source tmux pane"
    SESSION_NAME=$(tmux_cmd show-option -pqv -t "$SOURCE_PANE" "$PROMPT_OPTION" 2>/dev/null || true)
    tmux_cmd set-option -pu -t "$SOURCE_PANE" "$PROMPT_OPTION" >/dev/null 2>&1 || true
fi

if [ -z "$SOURCE_CWD" ] && [ -z "$SOURCE_SESSION" ]; then
    [ -n "$SOURCE_PANE" ] || fail "cannot identify the source tmux pane"
    SOURCE_CWD=$(tmux_cmd display-message -p -t "$SOURCE_PANE" '#{pane_current_path}' 2>/dev/null || true)
fi

[ -n "$SESSION_NAME" ] || exit 0

# tmux target syntax makes ':' and '.' ambiguous, and session names are also
# used in status file names. A compact portable alphabet keeps both
# predictable.
case "$SESSION_NAME" in
    [[:alnum:]]*) ;;
    *) fail "session names must start with a letter or number" ;;
esac
case "$SESSION_NAME" in
    *[![:alnum:]_-]*)
        fail "session names may contain only letters, numbers, '-' and '_'"
        ;;
esac
if [ "${#SESSION_NAME}" -gt 64 ]; then
    fail "session names must be 64 characters or fewer"
fi

if tmux_cmd has-session -t "=$SESSION_NAME" 2>/dev/null; then
    fail "session '$SESSION_NAME' already exists"
fi

[ -d "$SOURCE_CWD" ] || fail "source directory no longer exists: $SOURCE_CWD"
SOURCE_CWD=$(cd "$SOURCE_CWD" 2>/dev/null && pwd -P) || \
    fail "cannot access source directory: $SOURCE_CWD"

if ! tmux_cmd new-session -d -s "$SESSION_NAME" -c "$SOURCE_CWD"; then
    fail "could not create tmux session '$SESSION_NAME'"
fi
notify "created session '$SESSION_NAME' in $SOURCE_CWD"
printf 'session=%s\ndirectory=%s\n' "$SESSION_NAME" "$SOURCE_CWD"
