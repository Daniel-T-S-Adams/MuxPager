#!/usr/bin/env bash

# Shared data collection logic for the sidebar.
# Sourced by sidebar-collector.sh (daemon) and optionally sidebar.sh (fallback).
#
# Requires the caller to:
#   - source lib/session-status.sh (for status-directory constants)
#   - declare global: ENTRIES, SEL_NAMES, SEL_TYPES, PANE_COUNTS (associative),
#     KNOWN_AGENTS (associative), LIVE_PANES (associative),
#     SESS_START, _COLLECT_TICK, _LAST_STATUS_MTIME
#
# Populates: ENTRIES[], SEL_NAMES[], SEL_TYPES[], PANE_COUNTS[], SESS_START,
#            SUMMARY_WORKING, SUMMARY_DONE, SUMMARY_TOTAL, SUMMARY_HAS_WORKING
# Persists across calls: LIVE_PANES[]
# Sets _COLLECT_CHANGED=1 when data was rebuilt, 0 when skipped (no changes).

[[ -n "${_COLLECT_LIB_LOADED:-}" ]] && return 0
_COLLECT_LIB_LOADED=1

# ─── State priority ───────────────────────────────────────────────
_state_pri() {
    case "$1" in
        working) echo 4 ;; ask)     echo 3 ;;
        done)    echo 2 ;; parked)  echo 1 ;; *)       echo 0 ;;
    esac
}

# Map a managed worktree path back to the equivalent directory in its primary
# checkout. Earlier MuxPager versions created .muxpager/worktrees and Claude
# uses .claude/worktrees; sessions in either remain grouped beneath their
# parent session.
_worktree_origin_paths() {
    local cwd="$1"
    local marker="" repo_root="" remainder="" source_cwd=""

    case "$cwd" in
        */.muxpager/worktrees/*) marker="/.muxpager/worktrees/" ;;
        */.claude/worktrees/*)   marker="/.claude/worktrees/" ;;
        *) return 1 ;;
    esac

    repo_root="${cwd%%"$marker"*}"
    remainder="${cwd#"$repo_root$marker"}"
    source_cwd="$repo_root"
    case "$remainder" in
        */*) source_cwd="$repo_root/${remainder#*/}" ;;
    esac

    printf '%s\t%s\n' "$source_cwd" "$repo_root"
}

# Hook-written identity files bridge the very short startup interval before a
# new agent appears in the process snapshot. After that grace, process liveness
# is authoritative: a marker alone must not turn a shell into an agent pane.
_agent_marker_is_fresh() {
    local marker="$1"
    local now mtime
    printf -v now '%(%s)T' -1
    if [[ "$(uname)" == "Darwin" ]]; then
        mtime=$(stat -f %m "$marker" 2>/dev/null) || return 1
    else
        mtime=$(stat -c %Y "$marker" 2>/dev/null) || return 1
    fi
    (( now - mtime < 5 ))
}

# ─── Sidebar mode (tree | agents) ─────────────────────────────────
# Set by sidebar-toggle-mode.sh. In agents mode the SESSIONS section
# only includes sessions/worktrees that have at least one agent pane,
# and every agent pane is expanded (even when a session has just one).
_sidebar_mode() {
    local mode_file="$STATUS_DIR/.sidebar-mode"
    local mode=""
    [ -f "$mode_file" ] && mode=$(<"$mode_file")
    case "$mode" in
        agents) echo agents ;;
        *)      echo tree ;;
    esac
}

# ─── Main collection ──────────────────────────────────────────────
# Claude Code fires NO hook when a turn is interrupted with ESC, so a cancelled
# agent's pane status is stuck at "working". Detect that: a Claude pane still
# marked "working" but no longer showing Claude's "esc to interrupt" footer was
# interrupted (or finished without a Stop) -> mark it done, so it renders as the
# "waiting on you" icon instead of a stuck spinner. A short grace skips
# freshly-set "working" files to avoid a false flip in the split second between
# prompt submit and the footer appearing.
_reconcile_interrupted() {
    local pane_dir="$STATUS_DIR/panes"
    local now grace f
    now=$(date +%s); grace=3
    for f in "$pane_dir"/*.status; do
        [ -f "$f" ] || continue
        [ "$(<"$f")" = "working" ] || continue
        local base="${f##*/}"; base="${base%.status}"
        [ "$(cat "$pane_dir/${base}.agent" 2>/dev/null)" = "claude" ] || continue
        local mt; mt=$(stat -c %Y "$f" 2>/dev/null) || continue
        (( now - mt < grace )) && continue
        local paneid="${base##*_}" session="${base%_*}"
        tmux capture-pane -p -t "$paneid" 2>/dev/null | grep -qi 'esc to interrupt' && continue
        echo done > "$f"
        recompute_session_status "$session"
    done
}

collect_data() {
    _reconcile_interrupted

    local SIDEBAR_MODE
    SIDEBAR_MODE=$(_sidebar_mode)

    # Quick change detection: skip full rebuild if nothing changed.
    (( ++_COLLECT_TICK >= 10 )) && { _COLLECT_TICK=0; _LAST_STATUS_MTIME=""; }
    local cur_mtime
    if [[ "$(uname)" == "Darwin" ]]; then
        cur_mtime=$(stat -f %m "$STATUS_DIR" "$PARKED_DIR" "$PANE_DIR" "$REFRESH_FILE" 2>/dev/null)
    else
        cur_mtime=$(stat -c %Y "$STATUS_DIR" "$PARKED_DIR" "$PANE_DIR" "$REFRESH_FILE" 2>/dev/null)
    fi
    local refresh_token=""
    [ -f "$REFRESH_FILE" ] && refresh_token=$(<"$REFRESH_FILE")
    cur_mtime+="|${refresh_token}"
    if [[ "$cur_mtime" == "$_LAST_STATUS_MTIME" ]]; then
        _COLLECT_CHANGED=0
        return
    fi
    _LAST_STATUS_MTIME="$cur_mtime"
    _COLLECT_CHANGED=1

    ENTRIES=()
    SEL_NAMES=()
    SEL_TYPES=()
    SUMMARY_WORKING=0
    SUMMARY_DONE=0
    SUMMARY_TOTAL=0
    SUMMARY_HAS_WORKING=0

    # ── 1+2. Session + pane data (single tmux call) ────────────
    declare -A sess_state sess_extra sess_ssh sess_seen
    declare -A sess_cwd
    declare -A pane_to_session   # pane_pid → session
    declare -A pane_to_id        # pane_pid → pane_id (e.g. %5)
    declare -A pane_to_window    # pane_id → window_index
    declare -A window_names      # session:window_index → window_name
    declare -A session_panes     # session → live non-sidebar pane IDs
    declare -A pane_commands     # pane_id → current foreground command
    local all_pane_pids=""

    local _tab=$'\t'
    local pane_rows
    pane_rows=$(tmux list-panes -a -F "#{session_name}${_tab}#{pane_id}${_tab}#{pane_current_path}${_tab}#{pane_pid}${_tab}#{window_index}${_tab}#{window_name}${_tab}#{pane_current_command}${_tab}#{pane_title}" 2>/dev/null || true)
    if [ -z "$pane_rows" ]; then
        # Compatibility fallback for older tmux/test fixtures. Missing command
        # and title fields simply use the shell label and cannot identify a
        # sidebar pane, but agent liveness remains correct.
        pane_rows=$(tmux list-panes -a -F "#{session_name}${_tab}#{pane_id}${_tab}#{pane_current_path}${_tab}#{pane_pid}${_tab}#{window_index}${_tab}#{window_name}" 2>/dev/null || true)
    fi
    while IFS=$'\t' read -r sname pane_id pcwd ppid win_idx win_name pane_command pane_title; do
        [ -z "$sname" ] && continue

        [[ -z "${sess_cwd[$sname]:-}" ]] && sess_cwd[$sname]="$pcwd"
        if [ "$pane_title" != "agent-sidebar" ]; then
            pane_to_session[$ppid]="$sname"
            pane_to_id[$ppid]="$pane_id"
            pane_to_window[$pane_id]="$win_idx"
            pane_commands[$pane_id]="${pane_command:-shell}"
            session_panes[$sname]+="$pane_id "
            window_names["${sname}:${win_idx}"]="$win_name"
            all_pane_pids+="$ppid "
        fi

        [[ -n "${sess_seen[$sname]:-}" ]] && continue
        sess_seen[$sname]=1

        local state="noagent" extra="" is_ssh="" status=""

        if session_is_fully_parked "$sname"; then
            status="parked"
        elif [ -f "$STATUS_DIR/${sname}-remote.status" ]; then
            status=$(<"$STATUS_DIR/${sname}-remote.status")
            is_ssh="ssh"
        fi
        if [ -f "$STATUS_DIR/${sname}.status" ]; then
            status=$(<"$STATUS_DIR/${sname}.status")
        fi
        if [ "$status" = "wait" ]; then
            status="done"
            write_session_status "$sname" "done"
        fi
        if [ "$status" = "parked" ] && ! session_is_fully_parked "$sname"; then
            status=""
        fi
        [ -n "$status" ] && state="$status"
        rm -f "$STATUS_DIR/${sname}.unread" "$STATUS_DIR/${sname}-remote.unread" 2>/dev/null

        sess_state[$sname]="$state"
        sess_extra[$sname]="$extra"
        sess_ssh[$sname]="$is_ssh"
    done <<< "$pane_rows"

    # ── 3. Worktree detection ────────────────────────────────────
    declare -A worktree_parent worktree_children

    declare -A root_to_session
    for sname in "${!sess_cwd[@]}"; do
        local cwd="${sess_cwd[$sname]}"
        if ! _worktree_origin_paths "$cwd" >/dev/null; then
            root_to_session[$cwd]="$sname"
        fi
    done

    for sname in "${!sess_cwd[@]}"; do
        local cwd="${sess_cwd[$sname]}"
        local origin_paths="" source_cwd="" repo_root="" parent=""
        origin_paths=$(_worktree_origin_paths "$cwd") || continue
        IFS=$'\t' read -r source_cwd repo_root <<< "$origin_paths"
        parent="${root_to_session[$source_cwd]:-${root_to_session[$repo_root]:-}}"
        if [ -n "$parent" ] && [ "$parent" != "$sname" ]; then
            worktree_parent[$sname]="$parent"
            worktree_children[$parent]+="$sname "
        fi
    done

    # ── 4. Multi-agent pane detection ────────────────────────────
    LIVE_PANES=()
    for ppid in $all_pane_pids; do
        local pid="${pane_to_id[$ppid]:-}"
        [ -n "$pid" ] && LIVE_PANES[$pid]=1
    done

    # Rebuild known agents from usable live processes. R/S/D/I and other live
    # states count, so an agent waiting for a long-running child remains an
    # agent. Stopped, zombie, and dead roots do not count.
    KNOWN_AGENTS=()

    local pane_dir="$STATUS_DIR/panes"
    reset_agent_process_cache

    local ppid match_pid owner pid_id agent_name
    for ppid in $all_pane_pids; do
        match_pid=$(find_matching_descendant_pid "$ppid") || continue
        agent_name=$(agent_name_for_process "$match_pid" 2>/dev/null || echo "agent")
        owner="${pane_to_session[$ppid]:-}"
        pid_id="${pane_to_id[$ppid]:-}"
        [ -n "$owner" ] && [ -n "$pid_id" ] || continue
        KNOWN_AGENTS["${owner}:${pid_id}"]="$agent_name"
    done

    # A hook marker is a short-lived startup hint, not permanent proof of agent
    # presence. Prune old markers when no usable agent process remains.
    declare -A stale_agent_sessions=()
    local agent_file=""
    for agent_file in "$pane_dir/"*.agent; do
        [ -f "$agent_file" ] || continue
        local bname key
        bname=$(basename "$agent_file" .agent)
        pid_id="${bname##*_}"
        owner="${bname%_${pid_id}}"
        [ -n "${LIVE_PANES[$pid_id]:-}" ] || continue
        key="${owner}:${pid_id}"
        [ -n "${KNOWN_AGENTS[$key]:-}" ] && continue

        agent_name=$(<"$agent_file")
        [ -n "$agent_name" ] || continue
        if _agent_marker_is_fresh "$agent_file"; then
            KNOWN_AGENTS[$key]="$agent_name"
            continue
        fi

        stale_agent_sessions[$owner]=1
        rm -f "$agent_file" "$pane_dir/${owner}_${pid_id}.status" \
            "$pane_dir/${owner}_${pid_id}.conversation"
        rm -f "$PARKED_DIR/${owner}_${pid_id}.parked"
    done

    # Build sess_agents from KNOWN_AGENTS + per-pane status files.
    declare -A sess_agents
    declare -A pane_agent_name pane_agent_status
    for key in "${!KNOWN_AGENTS[@]}"; do
        owner="${key%%:*}"
        pid_id="${key#*:}"
        agent_name="${KNOWN_AGENTS[$key]}"
        local pane_status=""
        local pane_file="$pane_dir/${owner}_${pid_id}.status"
        if [ -f "$pane_file" ]; then
            pane_status=$(<"$pane_file")
        fi
        # Check the per-pane parked override.
        [ -f "$PARKED_DIR/${owner}_${pid_id}.parked" ] && pane_status="parked"
        [ -z "$pane_status" ] && pane_status="${sess_state[$owner]:-done}"
        sess_agents[$owner]+="${pid_id}:${agent_name}:${pane_status} "
        pane_agent_name[$key]="$agent_name"
        pane_agent_status[$key]="$pane_status"
    done

    # If stale metadata was the session's only evidence of a local agent, make
    # the session genuinely agent-free. Explicit park and remote states remain
    # user-controlled.
    for owner in "${!stale_agent_sessions[@]}"; do
        [ -n "${sess_agents[$owner]:-}" ] && continue
        [ -n "${sess_ssh[$owner]:-}" ] && continue
        [ "${sess_state[$owner]:-noagent}" = "parked" ] && continue
        sess_state[$owner]="noagent"
        rm -f "$STATUS_DIR/${owner}.status"
    done

    # ── 5. Re-derive session state from per-pane statuses ──────
    for sname in "${!sess_agents[@]}"; do
        local cur_st="${sess_state[$sname]}"
        [[ "$cur_st" == "parked" ]] && continue
        local best_pri=-1 best_st="$cur_st"
        if [ -n "${stale_agent_sessions[$sname]:-}" ]; then
            best_pri=0
            best_st="noagent"
        else
            best_pri=$(_state_pri "$best_st" 2>/dev/null || echo 0)
        fi
        for ap in ${sess_agents[$sname]}; do
            local rest="${ap#*:}"; rest="${rest#*:}"
            local ps="${rest%%:*}"
            local pp
            pp=$(_state_pri "$ps" 2>/dev/null || echo 0)
            if (( pp > best_pri )); then
                best_pri=$pp; best_st="$ps"
            fi
        done
        sess_state[$sname]="$best_st"
        if [ -n "${stale_agent_sessions[$sname]:-}" ] && [ -z "${sess_ssh[$sname]:-}" ]; then
            write_session_status "$sname" "$best_st"
        fi
    done

    # ── 5a. Shared status-line summary counts ────────────────────
    for sname in "${!sess_state[@]}"; do
        case "${sess_state[$sname]}" in
            working)
                ((SUMMARY_WORKING++))
                ((SUMMARY_TOTAL++))
                SUMMARY_HAS_WORKING=1
                ;;
            done|ask)
                ((SUMMARY_DONE++))
                ((SUMMARY_TOTAL++))
                ;;
            *)
                ;;
        esac
    done

    # ── 5b. Compute per-session pane counts ─────────────────────
    PANE_COUNTS=()
    for sname in "${!sess_agents[@]}"; do
        local agents="${sess_agents[$sname]}"
        local pw=0 pd=0 pa=0 count=0
        local seen=""
        for ap in $agents; do
            local pid="${ap%%:*}"
            [[ " $seen " == *" $pid "* ]] && continue
            seen+="$pid "
            local rest="${ap#*:}"; local ps="${rest#*:}"
            case "$ps" in
                working) ((pw++)) ;; done) ((pd++)) ;; ask) ((pa++)) ;;
            esac
            ((count++))
        done
        (( count > 1 )) && PANE_COUNTS[$sname]="${pw}:${pd}:${pa}"
    done

    # ── 6. Collapse single-worktree parents ────────────────────
    for parent in "${!worktree_children[@]}"; do
        local children=(${worktree_children[$parent]})
        if (( ${#children[@]} < 2 )); then
            for child in "${children[@]}"; do
                unset "worktree_parent[$child]"
            done
            unset "worktree_children[$parent]"
        fi
    done

    # ── 7. Compute effective state (bubble-up) ─────────────────
    declare -A eff_state
    for sname in "${!sess_state[@]}"; do
        eff_state[$sname]="${sess_state[$sname]}"
    done
    for parent in "${!worktree_children[@]}"; do
        local best="${eff_state[$parent]}"
        local best_pri
        best_pri=$(_state_pri "$best")
        for child in ${worktree_children[$parent]}; do
            local cp
            cp=$(_state_pri "${sess_state[$child]}")
            if (( cp > best_pri )); then
                best_pri=$cp
                best="${sess_state[$child]}"
            fi
        done
        eff_state[$parent]="$best"
    done

    local all_sessions=()
    for sname in "${!sess_state[@]}"; do
        all_sessions+=("$sname")
    done
    if (( ${#all_sessions[@]} > 0 )); then
        IFS=$'\n' all_sessions=($(sort <<< "${all_sessions[*]}")); unset IFS
    fi

    # ── 8. Build ENTRIES ─────────────────────────────────────────

    _get_agent_arr() {
        local session="$1"
        local agents="${sess_agents[$session]:-}"
        _agent_result=()
        [ -z "$agents" ] && return
        local seen=""
        for ap in $agents; do
            local pid="${ap%%:*}"
            [[ " $seen " == *" $pid "* ]] && continue
            seen+="$pid "
            _agent_result+=("$ap")
        done
    }

    _get_tree_pane_arr() {
        local session="$1"
        local pid key label state
        _agent_result=()
        for pid in ${session_panes[$session]:-}; do
            key="${session}:${pid}"
            if [ -n "${pane_agent_name[$key]:-}" ]; then
                label="${pane_agent_name[$key]}"
                state="${pane_agent_status[$key]}"
            else
                label="${pane_commands[$pid]:-shell}"
                state="noagent"
            fi
            _agent_result+=("${pid}:${label}:${state}")
        done
    }

    _emit_agents() {
        local sname="$1"
        if [[ "$SIDEBAR_MODE" == "agents" ]]; then
            _get_agent_arr "$sname"
        else
            _get_tree_pane_arr "$sname"
        fi
        local agents=("${_agent_result[@]}")
        # Tree mode expands multi-pane/window sessions, including ordinary
        # shell panes. Agents mode contains only actual agent panes.
        # Agents mode expands every agent pane, even when there is only one.
        if [[ "$SIDEBAR_MODE" != "agents" ]]; then
            (( ${#agents[@]} <= 1 )) && return
        else
            (( ${#agents[@]} == 0 )) && return
        fi

        local -A win_agents=() win_seen=()
        local -a win_order=()
        for ap in "${agents[@]}"; do
            local pid="${ap%%:*}"
            local wi="${pane_to_window[$pid]:-0}"
            [[ -z "${win_seen[$wi]:-}" ]] && { win_order+=("$wi"); win_seen[$wi]=1; }
            win_agents[$wi]+="$ap "
        done

        if (( ${#win_order[@]} == 1 )); then
            local ai=0 total=${#agents[@]}
            for ap in "${agents[@]}"; do
                ((ai++))
                local pid="${ap%%:*}" r="${ap#*:}"
                local agent="${r%%:*}" st="${r#*:}"
                ENTRIES+=("P|${sname}|${pid}|${agent}|${st}|$((ai==total))")
                SEL_NAMES+=("${sname}:${pid}")
                SEL_TYPES+=("P")
            done
        else
            local nw=${#win_order[@]} wi=0
            for widx in "${win_order[@]}"; do
                ((wi++))
                local wname="${window_names[${sname}:${widx}]:-window-$widx}"
                local w_last=$((wi==nw))
                local pc=0
                for _ in ${win_agents[$widx]}; do ((pc++)); done

                if (( pc == 1 )); then
                    local ap="${win_agents[$widx]%% *}"
                    local pid="${ap%%:*}" r="${ap#*:}"
                    local st="${r#*:}"
                    ENTRIES+=("P|${sname}|${pid}|${wname}|${st}|${w_last}")
                    SEL_NAMES+=("${sname}:w${widx}")
                    SEL_TYPES+=("P")
                else
                    local best_pri=-1 best_st="noagent"
                    for wap in ${win_agents[$widx]}; do
                        local ws="${wap#*:}"; ws="${ws#*:}"
                        local wp; wp=$(_state_pri "$ws" 2>/dev/null || echo 0)
                        (( wp > best_pri )) && { best_pri=$wp; best_st="$ws"; }
                    done
                    ENTRIES+=("P|${sname}|w${widx}|${wname}|${best_st}|${w_last}")
                    SEL_NAMES+=("${sname}:w${widx}")
                    SEL_TYPES+=("P")
                    local ai=0
                    for wap in ${win_agents[$widx]}; do
                        ((ai++))
                        local pid="${wap%%:*}" r="${wap#*:}"
                        local agent="${r%%:*}" st="${r#*:}"
                        ENTRIES+=("Q|${sname}|${pid}|${agent}|${st}|$((ai==pc))|${w_last}")
                        SEL_NAMES+=("${sname}:${pid}")
                        SEL_TYPES+=("P")
                    done
                fi
            done
        fi
    }

    _emit_session() {
        local entry="$1" sname="$2"
        ENTRIES+=("$entry")
        SEL_NAMES+=("$sname")
        SEL_TYPES+=("S")

        local wt_list="${worktree_children[$sname]:-}"
        local wt_names=()
        for wt in $wt_list; do
            # In agents mode, hide worktree children that have no agents.
            if [[ "$SIDEBAR_MODE" == "agents" ]] && [[ -z "${sess_agents[$wt]:-}" ]]; then
                continue
            fi
            wt_names+=("$wt")
        done
        local wi=0
        for wt in "${wt_names[@]}"; do
            ((wi++))
            local is_last=$((wi==${#wt_names[@]}))
            ENTRIES+=("W|${wt}|${sess_state[$wt]}|${sess_extra[$wt]}|${sess_ssh[$wt]}|${is_last}")
            SEL_NAMES+=("$wt")
            SEL_TYPES+=("W")
            _emit_agents "$wt"
        done

        _emit_agents "$sname"
    }

    # ── INBOX ────────────────────────────────────────────────────
    # Customization: `set -g @agent-sidebar-inbox off` suppresses the INBOX
    # group entirely, leaving just the SESSIONS tree.
    if [[ "$SIDEBAR_MODE" != "agents" && "$(tmux show-option -gqv @agent-sidebar-inbox)" != "off" ]]; then
        local inbox=()
        for sname in "${all_sessions[@]}"; do
            session_is_fully_parked "$sname" && continue
            if [[ -n "${sess_agents[$sname]:-}" ]]; then
                _get_agent_arr "$sname"
                local arr=("${_agent_result[@]}")
                if (( ${#arr[@]} <= 1 )); then
                    local ap="${arr[0]:-}"
                    local pst="${ap#*:}"; pst="${pst#*:}"
                    [[ "$pst" == "done" || "$pst" == "ask" ]] && inbox+=("I|${sname}||${sname}|done")
                    continue
                fi

                local -A _ib_win=()
                for ap in "${arr[@]}"; do
                    local pid="${ap%%:*}"
                    local wi="${pane_to_window[$pid]:-0}"
                    _ib_win[$wi]+="$ap "
                done

                if (( ${#_ib_win[@]} == 1 )); then
                    local only_wi=""
                    for only_wi in "${!_ib_win[@]}"; do
                        break
                    done

                    local ai=0
                    local pid=""
                    while IFS= read -r pid; do
                        [ -n "$pid" ] || continue

                        local ap=""
                        local candidate=""
                        for candidate in ${_ib_win[$only_wi]}; do
                            [ "${candidate%%:*}" = "$pid" ] || continue
                            ap="$candidate"
                            break
                        done
                        [ -n "$ap" ] || continue

                        ((ai++))
                        local r="${ap#*:}"
                        local aname="${r%%:*}"
                        local pst="${r#*:}"
                        [[ "$pst" == "done" || "$pst" == "ask" ]] && inbox+=("I|${sname}|${pid}|${sname} › ${aname} #${ai}|done")
                    done < <(tmux list-panes -t "${sname}:${only_wi}" -F "#{pane_id}" 2>/dev/null)
                else
                    local wi=""
                    while IFS= read -r wi; do
                        [ -n "${_ib_win[$wi]:-}" ] || continue

                        local wname="${window_names[${sname}:${wi}]:-window-$wi}"
                        local any_done=0
                        local wap=""
                        for wap in ${_ib_win[$wi]}; do
                            local ws="${wap#*:}"
                            ws="${ws#*:}"
                            [[ "$ws" == "done" || "$ws" == "ask" ]] && any_done=1
                        done
                        (( any_done )) && inbox+=("I|${sname}|w${wi}|${sname} › ${wname}|done")
                    done < <(tmux list-windows -t "$sname" -F "#{window_index}" 2>/dev/null)
                fi

                continue
            fi

            [[ -n "${worktree_parent[$sname]:-}" ]] && continue
            local st="${eff_state[$sname]}"
            [[ "$st" == "done" || "$st" == "ask" ]] && inbox+=("I|${sname}||${sname}|done")
        done

        if (( ${#inbox[@]} > 0 )); then
            ENTRIES+=("G|INBOX|green")
            for entry in "${inbox[@]}"; do
                ENTRIES+=("$entry")
                local r="${entry#I|}"
                local sname="${r%%|*}"; r="${r#*|}"
                local token="${r%%|*}"
                if [[ -n "$token" ]]; then
                    SEL_NAMES+=("${sname}:${token}")
                    SEL_TYPES+=("P")
                else
                    SEL_NAMES+=("$sname")
                    SEL_TYPES+=("S")
                fi
            done
        fi
    fi

    # ── SESSIONS ─────────────────────────────────────────────────
    local sorted_sessions=()
    for sname in "${all_sessions[@]}"; do
        [[ -n "${worktree_parent[$sname]:-}" ]] && continue
        # In agents mode, only list sessions that have at least one
        # agent pane (after collapsing single-worktree-parents above,
        # a parent inherits its worktree children through eff_state but
        # not through sess_agents — so also keep it if any of its
        # worktree children carry agents).
        if [[ "$SIDEBAR_MODE" == "agents" ]]; then
            local _has_agents=0
            [[ -n "${sess_agents[$sname]:-}" ]] && _has_agents=1
            if (( ! _has_agents )); then
                for _wt in ${worktree_children[$sname]:-}; do
                    [[ -n "${sess_agents[$_wt]:-}" ]] && { _has_agents=1; break; }
                done
            fi
            (( _has_agents )) || continue
        fi
        sorted_sessions+=("$sname")
    done

    SESS_START=${#SEL_NAMES[@]}
    if (( ${#sorted_sessions[@]} > 0 )); then
        ENTRIES+=("G|SESSIONS|gray")
        for sname in "${sorted_sessions[@]}"; do
            local st="${eff_state[$sname]}"
            local ex="${sess_extra[$sname]}"
            local ss="${sess_ssh[$sname]}"
            local entry="S|${sname}|${st}|${ex}|${ss}"
            _emit_session "$entry" "$sname"
        done
    fi

    # ── 9. Clean up dead sessions ────────────────────────────────
    for sf in "$STATUS_DIR"/*.status; do
        [ -f "$sf" ] || continue
        local sname
        sname=$(basename "$sf" .status)
        [[ "$sname" == *-remote ]] && continue
        [[ -n "${sess_seen[$sname]:-}" ]] && continue
        rm -f "$sf" "$STATUS_DIR/${sname}-remote.status"
        rm -f "$PARKED_DIR/${sname}.parked" "$PARKED_DIR/${sname}_"*.parked
        rm -f "$STATUS_DIR/panes/${sname}_"*.status "$STATUS_DIR/panes/${sname}_"*.agent \
            "$STATUS_DIR/panes/${sname}_"*.conversation
    done

    # Clean up pane metadata for dead panes.
    for psf in "$STATUS_DIR/panes/"*.status; do
        [ -f "$psf" ] || continue
        local bname pid_id
        bname=$(basename "$psf" .status)
        pid_id="${bname##*_}"
        [[ -z "${LIVE_PANES[$pid_id]:-}" ]] && rm -f "$psf"
    done
    for paf in "$STATUS_DIR/panes/"*.agent; do
        [ -f "$paf" ] || continue
        local bname pid_id
        bname=$(basename "$paf" .agent)
        pid_id="${bname##*_}"
        [[ -z "${LIVE_PANES[$pid_id]:-}" ]] && rm -f "$paf"
    done
    for pcf in "$STATUS_DIR/panes/"*.conversation; do
        [ -f "$pcf" ] || continue
        local bname pid_id
        bname=$(basename "$pcf" .conversation)
        pid_id="${bname##*_}"
        [[ -z "${LIVE_PANES[$pid_id]:-}" ]] && rm -f "$pcf"
    done
}
