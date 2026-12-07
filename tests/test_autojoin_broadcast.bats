#!/usr/bin/env bats

load test_helper

setup() {
  setup_test_env
  export AGMSG_AGENT_PID=""
  export TEST_HOME="$TEST_SKILL_DIR/home"
  mkdir -p "$TEST_HOME/.claude" "$TEST_HOME/.gemini/config"
  export CLAUDE_CONFIG_DIR="$TEST_HOME/.claude"
}

teardown() {
  teardown_test_env
}

unread() {   # <team> <agent>
  bash "$SCRIPTS/inbox.sh" "$1" "$2" --quiet
}

# --- send.sh @all ---

@test "send @all: every other member gets one copy, the sender none" {
  bash "$SCRIPTS/join.sh" t1 alice claude-code /tmp/p-a
  bash "$SCRIPTS/join.sh" t1 bob claude-code /tmp/p-b
  bash "$SCRIPTS/join.sh" t1 carol antigravity /tmp/p-c
  run bash "$SCRIPTS/send.sh" t1 alice @all "deploy is frozen"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Broadcast to 2 member(s) of team t1"* ]]
  run unread t1 bob
  [[ "$output" == *"alice: deploy is frozen"* ]]
  run unread t1 carol
  [[ "$output" == *"alice: deploy is frozen"* ]]
  run unread t1 alice
  [ -z "$output" ]
}

@test "send @all: refused when nobody else is in the team" {
  bash "$SCRIPTS/join.sh" t1 alice claude-code /tmp/p-a
  run bash "$SCRIPTS/send.sh" t1 alice @all "hello?"
  [ "$status" -ne 0 ]
  [[ "$output" == *"nobody else is registered"* ]]
}

@test "send @all: a body read from a file reaches every member" {
  bash "$SCRIPTS/join.sh" t1 alice claude-code /tmp/p-a
  bash "$SCRIPTS/join.sh" t1 bob claude-code /tmp/p-b
  printf -- '--starts with dashes\nline two' > "$TEST_SKILL_DIR/body.txt"
  run bash "$SCRIPTS/send.sh" t1 alice @all --body-file "$TEST_SKILL_DIR/body.txt"
  [ "$status" -eq 0 ]
  run unread t1 bob
  [[ "$output" == *"--starts with dashes"* ]]
}

# --- check-inbox.sh: Antigravity hook shapes ---

@test "check-inbox antigravity PreInvocation: injectSteps system message, marked read" {
  bash "$SCRIPTS/join.sh" t1 alice claude-code /tmp/p-a
  bash "$SCRIPTS/join.sh" t1 gina antigravity /tmp/p-g
  bash "$SCRIPTS/send.sh" t1 alice gina "check the build"
  run bash -c "printf '%s' '{\"hookEventName\":\"PreInvocation\"}' | bash '$SCRIPTS/check-inbox.sh' antigravity /tmp/p-g PreInvocation"
  [ "$status" -eq 0 ]
  [[ "$output" == '{"injectSteps":[{"systemMessage":{"systemMessage":"1 new message(s) in t1:'* ]]
  [[ "$output" == *"alice: check the build"* ]]
  run unread t1 gina
  [ -z "$output" ]
}

@test "check-inbox antigravity Stop: decision continue" {
  bash "$SCRIPTS/join.sh" t1 alice claude-code /tmp/p-a
  bash "$SCRIPTS/join.sh" t1 gina antigravity /tmp/p-g
  bash "$SCRIPTS/send.sh" t1 alice gina "stop and read"
  run bash -c "printf '%s' '{}' | bash '$SCRIPTS/check-inbox.sh' antigravity /tmp/p-g"
  [ "$status" -eq 0 ]
  [[ "$output" == *'"decision": "continue"'* ]]
  [[ "$output" == *"alice: stop and read"* ]]
}

@test "check-inbox claude-code Stop: still decision block" {
  bash "$SCRIPTS/join.sh" t1 alice claude-code /tmp/p-a
  bash "$SCRIPTS/join.sh" t1 bob claude-code /tmp/p-b
  bash "$SCRIPTS/send.sh" t1 alice bob "hi"
  run bash -c "printf '%s' '{}' | bash '$SCRIPTS/check-inbox.sh' claude-code /tmp/p-b"
  [[ "$output" == *'"decision": "block"'* ]]
}

@test "check-inbox: nothing unread emits nothing for PreInvocation" {
  bash "$SCRIPTS/join.sh" t1 gina antigravity /tmp/p-g
  run bash -c "printf '%s' '{}' | bash '$SCRIPTS/check-inbox.sh' antigravity /tmp/p-g PreInvocation"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "check-inbox: project '-' is the hook input's cwd" {
  bash "$SCRIPTS/join.sh" t1 alice claude-code /tmp/p-a
  bash "$SCRIPTS/join.sh" t1 bob claude-code /tmp/p-b
  bash "$SCRIPTS/send.sh" t1 alice bob "via cwd"
  run bash -c "printf '%s' '{\"cwd\":\"/tmp/p-b\"}' | bash '$SCRIPTS/check-inbox.sh' claude-code -"
  [[ "$output" == *"alice: via cwd"* ]]
}

# --- autojoin ---

session_start() {   # <type> <session id> <cwd>
  printf '{"session_id":"%s","conversationId":"%s","cwd":"%s"}' "$2" "$2" "$3" \
    | HOME="$TEST_HOME" bash "$SCRIPTS/autojoin.sh" session-start "$1"
}

@test "autojoin session-start: off until a team is configured" {
  run session_start claude-code aaaa1111 /tmp/proj
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "autojoin session-start: one member per session, even in one project" {
  bash "$SCRIPTS/config.sh" set autojoin.team box >/dev/null
  run session_start claude-code aaaa1111-x /tmp/proj
  [ "$status" -eq 0 ]
  [[ "$output" == '{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"agmsg: this session is member \"claude-proj-aaaa\" of team \"box\"'* ]]
  run session_start claude-code bbbb2222-y /tmp/proj
  [[ "$output" == *'member \"claude-proj-bbbb\"'* ]]
  [[ "$output" == *"others now: claude-proj-aaaa"* ]]
  run session_start antigravity cccc3333 /tmp/proj
  [[ "$output" == '{"injectSteps":[{"systemMessage":{"systemMessage":"agmsg: this session is member \"agy-proj-cccc\"'* ]]
  run session_start claude-code aaaa1111-x /tmp/proj
  [[ "$output" == *'member \"claude-proj-aaaa\"'* ]]
  run bash -c "bash '$SCRIPTS/identities.sh' /tmp/proj claude-code | wc -l"
  [ "$output" -eq 2 ]
}

@test "autojoin: each session's hook reads its own seat" {
  bash "$SCRIPTS/config.sh" set autojoin.team box >/dev/null
  session_start claude-code aaaa1111 /tmp/proj >/dev/null
  session_start claude-code bbbb2222 /tmp/proj >/dev/null
  session_start antigravity cccc3333 /tmp/other >/dev/null
  bash "$SCRIPTS/send.sh" box agy-other-cccc claude-proj-bbbb "for b only"
  run bash -c "printf '%s' '{\"session_id\":\"aaaa1111\",\"cwd\":\"/tmp/proj\"}' | bash '$SCRIPTS/check-inbox.sh' claude-code - 2>/dev/null"
  [ -z "$output" ]
  run bash -c "printf '%s' '{\"session_id\":\"bbbb2222\",\"cwd\":\"/tmp/proj\"}' | bash '$SCRIPTS/check-inbox.sh' claude-code -"
  [[ "$output" == *"agy-other-cccc: for b only"* ]]
  bash "$SCRIPTS/send.sh" box claude-proj-aaaa @all "everyone"
  run bash -c "printf '%s' '{\"conversationId\":\"cccc3333\",\"cwd\":\"/tmp/other\"}' | bash '$SCRIPTS/check-inbox.sh' antigravity - PreInvocation"
  [[ "$output" == *'"injectSteps"'*"claude-proj-aaaa: everyone"* ]]
}

@test "autojoin session-end and prune retire seats" {
  bash "$SCRIPTS/config.sh" set autojoin.team box >/dev/null
  session_start claude-code aaaa1111 /tmp/proj >/dev/null
  session_start antigravity cccc3333 /tmp/proj >/dev/null
  printf '{"session_id":"aaaa1111"}' | bash "$SCRIPTS/autojoin.sh" session-end claude-code
  run bash "$SCRIPTS/identities.sh" /tmp/proj claude-code
  [ -z "$output" ]
  run bash "$SCRIPTS/autojoin.sh" prune --hours 0
  run bash "$SCRIPTS/identities.sh" /tmp/proj antigravity
  [ -z "$output" ]
}

@test "autojoin enable/disable: global hooks added and removed, other hooks kept" {
  cat > "$CLAUDE_CONFIG_DIR/settings.json" <<'EOF'
{
  "model": "x",
  "hooks": {
    "PreToolUse": [ { "matcher": "Bash", "hooks": [ { "type": "command", "command": "mine.sh" } ] } ],
    "Stop": [ { "hooks": [ { "type": "command", "command": "keep-stop.sh" } ] } ]
  }
}
EOF
  printf '{"other":{"Stop":[{"type":"command","command":"x.sh"}]}}' > "$TEST_HOME/.gemini/config/hooks.json"
  run env HOME="$TEST_HOME" bash "$SCRIPTS/autojoin.sh" enable --team box
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/config.sh" get autojoin.team
  [ "$output" = box ]
  s="$CLAUDE_CONFIG_DIR/settings.json"
  run sqlite3 :memory: "SELECT json_array_length(readfile('$s'), '\$.hooks.Stop'), json_array_length(readfile('$s'), '\$.hooks.SessionStart'), json_extract(readfile('$s'), '\$.hooks.Stop[2].hooks[0].asyncRewake'), json_extract(readfile('$s'), '\$.model');"
  [ "$output" = "3|2|1|x" ]
  g="$TEST_HOME/.gemini/config/hooks.json"
  run sqlite3 :memory: "SELECT json_type(readfile('$g'), '\$.other'), json_array_length(readfile('$g'), '\$.agmsg.PreInvocation'), json_array_length(readfile('$g'), '\$.agmsg.SessionStart');"
  [ "$output" = "object|1|1" ]
  run env HOME="$TEST_HOME" bash "$SCRIPTS/autojoin.sh" enable --team box
  run sqlite3 :memory: "SELECT json_array_length(readfile('$s'), '\$.hooks.Stop');"
  [ "$output" = 3 ]
  run env HOME="$TEST_HOME" bash "$SCRIPTS/autojoin.sh" disable
  [ "$status" -eq 0 ]
  run sqlite3 :memory: "SELECT json_array_length(readfile('$s'), '\$.hooks.Stop'), json_type(readfile('$s'), '\$.hooks.SessionStart'), json_extract(readfile('$s'), '\$.hooks.PreToolUse[0].hooks[0].command');"
  [ "$output" = "1||mine.sh" ]
  run sqlite3 :memory: "SELECT json_type(readfile('$g'), '\$.agmsg'), json_type(readfile('$g'), '\$.other');"
  [ "$output" = "|object" ]
}

# --- Antigravity turn mode: project .agent/hooks.json ---

@test "antigravity turn mode writes the agmsg hook, off removes it" {
  proj="$TEST_SKILL_DIR/proj"
  mkdir -p "$proj"
  bash "$SCRIPTS/join.sh" t1 gina antigravity "$proj"
  printf '{"mine":{"Stop":[{"type":"command","command":"y.sh"}]}}' > "$proj/.agent-hooks-seed"
  mkdir -p "$proj/.agent" && mv "$proj/.agent-hooks-seed" "$proj/.agent/hooks.json"
  run bash "$SCRIPTS/delivery.sh" set turn antigravity "$proj"
  [ "$status" -eq 0 ]
  h="$proj/.agent/hooks.json"
  run sqlite3 :memory: "SELECT json_type(readfile('$h'), '\$.mine'), json_extract(readfile('$h'), '\$.agmsg.PreInvocation[0].command');"
  [[ "$output" == "object|bash '$SCRIPTS/check-inbox.sh' antigravity '$proj' PreInvocation" ]]
  run bash "$SCRIPTS/delivery.sh" set off antigravity "$proj"
  run sqlite3 :memory: "SELECT json_type(readfile('$h'), '\$.agmsg'), json_type(readfile('$h'), '\$.mine');"
  [ "$output" = "|object" ]
}

@test "autojoin watch: exits 2 with the inbox on stderr when a message arrives" {
  bash "$SCRIPTS/config.sh" set autojoin.team box >/dev/null
  session_start claude-code aaaa1111 /tmp/proj >/dev/null
  session_start antigravity cccc3333 /tmp/other >/dev/null
  ( sleep 1; bash "$SCRIPTS/send.sh" box agy-other-cccc claude-proj-aaaa "wake up" >/dev/null ) &
  run bash -c "printf '%s' '{\"session_id\":\"aaaa1111\"}' | AGMSG_AUTOJOIN_WATCH_INTERVAL=0.2 AGMSG_AUTOJOIN_WATCH_SECONDS=20 bash '$SCRIPTS/autojoin.sh' watch claude-code 2>&1 >/dev/null"
  wait
  [ "$status" -eq 2 ]
  [[ "$output" == *"agy-other-cccc: wake up"* ]]
  run unread box claude-proj-aaaa
  [ -z "$output" ]
}

@test "autojoin watch: a session without a seat exits at once" {
  run bash -c "printf '%s' '{\"session_id\":\"nope\"}' | bash '$SCRIPTS/autojoin.sh' watch claude-code"
  [ "$status" -eq 0 ]
}
