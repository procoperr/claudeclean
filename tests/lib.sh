#!/usr/bin/env bash
# Test helpers for claudeclean.

set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CC="$REPO/claudeclean.sh"

# Per-test sandbox (rebuilt by setup_sandbox before each test).
SANDBOX=""

c_grn=$'\033[32m'; c_red=$'\033[31m'; c_rst=$'\033[0m'; c_bold=$'\033[1m'

setup_sandbox() {
  SANDBOX="$(mktemp -d -t claudeclean-test.XXXXXX)"
  export CLAUDE_DIR="$SANDBOX/.claude"
  export HOME_OVERRIDE="$SANDBOX/home"
  export JSON_FILE="$HOME_OVERRIDE/.claude.json"
  mkdir -p "$CLAUDE_DIR" "$HOME_OVERRIDE"
  mkdir -p "$CLAUDE_DIR/projects" "$CLAUDE_DIR/file-history" "$CLAUDE_DIR/session-env" \
    "$CLAUDE_DIR/sessions" "$CLAUDE_DIR/shell-snapshots" "$CLAUDE_DIR/todos" \
    "$CLAUDE_DIR/tasks" "$CLAUDE_DIR/paste-cache" "$CLAUDE_DIR/cache" \
    "$CLAUDE_DIR/debug" "$CLAUDE_DIR/backups"
  : > "$CLAUDE_DIR/history.jsonl"
  echo '{"projects":{}}' > "$JSON_FILE"
}

teardown_sandbox() {
  if [[ -n "$SANDBOX" && -d "$SANDBOX" && "$SANDBOX" == /*claudeclean-test* ]]; then
    rm -rf "$SANDBOX"
  fi
}

# Encode a real path → projects-dir slug. Mirrors Claude Code's encoding (slashes + @ → -).
slug() {
  local p="$1"
  p="${p//\//-}"
  p="${p//@/-}"
  echo "$p"
}

# Register a project in .claude.json
register_project() {
  local path="$1" lastSessionId="${2:-}"
  local tmp; tmp=$(mktemp)
  jq --arg p "$path" --arg s "$lastSessionId" \
    '.projects[$p] = (if $s == "" then {} else {lastSessionId: $s} end)' \
    "$JSON_FILE" > "$tmp" && mv "$tmp" "$JSON_FILE"
}

# Make a session: $1=project_path, $2=session_id, $3=name (or empty for unnamed), $4=ts (epoch)
make_session() {
  local proj="$1" sid="$2" name="${3:-}" ts="${4:-$(date +%s)}"
  local proj_slug; proj_slug=$(slug "$proj")
  local pdir="$CLAUDE_DIR/projects/$proj_slug"
  mkdir -p "$pdir"
  # Minimal valid jsonl (one line per session, content-shape doesn't matter for our tests)
  printf '{"sessionId":"%s","cwd":"%s"}\n' "$sid" "$proj" > "$pdir/$sid.jsonl"
  # If named, write a /rename history entry
  if [[ -n "$name" ]]; then
    printf '{"sessionId":"%s","display":"/rename %s","timestamp":%s}\n' "$sid" "$name" "$ts" >> "$CLAUDE_DIR/history.jsonl"
  fi
  printf '{"sessionId":"%s","display":"hello world","timestamp":%s}\n' "$sid" "$ts" >> "$CLAUDE_DIR/history.jsonl"
}

# Make per-sid sidecar data (file-history, session-env, todos)
make_sidecar() {
  local sid="$1"
  mkdir -p "$CLAUDE_DIR/file-history/$sid"
  echo "filehistory" > "$CLAUDE_DIR/file-history/$sid/abc123@v1"
  mkdir -p "$CLAUDE_DIR/session-env/$sid"
  echo "env" > "$CLAUDE_DIR/session-env/$sid/env"
  mkdir -p "$CLAUDE_DIR/tasks/$sid"
  echo "task" > "$CLAUDE_DIR/tasks/$sid/.lock"
  echo "todo" > "$CLAUDE_DIR/todos/${sid}-agent-${sid}.json"
}

# Mark a session as live (live pid in sessions/<pid>.json, ensure pid is alive)
mark_live() {
  local sid="$1" pid="${2:-$$}"
  cat > "$CLAUDE_DIR/sessions/$pid.json" <<EOF
{"pid":$pid,"sessionId":"$sid","cwd":"/tmp","procStart":"$(date)","entrypoint":"test"}
EOF
}

# Mark stale: pid file pointing to a dead pid
mark_stale_pidfile() {
  local sid="$1"
  # Pick a pid unlikely to be alive
  local pid=99991
  while kill -0 "$pid" 2>/dev/null; do pid=$((pid+1)); done
  cat > "$CLAUDE_DIR/sessions/$pid.json" <<EOF
{"pid":$pid,"sessionId":"$sid","cwd":"/tmp","procStart":"old","entrypoint":"test"}
EOF
}

run_cc() {
  # CLAUDE_PID_CHECK=lax: tests use the test runner's own PID for "live" sims; the test
  # runner is bash, not claude, so strict cmd-name matching would reject it. In production
  # the default `strict` mode protects against PID reuse.
  ( cd "$HOME_OVERRIDE" && \
    HOME="$HOME_OVERRIDE" \
    CLAUDE_DIR="$CLAUDE_DIR" \
    CLAUDE_JSON="$JSON_FILE" \
    CLAUDE_PID_CHECK=lax \
    "$CC" "$@" ) 2>&1
}

# Assertions
# Counters live in /tmp files so they survive subshells.
PASS_FILE="" FAIL_FILE=""
_init_counters() {
  PASS_FILE=$(mktemp -t cc-pass.XXXXXX); echo 0 > "$PASS_FILE"
  FAIL_FILE=$(mktemp -t cc-fail.XXXXXX); echo 0 > "$FAIL_FILE"
}
_inc() { local f="$1"; local n; n=$(<"$f"); echo $((n+1)) > "$f"; }

assert_exists() {
  if [[ -e "$1" ]]; then _inc "$PASS_FILE"; echo "  ${c_grn}✓${c_rst} exists: ${1#"$CLAUDE_DIR/"}"
  else _inc "$FAIL_FILE"; echo "  ${c_red}✗${c_rst} missing: ${1#"$CLAUDE_DIR/"}"
  fi
}

assert_missing() {
  if [[ ! -e "$1" ]]; then _inc "$PASS_FILE"; echo "  ${c_grn}✓${c_rst} gone: ${1#"$CLAUDE_DIR/"}"
  else _inc "$FAIL_FILE"; echo "  ${c_red}✗${c_rst} still exists: ${1#"$CLAUDE_DIR/"}"
  fi
}

assert_eq() {
  local got="$1" want="$2" desc="$3"
  if [[ "$got" == "$want" ]]; then _inc "$PASS_FILE"; echo "  ${c_grn}✓${c_rst} $desc"
  else _inc "$FAIL_FILE"; echo "  ${c_red}✗${c_rst} $desc: want=[$want] got=[$got]"
  fi
}

assert_contains() {
  local hay="$1" needle="$2" desc="$3"
  if [[ "$hay" == *"$needle"* ]]; then _inc "$PASS_FILE"; echo "  ${c_grn}✓${c_rst} $desc"
  else _inc "$FAIL_FILE"; echo "  ${c_red}✗${c_rst} $desc: missing [$needle]"
  fi
}

assert_not_contains() {
  local hay="$1" needle="$2" desc="$3"
  if [[ "$hay" != *"$needle"* ]]; then _inc "$PASS_FILE"; echo "  ${c_grn}✓${c_rst} $desc"
  else _inc "$FAIL_FILE"; echo "  ${c_red}✗${c_rst} $desc: should NOT contain [$needle]"
  fi
}

# Test driver
test_case() {
  local name="$1"; shift
  echo ""
  echo "${c_bold}── $name${c_rst}"
  setup_sandbox
  "$@"
  local rc=$?
  teardown_sandbox
  return $rc
}

summary() {
  local p f
  p=$(<"$PASS_FILE"); f=$(<"$FAIL_FILE")
  rm -f "$PASS_FILE" "$FAIL_FILE"
  echo ""
  if [[ $f -eq 0 ]]; then
    echo "${c_grn}${c_bold}✓ all $p passed${c_rst}"
    return 0
  else
    echo "${c_red}${c_bold}✗ $f failed${c_rst} (passed $p)"
    return 1
  fi
}
