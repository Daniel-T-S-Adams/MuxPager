#!/usr/bin/env bash

set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_ROOT="$(mktemp -d)"
TMUX_SOCKET="$TEST_ROOT/tmux.sock"

cleanup() {
    tmux -S "$TMUX_SOCKET" kill-server 2>/dev/null || true
    rm -rf "$TEST_ROOT"
}
trap cleanup EXIT

tmux_test() {
    tmux -S "$TMUX_SOCKET" "$@"
}

run_new_session() {
    TMUX="$TMUX_SOCKET,0,0" TMUX_PANE= \
        "$PROJECT_ROOT/scripts/new-session.sh" "$@"
}

assert_eq() {
    local actual="$1" expected="$2" message="$3"
    if [ "$actual" != "$expected" ]; then
        printf 'Assertion failed: %s\nExpected: %s\nActual:   %s\n' \
            "$message" "$expected" "$actual" >&2
        exit 1
    fi
}

# tmux reads a pane's path from its child process. That process has not always
# changed into its start directory by the time the session-creating command
# returns, so wait for the path to settle instead of sampling it once.
assert_pane_path() {
    local session="$1" expected="$2" message="$3" actual="" _attempt
    for _attempt in $(seq 1 50); do
        actual="$(tmux_test list-panes -t "=$session" \
            -F '#{pane_current_path}' 2>/dev/null || true)"
        [ "$actual" = "$expected" ] && return 0
        sleep 0.1
    done
    assert_eq "$actual" "$expected" "$message"
}

# Everything a managed worktree would change in a repository: its commit,
# branches, linked worktrees, pending changes, private exclude file, and the
# directory earlier MuxPager versions created.
repo_snapshot() {
    local repository="$1"
    git -C "$repository" rev-parse HEAD
    git -C "$repository" for-each-ref --format='%(refname) %(objectname)' refs/heads
    git -C "$repository" worktree list --porcelain
    git -C "$repository" status --short
    cat "$(git -C "$repository" rev-parse --path-format=absolute \
        --git-path info/exclude)" 2>/dev/null || true
    if [ -e "$repository/.muxpager" ]; then
        echo "has a .muxpager directory"
    fi
}

REPO="$TEST_ROOT/repo with spaces"
mkdir -p "$REPO/src/api"
git -C "$REPO" init -q
git -C "$REPO" config user.name MuxPager-Test
git -C "$REPO" config user.email muxpager@example.invalid
touch "$REPO/src/api/tracked.txt"
git -C "$REPO" add src/api/tracked.txt
git -C "$REPO" commit -qm initial

# A linked worktree of the kind an agent creates for itself.
AGENT_WORKTREE="$TEST_ROOT/agent worktree"
git -C "$REPO" worktree add -q -b agent-task "$AGENT_WORKTREE"

REPO_BEFORE="$(repo_snapshot "$REPO")"

tmux_test -f /dev/null new-session -d -s origin -c "$REPO/src/api"
SOURCE_PANE="$(tmux_test list-panes -t origin -F '#{pane_id}')"
assert_pane_path origin \
    "$REPO/src/api" \
    "the source session should settle in its start directory"

# Exercise the helper's backward-compatible pane-scoped handoff. The new
# session starts in the source pane's exact directory, not at the checkout root.
tmux_test set-option -p -t "$SOURCE_PANE" \
    @muxpager-new-session-name Feature_One
tmux_test run-shell -b -t "$SOURCE_PANE" \
    "\"$PROJECT_ROOT/scripts/new-session.sh\" --source-pane \"$SOURCE_PANE\""
for _attempt in $(seq 1 50); do
    tmux_test has-session -t '=Feature_One' 2>/dev/null && break
    sleep 0.1
done
if ! tmux_test has-session -t '=Feature_One' 2>/dev/null; then
    echo "Assertion failed: the tmux run-shell binding did not create the session" >&2
    exit 1
fi

assert_pane_path Feature_One \
    "$REPO/src/api" \
    "the new session should start in the source pane's directory"
assert_eq \
    "$(tmux_test show-option -pqv -t "$SOURCE_PANE" @muxpager-new-session-name)" \
    "" \
    "the prompt handoff option should be consumed"

# The interactive prompt may be opened from a sidebar pane which is rebuilt
# before Enter is pressed. Its session-scoped handoff must remain usable after
# that exact source pane has disappeared.
tmux_test new-session -d -s prompt-race -c "$REPO/src/api"
PROMPT_SESSION="$(tmux_test display-message -p -t '=prompt-race:' '#{session_id}')"
STALE_PANE="$(tmux_test list-panes -t '=prompt-race' -F '#{pane_id}')"
tmux_test split-window -d -t "$STALE_PANE" -c "$REPO"
tmux_test set-option -t "$PROMPT_SESSION:" \
    @muxpager-new-session-name Session_Handoff
tmux_test set-option -t "$PROMPT_SESSION:" \
    @muxpager-new-session-cwd "$REPO/src/api"
tmux_test kill-pane -t "$STALE_PANE"
run_new_session --source-session "$PROMPT_SESSION" >/dev/null
assert_pane_path Session_Handoff \
    "$REPO/src/api" \
    "session handoff should survive deletion of the pane that opened the prompt"
assert_eq \
    "$(tmux_test show-option -qv -t "$PROMPT_SESSION:" @muxpager-new-session-name)" \
    "" \
    "the session-scoped name handoff should be consumed"
assert_eq \
    "$(tmux_test show-option -qv -t "$PROMPT_SESSION:" @muxpager-new-session-cwd)" \
    "" \
    "the session-scoped cwd handoff should be consumed"

# Sessions opened on one checkout share its working tree.
run_new_session --name second-session --cwd "$REPO" >/dev/null
assert_pane_path second-session \
    "$REPO" \
    "a second session on the same checkout should start in that checkout"

# A session started inside a worktree that something else created stays in that
# exact directory: MuxPager neither moves it nor adds a worktree of its own.
run_new_session --name in-agent-worktree --cwd "$AGENT_WORKTREE/src/api" >/dev/null
assert_pane_path in-agent-worktree \
    "$AGENT_WORKTREE/src/api" \
    "a session started inside an existing worktree should stay there"

assert_eq \
    "$(repo_snapshot "$REPO")" \
    "$REPO_BEFORE" \
    "creating sessions must not add branches, worktrees, or files to the repository"

# Directories outside Git work the same way.
PLAIN_DIR="$TEST_ROOT/plain directory"
mkdir -p "$PLAIN_DIR"
plain_output="$(run_new_session --name plain-session --cwd "$PLAIN_DIR")"
assert_pane_path plain-session \
    "$PLAIN_DIR" \
    "non-Git sessions should start in the requested directory"
assert_eq \
    "$plain_output" \
    "$(printf 'session=plain-session\ndirectory=%s' "$PLAIN_DIR")" \
    "the helper should report the session and the directory it started in"

# A repository without commits needs nothing from Git either.
UNBORN_REPO="$TEST_ROOT/unborn"
git -C "$TEST_ROOT" init -q "$UNBORN_REPO"
run_new_session --name unborn-session --cwd "$UNBORN_REPO" >/dev/null
assert_pane_path unborn-session \
    "$UNBORN_REPO" \
    "a repository without commits should still host a session"

if run_new_session --name 'bad:name' --cwd "$REPO" >/dev/null 2>&1; then
    echo "Assertion failed: ambiguous tmux session names should be rejected" >&2
    exit 1
fi
if run_new_session --name Feature_One --cwd "$REPO" >/dev/null 2>&1; then
    echo "Assertion failed: duplicate tmux session names should be rejected" >&2
    exit 1
fi
if run_new_session --name missing-directory --cwd "$TEST_ROOT/missing" >/dev/null 2>&1; then
    echo "Assertion failed: a missing start directory should be rejected" >&2
    exit 1
fi
if tmux_test has-session -t '=missing-directory' 2>/dev/null; then
    echo "Assertion failed: a rejected request must not create a session" >&2
    exit 1
fi

echo "session creation checks passed"
