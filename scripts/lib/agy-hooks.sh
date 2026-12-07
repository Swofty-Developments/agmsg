#!/usr/bin/env bash
# agy-hooks.sh — the agmsg entry in an Antigravity (agy) hooks.json.
#
# agy reads lifecycle hooks from <customization root>/hooks.json: the project's
# .agent/ (or .agents/) directory, or ~/.gemini/config/ for every session. The
# file is a JSON object of NAMED hooks, so agmsg owns exactly one key, "agmsg",
# and never touches the others.
#
# Requires lib/storage.sh (agmsg_sqlite_mem, agmsg_sql_readfile_path) and
# lib/shquote.sh (agmsg_shq).

agmsg_json_escape() {
  printf '%s' "$1" | LC_ALL=C sed 's/\\/\\\\/g; s/"/\\"/g'
}

# One hook handler object running <command> (already shell-quoted).
agmsg_agy_handler() {   # <command> [<timeout seconds>]
  printf '{"type":"command","command":"%s","timeout":%s}' "$(agmsg_json_escape "$1")" "${2:-15}"
}

# The agmsg named-hook body that delivers through check-inbox.sh. <project> is
# a path, or "-" for an entry installed outside any project.
agmsg_agy_delivery_entry() {   # <skill dir> <project>
  local ci pre stop
  ci="${AGMSG_AGY_ENV:-}bash $(agmsg_shq "$1/scripts/check-inbox.sh") antigravity $(agmsg_shq "$2")"
  pre="$(agmsg_agy_handler "$ci PreInvocation")"
  stop="$(agmsg_agy_handler "$ci Stop")"
  printf '{"PreInvocation":[%s],"Stop":[%s]}' "$pre" "$stop"
}

# Writes <entry> as the "agmsg" key of <file>, or removes the key when <entry>
# is empty (and the file, when nothing else is left in it). Refuses a file that
# is not valid JSON rather than overwrite it.
agmsg_agy_hooks_set() {   # <file> <entry JSON | "">
  local file="$1" entry="$2" cur_expr new q="'"
  if [ -s "$file" ]; then
    cur_expr="CAST(readfile('$(agmsg_sql_readfile_path "$file")') AS TEXT)"
    if [ "$(agmsg_sqlite_mem "SELECT json_valid($cur_expr);")" != 1 ]; then
      echo "agmsg: $file is not valid JSON; leaving it unchanged" >&2
      return 1
    fi
  else
    [ -n "$entry" ] || return 0
    cur_expr="'{}'"
  fi
  if [ -n "$entry" ]; then
    new="$(agmsg_sqlite_mem "SELECT json_pretty(json_set($cur_expr, '\$.agmsg', json('${entry//$q/$q$q}')));")" || return 1
  else
    new="$(agmsg_sqlite_mem "SELECT json_pretty(json_remove($cur_expr, '\$.agmsg'));")" || return 1
    if [ "$(agmsg_sqlite_mem "SELECT json_type('${new//$q/$q$q}') = 'object' AND json('${new//$q/$q$q}') = '{}';")" = 1 ]; then
      rm -f "$file"
      return 0
    fi
  fi
  [ -n "$new" ] || return 1
  mkdir -p "$(dirname "$file")" || return 1
  printf '%s\n' "$new" > "$file.agmsg-tmp" && mv "$file.agmsg-tmp" "$file"
}
