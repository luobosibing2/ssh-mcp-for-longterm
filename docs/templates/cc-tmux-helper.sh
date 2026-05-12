#!/usr/bin/env bash
set -euo pipefail

SESSION="${CLAUDE_REMOTE_SESSION:-cc-ops}"
BASE="${CLAUDE_REMOTE_HOME:-$HOME/.claude-remote}"
DEFAULT_WINDOW="${CLAUDE_REMOTE_WINDOW:-main}"

mkdir -p "$BASE/logs" "$BASE/work"

usage() {
  cat <<USAGE
Usage:
  cc-tmux init
  cc-tmux status
  cc-tmux new <window> [command...]
  cc-tmux run <window> <shell-command>
  cc-tmux run-file <window> <script-path>
  cc-tmux capture <window> [lines]
  cc-tmux tail <window> [lines]
  cc-tmux interrupt <window>
  cc-tmux attach
USAGE
}

need_tmux() {
  command -v tmux >/dev/null 2>&1 || {
    echo "tmux is not installed" >&2
    exit 127
  }
}

ensure_session() {
  need_tmux
  if ! tmux has-session -t "$SESSION" 2>/dev/null; then
    tmux new-session -d -s "$SESSION" -n "$DEFAULT_WINDOW" -x 160 -y 48
  fi
}

ensure_window() {
  local window="${1:-$DEFAULT_WINDOW}"
  ensure_session
  if ! tmux list-windows -t "$SESSION" -F '#{window_name}' | grep -Fxq "$window"; then
    tmux new-window -d -t "$SESSION" -n "$window"
  fi
  tmux set-window-option -t "$SESSION:$window" history-limit 50000 >/dev/null
  tmux set-window-option -t "$SESSION:$window" remain-on-exit on >/dev/null
  tmux pipe-pane -o -t "$SESSION:$window" "cat >> $BASE/logs/${SESSION}-${window}.log"
}

cmd="${1:-}"
shift || true

case "$cmd" in
  init)
    ensure_window "$DEFAULT_WINDOW"
    echo "initialized session=$SESSION window=$DEFAULT_WINDOW base=$BASE"
    ;;

  status)
    ensure_session
    tmux list-sessions
    tmux list-windows -t "$SESSION"
    tmux list-panes -a -F '#{session_name}:#{window_name}.#{pane_index} #{pane_id} cmd=#{pane_current_command} active=#{pane_active} dead=#{pane_dead}'
    ;;

  new)
    window="${1:-}"
    shift || true
    [ -n "$window" ] || { usage >&2; exit 2; }
    ensure_session
    if tmux list-windows -t "$SESSION" -F '#{window_name}' | grep -Fxq "$window"; then
      echo "window already exists: $SESSION:$window"
    elif [ "$#" -gt 0 ]; then
      tmux new-window -d -t "$SESSION" -n "$window" "$*"
      tmux pipe-pane -o -t "$SESSION:$window" "cat >> $BASE/logs/${SESSION}-${window}.log"
    else
      ensure_window "$window"
    fi
    ;;

  run)
    window="${1:-$DEFAULT_WINDOW}"
    shift || true
    [ "$#" -gt 0 ] || { usage >&2; exit 2; }
    ensure_window "$window"
    id="$(date +%Y%m%d-%H%M%S)-$$"
    command_text="$*"
    wrapped="printf '\n__CLAUDE_START:${id}__\n'; { ${command_text}; }; rc=\$?; printf '\n__CLAUDE_DONE:${id}:%s__\n' \"\$rc\""
    tmux send-keys -t "$SESSION:$window" "$wrapped" Enter
    echo "$id"
    ;;

  run-file)
    window="${1:-$DEFAULT_WINDOW}"
    file="${2:-}"
    [ -n "$file" ] || { usage >&2; exit 2; }
    ensure_window "$window"
    id="$(date +%Y%m%d-%H%M%S)-$$"
    wrapped="printf '\n__CLAUDE_START:${id}:$(basename "$file")__\n'; bash '$file'; rc=\$?; printf '\n__CLAUDE_DONE:${id}:%s__\n' \"\$rc\""
    tmux send-keys -t "$SESSION:$window" "$wrapped" Enter
    echo "$id"
    ;;

  capture)
    window="${1:-$DEFAULT_WINDOW}"
    lines="${2:-200}"
    ensure_window "$window"
    if [[ "$lines" =~ ^[0-9]+$ ]]; then
      lines="-$lines"
    fi
    tmux capture-pane -p -t "$SESSION:$window" -S "$lines" -E -
    ;;

  tail)
    window="${1:-$DEFAULT_WINDOW}"
    lines="${2:-120}"
    ensure_window "$window"
    tail -n "$lines" "$BASE/logs/${SESSION}-${window}.log" 2>/dev/null || true
    ;;

  interrupt)
    window="${1:-$DEFAULT_WINDOW}"
    ensure_window "$window"
    tmux send-keys -t "$SESSION:$window" C-c
    ;;

  attach)
    ensure_session
    tmux attach-session -t "$SESSION"
    ;;

  *)
    usage >&2
    exit 2
    ;;
esac
