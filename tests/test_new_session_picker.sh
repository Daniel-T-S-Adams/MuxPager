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

init_repo() {
    local repository="$1"
    mkdir -p "$repository"
    git -C "$repository" init -q
    git -C "$repository" config user.name MuxPager-Test
    git -C "$repository" config user.email muxpager@example.invalid
    git -C "$repository" commit --allow-empty -qm initial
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

WORKSPACE="$TEST_ROOT/workspace with spaces"
SOURCE_REPO="$WORKSPACE/MuxPager"
TARGET_REPO="$WORKSPACE/tig-swarm-demo"
NESTED_REPO="$TARGET_REPO/tig-monorepo"
init_repo "$SOURCE_REPO"
init_repo "$TARGET_REPO"
init_repo "$NESTED_REPO"

list_repositories() {
    MUXPAGER_ROOT="$SOURCE_REPO" \
        "$PROJECT_ROOT/scripts/new-session-picker.sh" \
        --cwd "$SOURCE_REPO" --workspace-root "$WORKSPACE" --list
}

repository_list="$(list_repositories)"
for expected_repo in "$SOURCE_REPO" "$TARGET_REPO" "$NESTED_REPO"; do
    if ! grep -Fxq "$expected_repo" <<<"$repository_list"; then
        echo "repository picker did not discover $expected_repo" >&2
        exit 1
    fi
done

target_branches() {
    git -C "$TARGET_REPO" for-each-ref --format='%(refname)' refs/heads
}
TARGET_BRANCHES_BEFORE="$(target_branches)"

tmux_test -f /dev/null new-session -d -s origin -c "$SOURCE_REPO"
TMUX="$TMUX_SOCKET,0,0" TMUX_PANE= \
    "$PROJECT_ROOT/scripts/new-session-picker.sh" \
    --cwd "$SOURCE_REPO" \
    --workspace-root "$WORKSPACE" \
    --repo "$TARGET_REPO" \
    --name Swarm_Feature >/dev/null

assert_pane_path Swarm_Feature \
    "$TARGET_REPO" \
    "an explicitly selected repository should be the new session directory"

# Exercise the interactive selection path with a deterministic fzf stand-in.
FAKE_BIN="$TEST_ROOT/bin"
mkdir -p "$FAKE_BIN"
cat >"$FAKE_BIN/fzf" <<'EOF'
#!/usr/bin/env bash
grep -Fx "$MUXPAGER_TEST_REPOSITORY"
EOF
chmod +x "$FAKE_BIN/fzf"

printf 'Picker_Feature\n' | \
    PATH="$FAKE_BIN:$PATH" \
    MUXPAGER_TEST_REPOSITORY="$TARGET_REPO" \
    MUXPAGER_ROOT="$SOURCE_REPO" \
    TMUX="$TMUX_SOCKET,0,0" \
    TMUX_PANE= \
        "$PROJECT_ROOT/scripts/new-session-picker.sh" \
        --cwd "$SOURCE_REPO" --workspace-root "$WORKSPACE" >/dev/null

assert_pane_path Picker_Feature \
    "$TARGET_REPO" \
    "the fzf-selected repository should be the new session directory"

# Both sessions share the selected checkout. MuxPager leaves every repository
# as it found it: no managed directory, branch, or worktree.
for repository in "$SOURCE_REPO" "$TARGET_REPO"; do
    if [ -e "$repository/.muxpager" ]; then
        echo "session creation must not add a managed directory to $repository" >&2
        exit 1
    fi
done
assert_eq \
    "$(target_branches)" \
    "$TARGET_BRANCHES_BEFORE" \
    "session creation must not add a branch to the selected repository"
assert_eq \
    "$(git -C "$TARGET_REPO" worktree list --porcelain | grep -c '^worktree ')" \
    "1" \
    "session creation must not add a worktree to the selected repository"

# A worktree an agent creates for itself belongs to its repository: the picker
# keeps offering that repository once and never offers the worktree.
AGENT_WORKTREE="$TARGET_REPO/.claude/worktrees/agent-task"
git -C "$TARGET_REPO" worktree add -q -b agent-task "$AGENT_WORKTREE"
repository_list="$(list_repositories)"
assert_eq \
    "$(grep -Fxc "$TARGET_REPO" <<<"$repository_list")" \
    "1" \
    "repository discovery should list each primary checkout once"
if grep -Fxq "$AGENT_WORKTREE" <<<"$repository_list"; then
    echo "repository discovery must not list a linked worktree as a repository" >&2
    exit 1
fi

echo "repository-selecting session creation checks passed"
