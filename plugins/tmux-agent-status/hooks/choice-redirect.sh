#!/usr/bin/env bash

# Native terminal choice menus cannot be answered safely through Telegram.
# Exact PreToolUse matchers route the model to MuxPager's shared MCP tool,
# which shows its buttons only in Telegram, so the model is also asked to
# write the question in its reply for a user who is reading the terminal.

cat >/dev/null 2>&1 || true

printf '%s\n' \
    '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"Use the MuxPager MCP ask_choice tool for this single-choice question. Its buttons appear only in Telegram, so then write the question and its numbered options in your reply for a user reading the terminal, and end the turn. The answer will arrive as the next user message."}}'
