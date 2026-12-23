#!/usr/bin/env bash

# A local prompt is queued only for the Telegram bridge to mirror. With
# Telegram turned off by ./install.sh --no-telegram nothing collects the queue,
# so the hook must not write prompt text to disk at all.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

TEST_HOME="$TMP_DIR/home"
FAKE_BIN="$TMP_DIR/bin"
PANE_DIR="$TEST_HOME/.cache/tmux-agent-status/panes"
INSTALL_RECORD="$TEST_HOME/.config/muxpager/install.json"

mkdir -p "$FAKE_BIN" "$PANE_DIR" "$(dirname "$INSTALL_RECORD")"

cat > "$FAKE_BIN/tmux" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "display-message" ] && [ "${2:-}" = "-p" ] && \
    [ "${3:-}" = "#{session_name}" ]; then
    echo "prompt-cache"
    exit 0
fi
exit 1
EOF
chmod +x "$FAKE_BIN/tmux"

submit_prompt() {
    printf '%s\n' \
        '{"hook_event_name":"UserPromptSubmit","session_id":"claude-session-1","prompt":"A local prompt."}' |
        env -u XDG_CONFIG_HOME \
            PATH="$FAKE_BIN:$PATH" \
            HOME="$TEST_HOME" \
            TMUX="/tmp/tmux-test,4242,0" \
            TMUX_PANE="%1" \
            "$REPO_DIR/hooks/better-hook.sh" UserPromptSubmit
}

queued_prompts() {
    find "$PANE_DIR" -type f -name '*.prompt' | wc -l | tr -d ' '
}

printf '{"telegram": false}\n' > "$INSTALL_RECORD"
submit_prompt
if [ "$(queued_prompts)" != "0" ]; then
    echo "Assertion failed: a prompt was queued although Telegram is off" >&2
    exit 1
fi

printf '{"telegram": true}\n' > "$INSTALL_RECORD"
submit_prompt
if [ "$(queued_prompts)" != "1" ]; then
    echo "Assertion failed: a prompt should be queued while Telegram is on" >&2
    exit 1
fi

# An install from before the option existed has no "telegram" key: still on.
printf '{}\n' > "$INSTALL_RECORD"
submit_prompt
if [ "$(queued_prompts)" != "2" ]; then
    echo "Assertion failed: an older install record should keep Telegram on" >&2
    exit 1
fi

echo "Prompt cache Telegram-off regression checks passed"
