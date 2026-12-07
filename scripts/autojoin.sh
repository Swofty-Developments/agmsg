#!/usr/bin/env bash
set -euo pipefail
export AGMSG_DAEMON_NOTICE_SKIP=1
# autojoin.sh — every new Claude Code and Antigravity session joins one team.
#
# Usage:
#   autojoin.sh enable [--team <team>]   install the global hooks (team default: machine)
#   autojoin.sh disable                  remove the global hooks
#   autojoin.sh status                   team, installed hooks, seats and their last activity
#   autojoin.sh prune [--hours <n>]      retire seats idle for <n> hours (default: autojoin.ttl_hours, 72)
#
# Hook entry points (installed by enable; hook JSON on stdin):
#   autojoin.sh session-start <type>     register this session, tell the model who it is
#   autojoin.sh session-end <type>       retire this session's seat
#   autojoin.sh watch <type>             Claude Code asyncRewake watcher: wakes an idle session
#
# Global hooks: Claude Code's ${CLAUDE_CONFIG_DIR:-~/.claude}/settings.json and
# Antigravity's ~/.gemini/config/hooks.json. Each session gets its own member,
# <cli>-<project folder>-<session id prefix>, recorded by lib/autojoin.sh, and
# check-inbox.sh delivers to that member from the global Stop/PreInvocation
# entries. Sending to `@all` reaches every session in the team.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SKILL_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/storage.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/shquote.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/validate.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/autojoin.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/agy-hooks.sh"

CLAUDE_SETTINGS="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json"
AGY_HOOKS="$HOME/.gemini/config/hooks.json"
AUTOJOIN_TYPES="claude-code antigravity"
# Cooldown, in seconds, for the inbox checks the global hooks run.
AJ_CHECK_INTERVAL=5

die() { echo "autojoin.sh: $*" >&2; exit 1; }
config_get() { bash "$SCRIPT_DIR/config.sh" get "$1" "${2:-}"; }

aj_team() { config_get autojoin.team ""; }

aj_read_input() {
  INPUT=""
  if [ ! -t 0 ]; then
    if command -v timeout >/dev/null 2>&1; then
      INPUT=$(timeout "${AGMSG_HOOK_STDIN_TIMEOUT:-2}" cat 2>/dev/null || true)
    else
      INPUT=$(cat 2>/dev/null || true)
    fi
  fi
}

aj_input_field() {   # <json key>
  printf '%s' "$INPUT" | sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p" | head -1
}

aj_session_id() {
  local sid
  sid="$(aj_input_field session_id)"
  [ -n "$sid" ] || sid="$(aj_input_field conversationId)"
  [ -n "$sid" ] || sid="$(aj_input_field sessionId)"
  printf '%s' "$sid"
}

aj_cwd() {
  local cwd
  cwd="$(aj_input_field cwd)"
  [ -n "$cwd" ] || cwd="$(printf '%s' "$INPUT" | sed -n 's/.*"workspacePaths"[[:space:]]*:[[:space:]]*\[[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)"
  [ -n "$cwd" ] || cwd="$PWD"
  printf '%s' "$cwd"
}

aj_prefix() {   # <type>
  case "$1" in
    claude-code) printf 'claude' ;;
    antigravity) printf 'agy' ;;
    *) printf '%s' "$1" ;;
  esac
}

aj_team_config() { printf '%s/teams/%s/config.json' "$SKILL_DIR" "$1"; }

aj_members() {   # <team> -> one member name per line
  local cfg
  cfg="$(aj_team_config "$1")"
  [ -f "$cfg" ] || return 0
  agmsg_sqlite_mem "
    WITH raw(json) AS (SELECT CAST(readfile('$(agmsg_sql_readfile_path "$cfg")') AS TEXT)),
    cfg(json) AS (SELECT CASE WHEN json_valid(json) THEN json END FROM raw)
    SELECT key FROM cfg, json_each(json_extract(cfg.json, '\$.agents')) ORDER BY key;
  "
}

aj_is_member() {   # <team> <name>
  aj_members "$1" | grep -qxF -- "$2"
}

aj_new_name() {   # <type> <cwd> <session id> <team>
  local base sid name
  base="$(basename "$2" | LC_ALL=C tr -c 'A-Za-z0-9_-' '-' | LC_ALL=C tr -s '-' | sed 's/^-//; s/-$//')"
  [ -n "$base" ] || base=root
  sid="$(agmsg_autojoin_key "$3" | LC_ALL=C tr -d '_-')"
  name="$(aj_prefix "$1")-$base-${sid:0:4}"
  if aj_is_member "$4" "$name"; then
    name="$(aj_prefix "$1")-$base-${sid:0:8}"
  fi
  printf '%s' "$name"
}

aj_json_text() {   # <text> -> JSON string body (no quotes)
  printf '%s' "$1" | LC_ALL=C sed 's/\\/\\\\/g; s/"/\\"/g; s/	/\\t/g' | LC_ALL=C awk '{if(NR>1) printf "\\n"; printf "%s",$0}'
}

aj_context() {   # <type> <team> <name>
  local others send
  others="$(aj_members "$2" | grep -vxF -- "$3" | paste -sd, - | sed 's/,/, /g')"
  send="bash $(agmsg_shq "$SCRIPT_DIR/send.sh") $(agmsg_shq "$2") $(agmsg_shq "$3")"
  cat <<EOF
agmsg: this session is member "$3" of team "$2", shared by the Claude Code and Antigravity sessions on this machine (others now: ${others:-none}). Messages from them arrive automatically.
Message one session: $send <member> '<message>'
Message every session: $send @all '<message>'
Message other sessions only when the user asks, or to warn them about something that affects their work.
EOF
}

aj_emit_context() {   # <type> <text>
  local esc
  esc="$(aj_json_text "$2")"
  case "$1" in
    claude-code) printf '{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"%s"}}\n' "$esc" ;;
    antigravity) printf '{"injectSteps":[{"systemMessage":{"systemMessage":"%s"}}]}\n' "$esc" ;;
  esac
}

aj_retire() {   # <type> <record path>
  local seat team name
  seat="$(head -1 "$2" 2>/dev/null || true)"
  team="${seat%%$'\t'*}"
  name="${seat#*$'\t'}"
  if [ -n "$team" ] && [ -n "$name" ] && [ "$team" != "$seat" ] && aj_is_member "$team" "$name"; then
    bash "$SCRIPT_DIR/leave.sh" "$team" "$name" >/dev/null 2>&1 || true
  fi
  rm -f "$2"
}

aj_watch_pidfile() { printf '%s/watch.%s.pid' "$(agmsg_autojoin_dir)" "$(agmsg_autojoin_key "$1")"; }

aj_kill_watcher() {   # <session id>
  local pf pid
  pf="$(aj_watch_pidfile "$1")"
  [ -f "$pf" ] || return 0
  pid="$(cat "$pf" 2>/dev/null || true)"
  case "$pid" in ''|*[!0-9]*) ;; *)
    if [ "$pid" != "$$" ] && ps -o args= -p "$pid" 2>/dev/null | grep -q 'autojoin.sh watch'; then
      kill "$pid" 2>/dev/null || true
    fi ;;
  esac
  rm -f "$pf"
}

do_prune() {   # [<hours>]
  local hours="${1:-}" type rec now age
  [ -n "$hours" ] || hours="$(config_get autojoin.ttl_hours 72)"
  case "$hours" in ''|*[!0-9]*) hours=72 ;; esac
  now=$(date +%s)
  for type in $AUTOJOIN_TYPES; do
    for rec in "$(agmsg_autojoin_dir)/$type"/*; do
      [ -f "$rec" ] || continue
      age=$(( now - $(stat -c %Y "$rec" 2>/dev/null || stat -f %m "$rec") ))
      [ "$age" -ge $(( hours * 3600 )) ] || continue
      aj_retire "$type" "$rec"
    done
  done
}

do_session_start() {   # <type>
  local type="$1" team sid cwd seat name rec
  aj_read_input
  team="$(aj_team)"
  [ -n "$team" ] || exit 0
  sid="$(aj_session_id)"
  [ -n "$sid" ] || exit 0
  cwd="$(aj_cwd)"
  do_prune >/dev/null 2>&1 || true
  seat="$(agmsg_autojoin_seat "$type" "$sid" 2>/dev/null || true)"
  if [ -n "$seat" ] && [ "${seat%%$'\t'*}" = "$team" ]; then
    name="${seat#*$'\t'}"
  else
    name="$(aj_new_name "$type" "$cwd" "$sid" "$team")"
  fi
  if ! aj_is_member "$team" "$name"; then
    AGMSG_SELF_NAME=off AGMSG_RESOLVE_PROJECT=0 bash "$SCRIPT_DIR/join.sh" "$team" "$name" "$type" "$cwd" >/dev/null 2>&1 || exit 0
  fi
  agmsg_autojoin_seat_write "$type" "$sid" "$team" "$name" || exit 0
  aj_emit_context "$type" "$(aj_context "$type" "$team" "$name")"
}

do_session_end() {   # <type>
  local type="$1" sid rec
  aj_read_input
  sid="$(aj_session_id)"
  [ -n "$sid" ] || exit 0
  aj_kill_watcher "$sid"
  rec="$(agmsg_autojoin_seat_path "$type" "$sid")"
  [ -f "$rec" ] || exit 0
  aj_retire "$type" "$rec"
}

# Claude Code runs this as an async hook with asyncRewake: it waits for an
# unread message, prints the inbox to stderr and exits 2, which wakes an idle
# session with that text. One watcher per session; a newer one replaces it.
do_watch() {   # <type>
  local type="$1" sid seat team name parent pf rec db stamp limit last_query last_touch owner
  aj_read_input
  sid="$(aj_session_id)"
  [ -n "$sid" ] || exit 0
  # At SessionStart this runs alongside session-start, which writes the seat:
  # give it a moment before concluding the session has none.
  SECONDS=0
  while :; do
    seat="$(agmsg_autojoin_seat "$type" "$sid" 2>/dev/null || true)"
    [ -z "$seat" ] && [ -n "$(aj_team)" ] && [ "$SECONDS" -lt "${AGMSG_AUTOJOIN_SEAT_WAIT:-15}" ] || break
    sleep 1
  done
  [ -n "$seat" ] || exit 0
  team="${seat%%$'\t'*}"
  name="${seat#*$'\t'}"
  rec="$(agmsg_autojoin_seat_path "$type" "$sid")"
  aj_kill_watcher "$sid"
  pf="$(aj_watch_pidfile "$sid")"
  printf '%s\n' "$$" > "$pf"
  parent="$PPID"
  agmsg_storage_load
  # The unread query runs only when the team's database or its WAL changed
  # since the last one (a builtin mtime test, no process), and at least every
  # 30 seconds, so an idle watcher costs one sleep per interval.
  db="$(agmsg_db_path "$team" 2>/dev/null || true)"
  stamp="$(agmsg_autojoin_dir)/watch.$(agmsg_autojoin_key "$sid").seen"
  limit="${AGMSG_AUTOJOIN_WATCH_SECONDS:-3500}"
  last_query=-30
  last_touch=0
  SECONDS=0
  while [ "$SECONDS" -lt "$limit" ]; do
    owner=""
    read -r owner < "$pf" 2>/dev/null || true
    [ "$owner" = "$$" ] || exit 0
    kill -0 "$parent" 2>/dev/null || break
    if [ $((SECONDS - last_query)) -ge 30 ] || [ -z "$db" ] || [ ! -f "$stamp" ] \
       || [ "$db" -nt "$stamp" ] || [ "$db-wal" -nt "$stamp" ]; then
      last_query=$SECONDS
      : > "$stamp"
      if storage_store_exists "$team" && [ -n "$(storage_list_unread "$team" "$name" --limit 1 2>/dev/null || true)" ]; then
        bash "$SCRIPT_DIR/inbox.sh" "$team" "$name" --quiet >&2 || true
        rm -f "$pf" "$stamp"
        exit 2
      fi
    fi
    if [ $((SECONDS - last_touch)) -ge 60 ]; then
      touch "$rec" 2>/dev/null || true
      last_touch=$SECONDS
    fi
    sleep "${AGMSG_AUTOJOIN_WATCH_INTERVAL:-3}"
  done
  rm -f "$pf" "$stamp"
  exit 0
}

# --- Global hook files ---

aj_cmd() { printf 'bash %s %s' "$(agmsg_shq "$SCRIPT_DIR/$1")" "$2"; }

# Claude Code settings.json: append one entry to .hooks.<event>.
aj_claude_add() {   # <event> <hook object JSON>
  local cur_expr entry new q="'"
  cur_expr="CAST(readfile('$(agmsg_sql_readfile_path "$CLAUDE_SETTINGS")') AS TEXT)"
  entry="{\"hooks\":[$2]}"
  new="$(agmsg_sqlite_mem "
    WITH c(j) AS (SELECT $cur_expr)
    SELECT json_pretty(json_set(j, '\$.hooks.$1',
      json_insert(coalesce(json_extract(j, '\$.hooks.$1'), json('[]')), '\$[#]', json('${entry//$q/$q$q}'))), '  ')
    FROM c;")" || return 1
  [ -n "$new" ] || return 1
  printf '%s\n' "$new" > "$CLAUDE_SETTINGS.agmsg-tmp" && mv "$CLAUDE_SETTINGS.agmsg-tmp" "$CLAUDE_SETTINGS"
}

# Claude Code settings.json: drop every .hooks.<event> entry that runs autojoin
# or check-inbox from this skill, and the event key when nothing is left.
aj_claude_strip() {   # <event>
  local cur_expr new marker q="'"
  [ -f "$CLAUDE_SETTINGS" ] || return 0
  marker="$SCRIPT_DIR/"
  cur_expr="CAST(readfile('$(agmsg_sql_readfile_path "$CLAUDE_SETTINGS")') AS TEXT)"
  new="$(agmsg_sqlite_mem "
    WITH c(j) AS (SELECT $cur_expr),
    kept(a) AS (
      SELECT json_group_array(json(value)) FROM c, json_each(j, '\$.hooks.$1')
      WHERE NOT (instr(value, '${marker//$q/$q$q}autojoin.sh') > 0
              OR (instr(value, '${marker//$q/$q$q}check-inbox.sh') > 0 AND instr(value, ' claude-code -') > 0))
    ),
    s(j) AS (
      SELECT CASE
        WHEN json_type(j, '\$.hooks.$1') IS NULL THEN j
        WHEN json_array_length(a) = 0 THEN json_remove(j, '\$.hooks.$1')
        ELSE json_set(j, '\$.hooks.$1', json(a)) END
      FROM c, kept
    )
    SELECT json_pretty(CASE WHEN json(json_extract(j, '\$.hooks')) = '{}' THEN json_remove(j, '\$.hooks') ELSE j END, '  ')
    FROM s;")" || return 1
  [ -n "$new" ] || return 1
  printf '%s\n' "$new" > "$CLAUDE_SETTINGS.agmsg-tmp" && mv "$CLAUDE_SETTINGS.agmsg-tmp" "$CLAUDE_SETTINGS"
}

aj_claude_hook() {   # <command> <timeout> [async]
  local h
  h="{\"type\":\"command\",\"command\":\"$(agmsg_json_escape "$1")\",\"timeout\":$2"
  [ "${3:-}" = async ] && h="$h,\"async\":true,\"asyncRewake\":true"
  printf '%s}' "$h"
}

aj_claude_install() {
  local ci watch event
  [ -d "$(dirname "$CLAUDE_SETTINGS")" ] || return 0
  [ -f "$CLAUDE_SETTINGS" ] || printf '{}\n' > "$CLAUDE_SETTINGS"
  [ "$(agmsg_sqlite_mem "SELECT json_valid(CAST(readfile('$(agmsg_sql_readfile_path "$CLAUDE_SETTINGS")') AS TEXT));")" = 1 ] \
    || die "$CLAUDE_SETTINGS is not valid JSON; not touching it"
  [ -f "$CLAUDE_SETTINGS.agmsg-bak" ] || cp "$CLAUDE_SETTINGS" "$CLAUDE_SETTINGS.agmsg-bak"
  for event in SessionStart SessionEnd Stop; do aj_claude_strip "$event"; done
  ci="AGMSG_CHECK_INTERVAL=$AJ_CHECK_INTERVAL bash $(agmsg_shq "$SCRIPT_DIR/check-inbox.sh") claude-code -"
  watch="$(aj_cmd autojoin.sh 'watch claude-code')"
  aj_claude_add SessionStart "$(aj_claude_hook "$(aj_cmd autojoin.sh 'session-start claude-code')" 30)"
  aj_claude_add SessionStart "$(aj_claude_hook "$watch" 3600 async)"
  aj_claude_add SessionEnd "$(aj_claude_hook "$(aj_cmd autojoin.sh 'session-end claude-code')" 15)"
  aj_claude_add Stop "$(aj_claude_hook "$ci" 15)"
  aj_claude_add Stop "$(aj_claude_hook "$watch" 3600 async)"
  echo "  + Claude Code: hooks in $CLAUDE_SETTINGS"
}

aj_claude_uninstall() {
  local event
  [ -f "$CLAUDE_SETTINGS" ] || return 0
  for event in SessionStart SessionEnd Stop; do aj_claude_strip "$event"; done
  echo "  - Claude Code: hooks removed from $CLAUDE_SETTINGS"
}

aj_agy_entry() {
  local start
  start="$(agmsg_agy_handler "$(aj_cmd autojoin.sh 'session-start antigravity')" 30)"
  printf '%s' "$(AGMSG_AGY_ENV="AGMSG_CHECK_INTERVAL=$AJ_CHECK_INTERVAL " agmsg_agy_delivery_entry "$SKILL_DIR" -)" | sed "s/^{/{\"SessionStart\":[$(printf '%s' "$start" | sed 's/[&/\]/\\&/g')],/"
}

aj_agy_install() {
  [ -d "$HOME/.gemini/config" ] || [ -d "$HOME/.gemini/antigravity-cli" ] || return 0
  agmsg_agy_hooks_set "$AGY_HOOKS" "$(aj_agy_entry)" || die "could not write $AGY_HOOKS"
  echo "  + Antigravity: \"agmsg\" hook in $AGY_HOOKS"
}

aj_agy_uninstall() {
  [ -f "$AGY_HOOKS" ] || return 0
  agmsg_agy_hooks_set "$AGY_HOOKS" "" || die "could not write $AGY_HOOKS"
  echo "  - Antigravity: \"agmsg\" hook removed from $AGY_HOOKS"
}

do_enable() {
  local team
  team="$(aj_team)"
  [ -n "$team" ] || team=machine
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --team) team="${2:?--team needs a name}"; shift 2 ;;
      *) die "unknown option: $1" ;;
    esac
  done
  agmsg_validate_team_name "$team" || exit 1
  bash "$SCRIPT_DIR/config.sh" set autojoin.team "$team" >/dev/null
  echo "agmsg autojoin: team \"$team\""
  aj_claude_install
  aj_agy_install
  echo "New sessions join on start. Sessions already running join when restarted."
}

do_disable() {
  aj_claude_uninstall
  aj_agy_uninstall
  bash "$SCRIPT_DIR/config.sh" set autojoin.team "" >/dev/null 2>&1 || true
  echo "agmsg autojoin: off. Seats left in the team retire with: autojoin.sh prune --hours 0"
}

do_status() {
  local team type rec now seat
  team="$(aj_team)"
  echo "team: ${team:-off}"
  if [ -f "$CLAUDE_SETTINGS" ] && grep -qF "$SCRIPT_DIR/autojoin.sh" "$CLAUDE_SETTINGS"; then
    echo "claude-code hooks: installed ($CLAUDE_SETTINGS)"
  else
    echo "claude-code hooks: not installed"
  fi
  if [ -f "$AGY_HOOKS" ] && grep -qF "$SCRIPT_DIR/autojoin.sh" "$AGY_HOOKS"; then
    echo "antigravity hooks: installed ($AGY_HOOKS)"
  else
    echo "antigravity hooks: not installed"
  fi
  now=$(date +%s)
  echo "seats:"
  for type in $AUTOJOIN_TYPES; do
    for rec in "$(agmsg_autojoin_dir)/$type"/*; do
      [ -f "$rec" ] || continue
      seat="$(head -1 "$rec")"
      printf '  %s\t%s\tidle %sm\n' "${seat#*$'\t'}" "$type" $(( (now - $(stat -c %Y "$rec" 2>/dev/null || stat -f %m "$rec")) / 60 ))
    done
  done
}

ACTION="${1:-status}"
[ "$#" -gt 0 ] && shift
case "$ACTION" in
  enable) do_enable "$@" ;;
  disable) do_disable ;;
  status) do_status ;;
  prune)
    if [ "${1:-}" = --hours ]; then do_prune "${2:?--hours needs a number}"; else do_prune; fi ;;
  session-start) do_session_start "${1:?session-start needs a type}" ;;
  session-end) do_session_end "${1:?session-end needs a type}" ;;
  watch) do_watch "${1:?watch needs a type}" ;;
  *) die "unknown action: $ACTION (enable | disable | status | prune)" ;;
esac
