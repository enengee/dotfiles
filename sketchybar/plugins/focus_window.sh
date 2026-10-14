#!/bin/bash

export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH"

CONFIG_DIR="${CONFIG_DIR:-$HOME/.config/sketchybar}"
source "$CONFIG_DIR/config.sh"

visible_workspaces() {
  aerospace list-workspaces --monitor all --visible --format '%{monitor-id}|%{workspace}'
}

target=$1

if [ -z "$target" ]; then
  visible_workspaces >"$VISIBLE_STATE_FILE"
  exit 0
fi

holds_focus() {
  [ "$(aerospace list-windows --focused --format '%{window-id}' 2>/dev/null)" = "$target" ] || return 1
  sleep 0.15
  [ "$(aerospace list-windows --focused --format '%{window-id}' 2>/dev/null)" = "$target" ]
}

focus_target() {
  local attempt=0
  while [ "$attempt" -lt 3 ]; do
    aerospace focus --window-id "$target" || return 1
    holds_focus && return 0
    attempt=$((attempt + 1))
  done
  return 1
}

if [ -s "$VISIBLE_STATE_FILE" ]; then
  visible_before=$(<"$VISIBLE_STATE_FILE")
else
  visible_before=$(visible_workspaces)
fi

focus_target || exit 1

IFS='|' read -r target_monitor target_pid <<EOF
$(aerospace list-windows --focused --format '%{monitor-id}|%{app-pid}')
EOF
visible_after=$(visible_workspaces)
existing=$'\n'$(aerospace list-workspaces --all --format '%{workspace}')$'\n'

restored=0
while IFS='|' read -r monitor workspace; do
  [ -n "$monitor" ] || continue
  [ "$monitor" = "$target_monitor" ] && continue

  current=""
  while IFS='|' read -r after_monitor after_workspace; do
    [ "$after_monitor" = "$monitor" ] && current=$after_workspace
  done <<EOF
$visible_after
EOF
  [ -n "$current" ] && [ "$current" != "$workspace" ] || continue

  case $'\n'"$(aerospace list-windows --workspace "$current" --format '%{app-pid}')"$'\n' in
    *$'\n'"$target_pid"$'\n'*) ;;
    *) continue ;;
  esac

  case $existing in
    *$'\n'"$workspace"$'\n'*) ;;
    *) aerospace focus-monitor "$monitor" ;;
  esac
  aerospace workspace "$workspace"
  restored=1
done <<EOF
$visible_before
EOF

[ "$restored" = "1" ] && focus_target
