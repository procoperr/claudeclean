#!/usr/bin/env bash
# claudeclean — Prune Claude Code sessions
set -eo pipefail

CLAUDE_DIR="${CLAUDE_DIR:-$HOME/.claude}"
HIST="$CLAUDE_DIR/history.jsonl"
PROJ="$CLAUDE_DIR/projects"
OS="$(uname -s)"

# Defaults
MAX=5 DRY=false KEEP_UNNAMED=false EPHEMERAL=false VERBOSE=false

# Colors (disabled when piping)
if [[ -t 1 ]]; then
  R=$'\033[0m' B=$'\033[1m' D=$'\033[2m'
  red=$'\033[31m' grn=$'\033[32m' ylw=$'\033[33m' cyn=$'\033[36m'
else
  R="" B="" D="" red="" grn="" ylw="" cyn=""
fi

say()  { printf "%b\n" "${cyn}│${R} $*"; }
ok()   { printf "%b\n" "${grn}✓${R} $*"; }
warn() { printf "%b\n" "${ylw}⚠${R} $*"; }
err()  { printf "%b\n" "${red}✗${R} $*" >&2; }
dry()  { printf "%b\n" "${D}(dry)${R} $*"; }
dbg()  { $VERBOSE && printf "%b\n" "${D}  $*${R}" || true; }
hdr()  { echo ""; printf "%b\n" "${B}┌─── $*${R}"; }

die() { err "$1"; exit 1; }

need() { command -v "$1" &>/dev/null || die "$1 required"; }

# ── Session helpers ───────────────────────────────────────────

# All renamed session IDs (globally, from history)
renamed_ids() {
  [[ -f "$HIST" ]] || return
  jq -r 'select(.display // "" | test("^/rename .+\\S")) | .sessionId' "$HIST" 2>/dev/null | sort -u
}

# Last /rename name for a session
session_name() {
  [[ -f "$HIST" ]] || { echo "?"; return; }
  local n
  n=$(jq -r "select(.sessionId==\"$1\") | select(.display // \"\" | test(\"^/rename .+\\\\S\")) | .display" "$HIST" 2>/dev/null \
    | tail -1 | sed 's|^/rename ||')
  echo "${n:-(unnamed)}"
}

# Last activity timestamp for a session (history → file mtime fallback)
session_ts() {
  local ts=0
  if [[ -f "$HIST" ]]; then
    ts=$(jq -r "select(.sessionId==\"$1\") | .timestamp // 0" "$HIST" 2>/dev/null | sort -n | tail -1)
  fi
  if [[ "${ts:-0}" == "0" && -f "${2:-}" ]]; then
    ts=$(stat -f %m "$2" 2>/dev/null || stat -c %Y "$2" 2>/dev/null || echo 0)
  fi
  echo "${ts:-0}"
}

# Human-readable project path
pretty() { echo "$1" | sed 's|^-|/|;s|-|/|g' | sed "s|^${HOME}|~|"; }

# ── Core: list sessions ──────────────────────────────────────

# Prints: <named|unnamed> <timestamp> <size> <sid> <file> <name>
list_sessions() {
  local rids
  rids=$(renamed_ids)

  for pdir in "$PROJ"/*/; do
    [[ -d "$pdir" ]] || continue
    while IFS= read -r f; do
      [[ -n "$f" ]] || continue
      local sid ts sz cat name
      sid=$(basename "$f" .jsonl)
      ts=$(session_ts "$sid" "$f")
      sz=$(du -sh "$f" 2>/dev/null | cut -f1 | xargs)
      if echo "$rids" | grep -q "^${sid}$"; then
        cat="named"; name=$(session_name "$sid")
      else
        cat="unnamed"; name="(unnamed)"
      fi
      echo "$cat	$ts	$sz	$sid	$f	$name	$(basename "$pdir")"
    done < <(find "$pdir" -maxdepth 1 -name "*.jsonl" 2>/dev/null | sort)
  done
}

# ── Commands ──────────────────────────────────────────────────

cmd_clean() {
  local del=0 kept=0 current_proj="" sessions

  sessions=$(list_sessions)
  [[ -z "$sessions" ]] && { ok "Nothing to clean"; return; }

  # Group by project
  local projects
  projects=$(echo "$sessions" | cut -f7 | sort -u)

  while IFS= read -r proj; do
    local proj_lines total named_lines unnamed_lines
    proj_lines=$(echo "$sessions" | awk -F'\t' -v p="$proj" '$7==p')
    total=$(echo "$proj_lines" | wc -l | xargs)

    hdr "$(pretty "$proj") ($total sessions)"

    unnamed_lines=$(echo "$proj_lines" | awk -F'\t' '$1=="unnamed"')
    named_lines=$(echo "$proj_lines" | awk -F'\t' '$1=="named"' | sort -t$'\t' -k2 -rn)

    # Delete unnamed
    if ! $KEEP_UNNAMED && [[ -n "$unnamed_lines" ]]; then
      while IFS=$'\t' read -r _ _ sz sid file _ _; do
        if $DRY; then
          dry "  Delete ${D}${sid:0:8}…${R} ($sz)"
        else
          rm -f "$file"
          say "Deleted ${D}${sid:0:8}…${R} ($sz)"
        fi
        ((del++)) || true
      done <<< "$unnamed_lines"
    fi

    # Enforce max on named
    if [[ -n "$named_lines" ]]; then
      local i=0
      while IFS=$'\t' read -r _ _ sz sid file name _; do
        ((i++)) || true
        if [[ $i -le $MAX ]]; then
          ok "  Keep: ${B}$name${R} ${D}(${sid:0:8}…)${R}"
          ((kept++)) || true
        else
          if $DRY; then
            dry "  Overflow: ${B}$name${R} ${D}(${sid:0:8}…)${R}"
          else
            rm -f "$file"
            say "Deleted overflow: ${B}$name${R} ${D}(${sid:0:8}…)${R}"
          fi
          ((del++)) || true
        fi
      done <<< "$named_lines"
    fi
  done <<< "$projects"

  # Clean history
  clean_history

  # Ephemeral
  $EPHEMERAL && clean_ephemeral || true

  # Summary
  hdr "Summary"
  $DRY && warn "DRY RUN — nothing modified" || true
  say "Deleted: $del  Kept: $kept"
  echo ""
}

cmd_list() {
  local sessions
  sessions=$(list_sessions)
  [[ -z "$sessions" ]] && { say "No sessions found"; return; }

  local projects
  projects=$(echo "$sessions" | cut -f7 | sort -u)

  while IFS= read -r proj; do
    local proj_lines
    proj_lines=$(echo "$sessions" | awk -F'\t' -v p="$proj" '$7==p')
    local total
    total=$(echo "$proj_lines" | wc -l | xargs)

    hdr "$(pretty "$proj") ($total sessions)"

    # Named first (sorted recent→old), then unnamed
    echo "$proj_lines" | sort -t$'\t' -k1,1 -k2,2rn | while IFS=$'\t' read -r cat _ sz sid _ name _; do
      if [[ "$cat" == "named" ]]; then
        ok "  ${B}$name${R} ${D}${sid:0:8}… ($sz)${R}"
      else
        say "  ${D}(unnamed) ${sid:0:8}… ($sz)${R}"
      fi
    done
  done <<< "$projects"
  echo ""
}

cmd_delete() {
  local pattern="$1"
  [[ -z "$pattern" ]] && die "Usage: claudeclean rm <session-id-prefix>"

  local sessions matches
  sessions=$(list_sessions)
  matches=$(echo "$sessions" | awk -F'\t' -v p="$pattern" '$4 ~ "^"p')

  [[ -z "$matches" ]] && die "No session matching '$pattern'"

  local count
  count=$(echo "$matches" | wc -l | xargs)
  [[ $count -gt 1 ]] && die "Ambiguous prefix '$pattern' matches $count sessions — be more specific"

  local cat sid file name sz
  IFS=$'\t' read -r cat _ sz sid file name _ <<< "$matches"

  if $DRY; then
    dry "Would delete: ${B}$name${R} ${D}(${sid:0:8}…, $sz)${R}"
  else
    rm -f "$file"
    ok "Deleted: ${B}$name${R} ${D}(${sid:0:8}…, $sz)${R}"
    clean_history
  fi
}

cmd_interactive() {
  local sessions
  sessions=$(list_sessions)
  [[ -z "$sessions" ]] && { say "No sessions found"; return; }

  echo ""
  local i=0 sids=() files=()
  while IFS=$'\t' read -r cat _ sz sid file name proj; do
    ((i++)) || true
    sids+=("$sid")
    files+=("$file")
    local label proj_short
    proj_short=$(pretty "$proj")
    if [[ "$cat" == "named" ]]; then
      printf "  %b\n" "${B}$i)${R} ${B}$name${R} ${D}[$proj_short] ${sid:0:8}… ($sz)${R}"
    else
      printf "  %b\n" "${B}$i)${R} ${D}(unnamed) [$proj_short] ${sid:0:8}… ($sz)${R}"
    fi
  done <<< "$sessions"

  echo ""
  printf "%b" "${B}Delete which? ${R}${D}(numbers separated by spaces, or 'q' to quit)${R} "
  read -r input

  [[ "$input" == "q" || -z "$input" ]] && return

  local del=0
  for idx in $input; do
    if [[ "$idx" =~ ^[0-9]+$ ]] && [[ $idx -ge 1 ]] && [[ $idx -le $i ]]; then
      local pos=$((idx - 1))
      if $DRY; then
        dry "Would delete ${sids[$pos]:0:8}…"
      else
        rm -f "${files[$pos]}"
        ok "Deleted ${sids[$pos]:0:8}…"
      fi
      ((del++)) || true
    else
      warn "Skipping invalid: $idx"
    fi
  done

  [[ $del -gt 0 ]] && ! $DRY && clean_history
  say "Deleted $del sessions"
}

# ── Shared cleanup ────────────────────────────────────────────

clean_history() {
  [[ -f "$HIST" ]] || return
  local remaining
  remaining=$(find "$PROJ" -name "*.jsonl" -exec basename {} .jsonl \; 2>/dev/null | sort -u)
  [[ -z "$remaining" ]] && return

  local before after tmp
  before=$(wc -l < "$HIST" | xargs)
  tmp=$(mktemp)

  # Single jq pass: keep lines whose sessionId is empty or still exists
  jq -c --arg ids "$remaining" '
    . as $line |
    (.sessionId // "") as $sid |
    if $sid == "" then .
    elif ($ids | split("\n") | index($sid)) then .
    else empty
    end
  ' "$HIST" > "$tmp" 2>/dev/null || cp "$HIST" "$tmp"

  after=$(wc -l < "$tmp" | xargs)
  mv "$tmp" "$HIST"
  [[ $before -ne $after ]] && say "History: $before → $after entries" || true
}

clean_ephemeral() {
  hdr "Ephemeral data"
  for dir in debug paste-cache todos file-history cache shell-snapshots; do
    local t="$CLAUDE_DIR/$dir"
    [[ -d "$t" ]] || continue
    local c
    c=$(find "$t" -mindepth 1 -maxdepth 1 | wc -l | xargs)
    [[ $c -eq 0 ]] && continue
    if $DRY; then
      dry "$dir/ ($c items)"
    else
      rm -rf "${t:?}"/*
      say "Cleaned $dir/ ($c items)"
    fi
  done
}

# ── Scheduled job ─────────────────────────────────────────────

cmd_cron_install() {
  local me
  me=$(realpath "$0")

  if [[ "$OS" == "Darwin" ]]; then
    local plist="$HOME/Library/LaunchAgents/com.user.claudeclean.plist"
    mkdir -p "$(dirname "$plist")"
    cat > "$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.user.claudeclean</string>
  <key>ProgramArguments</key><array>
    <string>$me</string><string>clean</string><string>-n</string><string>$MAX</string>
  </array>
  <key>StartCalendarInterval</key><dict>
    <key>Hour</key><integer>3</integer><key>Minute</key><integer>0</integer>
  </dict>
  <key>StandardOutPath</key><string>$CLAUDE_DIR/claudeclean.log</string>
  <key>StandardErrorPath</key><string>$CLAUDE_DIR/claudeclean.log</string>
</dict></plist>
EOF
    launchctl unload "$plist" 2>/dev/null || true
    launchctl load "$plist"
    ok "Scheduled (daily 3 AM, max $MAX sessions) via launchd"

  elif [[ "$OS" == "Linux" ]]; then
    local unit_dir="$HOME/.config/systemd/user"
    mkdir -p "$unit_dir"

    cat > "$unit_dir/claudeclean.service" <<EOF
[Unit]
Description=claudeclean — Prune Claude Code sessions

[Service]
Type=oneshot
ExecStart=$me clean -n $MAX
EOF

    cat > "$unit_dir/claudeclean.timer" <<EOF
[Unit]
Description=Daily claudeclean

[Timer]
OnCalendar=*-*-* 03:00:00
Persistent=true

[Install]
WantedBy=timers.target
EOF

    systemctl --user daemon-reload
    systemctl --user enable --now claudeclean.timer
    ok "Scheduled (daily 3 AM, max $MAX sessions) via systemd"

  else
    die "Unsupported OS for scheduled jobs: $OS"
  fi
}

cmd_cron_uninstall() {
  if [[ "$OS" == "Darwin" ]]; then
    local plist="$HOME/Library/LaunchAgents/com.user.claudeclean.plist"
    [[ -f "$plist" ]] || { warn "No scheduled job found"; return; }
    launchctl unload "$plist" 2>/dev/null || true
    rm -f "$plist"
    ok "Scheduled job removed (launchd)"

  elif [[ "$OS" == "Linux" ]]; then
    local unit_dir="$HOME/.config/systemd/user"
    if [[ ! -f "$unit_dir/claudeclean.timer" ]]; then
      warn "No scheduled job found"; return
    fi
    systemctl --user disable --now claudeclean.timer 2>/dev/null || true
    rm -f "$unit_dir/claudeclean.service" "$unit_dir/claudeclean.timer"
    systemctl --user daemon-reload
    ok "Scheduled job removed (systemd)"

  else
    die "Unsupported OS: $OS"
  fi
}

# ── Usage ─────────────────────────────────────────────────────

usage() {
  printf "%b" "
${B}claudeclean${R} — Prune Claude Code sessions

${B}COMMANDS${R}
  clean          Delete unnamed + enforce max per project ${D}(default)${R}
  ls             List all sessions
  rm <id>        Delete session by ID prefix
  pick           Interactive delete
  cron install   Install daily scheduled job
  cron remove    Remove scheduled job

${B}FLAGS${R}
  -n N           Max named sessions per project ${D}(default: 5)${R}
  -d             Dry run
  -k             Keep unnamed sessions
  -a             Also clean ephemeral data
  -v             Verbose
  -h             Help

${B}EXAMPLES${R}
  claudeclean                  # Clean with defaults
  claudeclean -d               # Preview
  claudeclean ls               # List all sessions
  claudeclean rm 2acf51        # Delete by prefix
  claudeclean pick             # Interactive picker
  claudeclean -n 3 -a          # Strict clean + ephemeral
  claudeclean cron install     # Auto-clean daily

"
}

# ── Parse args ────────────────────────────────────────────────

CMD="clean"
SUBCMD=""
POSITIONAL=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    -n)  MAX="$2"; shift 2 ;;
    -d)  DRY=true; shift ;;
    -k)  KEEP_UNNAMED=true; shift ;;
    -a)  EPHEMERAL=true; shift ;;
    -v)  VERBOSE=true; shift ;;
    -h|--help|help) usage; exit 0 ;;
    -*)  die "Unknown flag: $1" ;;
    *)   POSITIONAL+=("$1"); shift ;;
  esac
done

# Route command
if [[ ${#POSITIONAL[@]} -gt 0 ]]; then
  CMD="${POSITIONAL[0]}"
  SUBCMD="${POSITIONAL[1]:-}"
fi

need jq

case "$CMD" in
  clean)           cmd_clean ;;
  ls|list)         cmd_list ;;
  rm|delete)       cmd_delete "$SUBCMD" ;;
  pick|interactive|i) cmd_interactive ;;
  cron)
    case "$SUBCMD" in
      install|on)    cmd_cron_install ;;
      remove|off|rm) cmd_cron_uninstall ;;
      *)             die "Usage: claudeclean cron [install|remove]" ;;
    esac ;;
  *)               die "Unknown command: $CMD (try claudeclean -h)" ;;
esac
