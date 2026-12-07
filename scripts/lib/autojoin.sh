#!/usr/bin/env bash
# autojoin.sh (lib) — per-session seat records for autojoin.
#
# autojoin registers every new session of a supported CLI as its own member of
# one machine-wide team. The (project, type) registry cannot tell two sessions
# of one type in one project apart, so each autojoin seat is also recorded here,
# keyed by the session's bare id: run/autojoin/<type>/<sanitized id>, one line,
# "<team>\t<agent>". check-inbox.sh reads it before the registry lookup.
#
# The record's mtime is the seat's last activity: every lookup touches it, and
# `autojoin.sh prune` retires seats whose record went stale.
#
# Required caller-set variable:
#   SKILL_DIR — agmsg skill root.

agmsg_autojoin_dir() { printf '%s/run/autojoin' "$SKILL_DIR"; }

agmsg_autojoin_key() {   # <session id>
  printf '%s' "$1" | LC_ALL=C tr -c 'A-Za-z0-9_-' '_'
}

agmsg_autojoin_seat_path() {   # <type> <session id>
  printf '%s/%s/%s' "$(agmsg_autojoin_dir)" "$1" "$(agmsg_autojoin_key "$2")"
}

agmsg_autojoin_seat() {   # <type> <session id> -> "<team>\t<agent>"
  local f
  f="$(agmsg_autojoin_seat_path "$1" "$2")"
  [ -f "$f" ] || return 1
  touch "$f" 2>/dev/null || true
  head -1 "$f"
}

agmsg_autojoin_seat_write() {   # <type> <session id> <team> <agent>
  local f
  f="$(agmsg_autojoin_seat_path "$1" "$2")"
  mkdir -p "$(dirname "$f")" || return 1
  printf '%s\t%s\n' "$3" "$4" > "$f"
}
