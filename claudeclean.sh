#!/usr/bin/env bash
# claudeclean: Prune Claude Code sessions and orphan data.
set -eo pipefail

CLAUDE_DIR="${CLAUDE_DIR:-$HOME/.claude}"
HIST="$CLAUDE_DIR/history.jsonl"
PROJ="$CLAUDE_DIR/projects"
# .claude.json lives in $HOME (not under CLAUDE_DIR). Allow override for tests.
JSON="${CLAUDE_JSON:-$HOME/.claude.json}"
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

# ── Session-id helpers ────────────────────────────────────────
# Claude Code session ids are lowercase hex UUIDs (8-4-4-4-12). Used to filter
# sidecar dirs (so non-UUID entries like .DS_Store or stray files are ignored).
UUID_RE='^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'

is_uuid()   { [[ "$1" =~ $UUID_RE ]]; }
is_known()  { printf '%s\n' "$1" | grep -qFx -- "$2"; }

# Encode a real path → projects/ slug. Mirrors Claude Code's own encoding (`/`→`-`
# and `@`→`-`, which is lossy: encoding is 1-way).
path_to_slug() { local p="${1//\//-}"; printf '%s' "${p//@/-}"; }

# All session ids that have a .jsonl on disk under projects/.
sids_on_disk() {
  [[ -d "$PROJ" ]] || return 0
  find "$PROJ" -maxdepth 2 -name "*.jsonl" -type f 2>/dev/null \
    | sed -E 's|.*/([^/]+)\.jsonl$|\1|' \
    | grep -E "$UUID_RE" | sort -u || true
}

# All session ids referenced as lastSessionId in .claude.json projects.
sids_referenced_in_json() {
  [[ -f "$JSON" ]] || return 0
  jq -r '.projects // {} | to_entries[] | .value.lastSessionId // empty' "$JSON" 2>/dev/null \
    | grep -E "$UUID_RE" | sort -u || true
}

# Session ids that have been /rename'd at least once (with a non-empty name).
sids_renamed() {
  [[ -f "$HIST" ]] || return 0
  jq -r 'select(.display // "" | test("^/rename .+\\S")) | .sessionId' "$HIST" 2>/dev/null \
    | sort -u || true
}

# Is this pid alive AND a claude process? Defends against pid reuse: without the
# command-name check, a recycled pid that happens to still exist would falsely
# protect a dead session. Tests can opt out via CLAUDE_PID_CHECK=lax.
pid_is_claude() {
  local pid="$1"
  kill -0 "$pid" 2>/dev/null || return 1
  [[ "${CLAUDE_PID_CHECK:-strict}" == "lax" ]] && return 0
  local cmd
  cmd=$(ps -p "$pid" -o command= 2>/dev/null) || return 1
  [[ "$cmd" == *claude* ]]
}

# Live session ids: from sessions/<pid>.json files whose pid passes pid_is_claude.
sids_live() {
  local d="$CLAUDE_DIR/sessions"
  [[ -d "$d" ]] || return 0
  local f pid sid
  for f in "$d"/*.json; do
    [[ -f "$f" ]] || continue
    pid=$(jq -r '.pid // empty' "$f" 2>/dev/null)
    sid=$(jq -r '.sessionId // empty' "$f" 2>/dev/null)
    [[ -n "$pid" && -n "$sid" ]] || continue
    if pid_is_claude "$pid"; then echo "$sid"; fi
  done | sort -u
}

# Union: sids we treat as "known" (never sweep their sidecars).
sids_known() {
  { sids_on_disk; sids_referenced_in_json; sids_live; } | sort -u
}

# ── History helpers ───────────────────────────────────────────

# Last /rename name for a session.
session_name() {
  [[ -f "$HIST" ]] || { echo "?"; return; }
  local n
  n=$(jq -r --arg s "$1" \
        'select(.sessionId==$s) | select(.display // "" | test("^/rename .+\\S")) | .display' \
        "$HIST" 2>/dev/null \
      | tail -1 | sed 's|^/rename ||')
  echo "${n:-(unnamed)}"
}

# Last activity timestamp for a session (history → file mtime fallback).
session_ts() {
  local ts=0
  if [[ -f "$HIST" ]]; then
    ts=$(jq -r --arg s "$1" 'select(.sessionId==$s) | .timestamp // 0' "$HIST" 2>/dev/null \
      | sort -n | tail -1)
  fi
  if [[ "${ts:-0}" == "0" && -f "${2:-}" ]]; then
    ts=$(stat -f %m "$2" 2>/dev/null || stat -c %Y "$2" 2>/dev/null || echo 0)
  fi
  echo "${ts:-0}"
}

# ── Path display ──────────────────────────────────────────────

# Build a slug→path map from .claude.json keys, returning the temp file path.
# Caller is responsible for `rm -f` after use.
build_slug_map() {
  local f
  f=$(mktemp -t claudeclean-slugs.XXXXXX)
  if [[ -f "$JSON" ]]; then
    jq -r '.projects // {} | keys[]' "$JSON" 2>/dev/null | while IFS= read -r p; do
      printf '%s\t%s\n' "$(path_to_slug "$p")" "$p" >> "$f"
    done
  fi
  echo "$f"
}

# Decode an encoded project slug to a real path. Authoritative source is the
# slug-map (built from .claude.json); falls back to a naive `-`→`/` decode for
# orphan dirs not registered in .claude.json. Encoding loses the `@` vs `/`
# distinction, so fallback paths get a `[?]` tag.
slug_to_path() {
  local slug="$1" map="$2" hit
  hit=$(awk -F'\t' -v s="$slug" '$1==s {print $2; exit}' "$map" 2>/dev/null || true)
  if [[ -n "$hit" ]]; then echo "$hit"; return; fi
  local p="${slug#-}"
  echo "/$(printf '%s' "$p" | tr '-' '/') [?]"
}

# Format a path for display (substitutes $HOME → ~).
pretty_path() { echo "${1/#$HOME/~}"; }

# ── Per-sid sidecar purge ────────────────────────────────────

# Remove every per-sid file claudeclean knows about. Caller must verify the sid is not
# live, and is responsible for top-level dry-run output. purge_sid is a no-op in dry
# mode (only ever called after a successful .jsonl removal).
purge_sid() {
  $DRY && return 0
  local sid="$1" d target f
  for d in file-history session-env tasks; do
    target="$CLAUDE_DIR/$d/$sid"
    [[ -d "$target" ]] || continue
    rm -rf "$target"
    dbg "purged $d/$sid"
  done
  # todos/<sid>-agent-<sid>.json (and any other todo file containing the sid).
  [[ -d "$CLAUDE_DIR/todos" ]] || return 0
  for f in "$CLAUDE_DIR/todos"/*"$sid"*; do
    [[ -f "$f" ]] || continue
    rm -f "$f"
    dbg "purged ${f#$CLAUDE_DIR/}"
  done
}

# ── Core: list sessions ──────────────────────────────────────

# Prints: <named|unnamed|live> <ts> <size> <sid> <file> <name> <slug> <pretty>
list_sessions() {
  local renamed live slug_map
  renamed=$(sids_renamed)
  live=$(sids_live)
  slug_map=$(build_slug_map)

  for pdir in "$PROJ"/*/; do
    [[ -d "$pdir" ]] || continue
    local slug pretty
    slug=$(basename "$pdir")
    pretty=$(pretty_path "$(slug_to_path "$slug" "$slug_map")")
    while IFS= read -r f; do
      [[ -n "$f" ]] || continue
      local sid ts sz kind name
      sid=$(basename "$f" .jsonl)
      is_uuid "$sid" || continue
      ts=$(session_ts "$sid" "$f")
      sz=$(du -sh "$f" 2>/dev/null | cut -f1 | xargs)
      if is_known "$live" "$sid"; then
        kind="live"; name=$(session_name "$sid")
        [[ "$name" == "(unnamed)" ]] && name="(live)"
      elif is_known "$renamed" "$sid"; then
        kind="named"; name=$(session_name "$sid")
      else
        kind="unnamed"; name="(unnamed)"
      fi
      printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$kind" "$ts" "$sz" "$sid" "$f" "$name" "$slug" "$pretty"
    done < <(find "$pdir" -maxdepth 1 -name "*.jsonl" -type f 2>/dev/null | sort)
  done

  rm -f "$slug_map"
}

# ── Cleanup steps ────────────────────────────────────────────

clean_history() {
  [[ -f "$HIST" ]] || return 0
  local remaining tmp before after
  remaining=$(sids_on_disk)
  before=$(wc -l < "$HIST" | xargs)
  tmp=$(mktemp)

  # Keep history rows whose sessionId is empty OR still has a .jsonl on disk.
  jq -c --arg ids "$remaining" '
    (.sessionId // "") as $sid |
    if $sid == "" then .
    elif ($ids | split("\n") | index($sid)) then .
    else empty
    end
  ' "$HIST" > "$tmp" 2>/dev/null || cp "$HIST" "$tmp"

  after=$(wc -l < "$tmp" | xargs)
  if $DRY; then
    [[ $before -ne $after ]] && dry "history: $before → $after entries"
    rm -f "$tmp"
  else
    mv "$tmp" "$HIST"
    [[ $before -ne $after ]] && say "history: $before → $after entries" || true
  fi
}

# Remove file-history/<sid>, session-env/<sid>, tasks/<sid>, todos/<sid>* whose sid is
# unknown (no .jsonl, not referenced, not live).
clean_orphan_sidecars() {
  local known total=0
  known=$(sids_known)

  local d sid base entry
  for d in file-history session-env tasks; do
    base="$CLAUDE_DIR/$d"
    [[ -d "$base" ]] || continue
    for entry in "$base"/*; do
      [[ -e "$entry" ]] || continue
      sid=$(basename "$entry")
      is_uuid "$sid" || continue
      is_known "$known" "$sid" && continue
      if $DRY; then
        dry "orphan $d/$sid"
      else
        rm -rf "$entry"
        dbg "orphan $d/$sid removed"
      fi
      total=$((total+1))
    done
  done

  # todos: format is <sid>-agent-<sid>.json (the lead sid identifies the session).
  if [[ -d "$CLAUDE_DIR/todos" ]]; then
    local f name
    for f in "$CLAUDE_DIR/todos"/*; do
      [[ -f "$f" ]] || continue
      name=$(basename "$f")
      sid="${name%%-agent-*}"
      is_uuid "$sid" || continue
      is_known "$known" "$sid" && continue
      if $DRY; then
        dry "orphan todos/$name"
      else
        rm -f "$f"
        dbg "orphan todos/$name removed"
      fi
      total=$((total+1))
    done
  fi

  [[ $total -gt 0 ]] && say "orphan sidecars: $total cleaned" || true
}

# Remove sessions/<pid>.json files whose pid is no longer alive (or has been reused
# by a non-claude process).
clean_stale_pidfiles() {
  local d="$CLAUDE_DIR/sessions"
  [[ -d "$d" ]] || return 0
  local total=0 f pid
  for f in "$d"/*.json; do
    [[ -f "$f" ]] || continue
    pid=$(jq -r '.pid // empty' "$f" 2>/dev/null)
    if [[ -z "$pid" ]] || ! pid_is_claude "$pid"; then
      if $DRY; then
        dry "stale sessions/$(basename "$f") (pid=${pid:-?})"
      else
        rm -f "$f"
        dbg "removed stale $(basename "$f")"
      fi
      total=$((total+1))
    fi
  done
  [[ $total -gt 0 ]] && say "stale pidfiles: $total cleaned" || true
}

# Remove .claude.json projects[] entries whose path doesn't exist AND has no on-disk
# session dir. Conservative: a registered path the user still has on disk is kept,
# even if no sessions exist for it yet.
clean_project_registry() {
  [[ -f "$JSON" ]] || return 0
  local on_disk_slugs=""
  [[ -d "$PROJ" ]] && on_disk_slugs=$(ls "$PROJ" 2>/dev/null | sort -u)

  local drops=() p
  while IFS= read -r p; do
    [[ -n "$p" ]] || continue
    [[ -e "$p" ]] && continue
    is_known "$on_disk_slugs" "$(path_to_slug "$p")" && continue
    drops+=("$p")
  done < <(jq -r '.projects // {} | keys[]' "$JSON" 2>/dev/null)

  [[ ${#drops[@]} -eq 0 ]] && return 0

  if $DRY; then
    for p in "${drops[@]}"; do dry ".claude.json drop: $p"; done
    return 0
  fi

  local tmp drop_json
  tmp=$(mktemp)
  drop_json=$(printf '%s\n' "${drops[@]}" | jq -Rsc 'split("\n") | map(select(length > 0))')
  jq --argjson drops "$drop_json" \
    '.projects |= with_entries(select((.key as $k | $drops | index($k)) | not))' \
    "$JSON" > "$tmp" && mv "$tmp" "$JSON"
  say ".claude.json: ${#drops[@]} dead project entries pruned"
}

# Wholesale-clean content-keyed dirs (paste-cache, cache, debug). Only with -a.
# shell-snapshots is age-gated to avoid yanking from a running shell.
clean_ephemeral() {
  hdr "Ephemeral data"
  local dir t c
  for dir in paste-cache cache debug; do
    t="$CLAUDE_DIR/$dir"
    [[ -d "$t" ]] || continue
    c=$(find "$t" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | xargs)
    [[ $c -eq 0 ]] && continue
    if $DRY; then
      dry "$dir/ ($c items)"
    else
      find "$t" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
      say "$dir/ ($c items)"
    fi
  done

  # shell-snapshots: only ones older than 1h (older than any running session's start).
  local snap="$CLAUDE_DIR/shell-snapshots"
  if [[ -d "$snap" ]]; then
    local cutoff_min=60
    local stale_count
    stale_count=$(find "$snap" -mindepth 1 -maxdepth 1 -type f -mmin "+$cutoff_min" 2>/dev/null | wc -l | xargs)
    if [[ $stale_count -gt 0 ]]; then
      if $DRY; then
        dry "shell-snapshots/ ($stale_count older than ${cutoff_min}m)"
      else
        find "$snap" -mindepth 1 -maxdepth 1 -type f -mmin "+$cutoff_min" -delete
        say "shell-snapshots/ ($stale_count older than ${cutoff_min}m)"
      fi
    fi
  fi
}

# ── Commands ─────────────────────────────────────────────────

cmd_clean() {
  local del=0 kept=0 skipped_live=0 sessions
  sessions=$(list_sessions)

  if [[ -n "$sessions" ]]; then
    # Group by slug
    local slugs
    slugs=$(echo "$sessions" | cut -f7 | sort -u)

    while IFS= read -r slug; do
      [[ -n "$slug" ]] || continue
      local proj_lines pretty total
      proj_lines=$(echo "$sessions" | awk -F'\t' -v s="$slug" '$7==s')
      pretty=$(echo "$proj_lines" | head -1 | cut -f8)
      total=$(echo "$proj_lines" | wc -l | xargs)

      hdr "$pretty ($total sessions)"

      local live_lines unnamed_lines named_lines
      live_lines=$(echo "$proj_lines"    | awk -F'\t' '$1=="live"')
      unnamed_lines=$(echo "$proj_lines" | awk -F'\t' '$1=="unnamed"')
      named_lines=$(echo "$proj_lines"   | awk -F'\t' '$1=="named"' | sort -t$'\t' -k2 -rn)

      # Live sessions: report and skip
      if [[ -n "$live_lines" ]]; then
        while IFS=$'\t' read -r _ _ sz sid _ name _ _; do
          ok "  Live (skip): ${B}$name${R} ${D}(${sid:0:8}…, $sz)${R}"
          skipped_live=$((skipped_live+1))
        done <<< "$live_lines"
      fi

      # Delete unnamed
      if ! $KEEP_UNNAMED && [[ -n "$unnamed_lines" ]]; then
        while IFS=$'\t' read -r _ _ sz sid file _ _ _; do
          if $DRY; then
            dry "  Delete ${D}${sid:0:8}…${R} ($sz)"
          else
            rm -f "$file"
            purge_sid "$sid"
            say "Deleted ${D}${sid:0:8}…${R} ($sz)"
          fi
          del=$((del+1))
        done <<< "$unnamed_lines"
      fi

      # Enforce max on named
      if [[ -n "$named_lines" ]]; then
        local i=0
        while IFS=$'\t' read -r _ _ sz sid file name _ _; do
          i=$((i+1))
          if [[ $i -le $MAX ]]; then
            ok "  Keep: ${B}$name${R} ${D}(${sid:0:8}…)${R}"
            kept=$((kept+1))
          else
            if $DRY; then
              dry "  Overflow: ${B}$name${R} ${D}(${sid:0:8}…)${R}"
            else
              rm -f "$file"
              purge_sid "$sid"
              say "Deleted overflow: ${B}$name${R} ${D}(${sid:0:8}…)${R}"
            fi
            del=$((del+1))
          fi
        done <<< "$named_lines"
      fi
    done <<< "$slugs"
  fi

  # Empty project dirs (after sweeping) → drop them.
  if [[ -d "$PROJ" ]]; then
    local p
    for p in "$PROJ"/*/; do
      [[ -d "$p" ]] || continue
      if [[ -z "$(find "$p" -maxdepth 1 -name "*.jsonl" -type f 2>/dev/null | head -1)" ]]; then
        if $DRY; then
          dry "empty project dir: $(basename "$p")"
        else
          rm -rf "$p"
          dbg "removed empty project dir: $(basename "$p")"
        fi
      fi
    done
  fi

  clean_orphan_sidecars
  clean_history
  clean_stale_pidfiles
  clean_project_registry

  $EPHEMERAL && clean_ephemeral || true

  hdr "Summary"
  $DRY && warn "DRY RUN, nothing modified" || true
  say "Deleted: $del  Kept: $kept  Live skipped: $skipped_live"
  echo ""
}

cmd_list() {
  local sessions
  sessions=$(list_sessions)
  [[ -z "$sessions" ]] && { say "No sessions found"; return; }

  local slugs
  slugs=$(echo "$sessions" | cut -f7 | sort -u)

  while IFS= read -r slug; do
    [[ -n "$slug" ]] || continue
    local proj_lines pretty total
    proj_lines=$(echo "$sessions" | awk -F'\t' -v s="$slug" '$7==s')
    pretty=$(echo "$proj_lines" | head -1 | cut -f8)
    total=$(echo "$proj_lines" | wc -l | xargs)

    hdr "$pretty ($total sessions)"

    # Live first, then named (recent→old), then unnamed
    echo "$proj_lines" | awk -F'\t' '
      $1=="live"    {print "0\t" $0}
      $1=="named"   {print "1\t" $0}
      $1=="unnamed" {print "2\t" $0}
    ' | sort -t$'\t' -k1,1 -k3,3rn | cut -f2- | while IFS=$'\t' read -r kind _ sz sid _ name _ _; do
      case "$kind" in
        live)    printf "%b\n" "${cyn}●${R} ${B}$name${R} ${D}${sid:0:8}… ($sz, live)${R}" ;;
        named)   printf "%b\n" "${grn}✓${R} ${B}$name${R} ${D}${sid:0:8}… ($sz)${R}" ;;
        unnamed) printf "%b\n" "${cyn}│${R} ${D}(unnamed) ${sid:0:8}… ($sz)${R}" ;;
      esac
    done
  done <<< "$slugs"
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
  [[ $count -gt 1 ]] && die "Ambiguous prefix '$pattern' matches $count sessions; be more specific"

  local kind sid file name sz
  IFS=$'\t' read -r kind _ sz sid file name _ _ <<< "$matches"

  if [[ "$kind" == "live" ]]; then
    die "Refusing to delete live session ${sid:0:8}… (kill the running claude first)"
  fi

  if $DRY; then
    dry "Would delete: ${B}$name${R} ${D}(${sid:0:8}…, $sz)${R}"
  else
    rm -f "$file"
    purge_sid "$sid"
    ok "Deleted: ${B}$name${R} ${D}(${sid:0:8}…, $sz)${R}"
    clean_history
  fi
}

cmd_interactive() {
  local sessions
  sessions=$(list_sessions)
  [[ -z "$sessions" ]] && { say "No sessions found"; return; }

  echo ""
  local i=0 sids=() files=() kinds=()
  while IFS=$'\t' read -r kind _ sz sid file name _ pretty; do
    i=$((i+1))
    sids+=("$sid"); files+=("$file"); kinds+=("$kind")
    case "$kind" in
      live)    printf "  %b\n" "${B}$i)${R} ${cyn}● live${R} ${B}$name${R} ${D}[$pretty] ${sid:0:8}… ($sz)${R}" ;;
      named)   printf "  %b\n" "${B}$i)${R} ${B}$name${R} ${D}[$pretty] ${sid:0:8}… ($sz)${R}" ;;
      unnamed) printf "  %b\n" "${B}$i)${R} ${D}(unnamed) [$pretty] ${sid:0:8}… ($sz)${R}" ;;
    esac
  done <<< "$sessions"

  echo ""
  printf "%b" "${B}Delete which? ${R}${D}(numbers separated by spaces, or 'q' to quit)${R} "
  read -r input
  [[ "$input" == "q" || -z "$input" ]] && return

  local del=0
  for idx in $input; do
    if [[ "$idx" =~ ^[0-9]+$ ]] && [[ $idx -ge 1 ]] && [[ $idx -le $i ]]; then
      local pos=$((idx - 1))
      if [[ "${kinds[$pos]}" == "live" ]]; then
        warn "Skipping live session ${sids[$pos]:0:8}…"
        continue
      fi
      if $DRY; then
        dry "Would delete ${sids[$pos]:0:8}…"
      else
        rm -f "${files[$pos]}"
        purge_sid "${sids[$pos]}"
        ok "Deleted ${sids[$pos]:0:8}…"
      fi
      del=$((del+1))
    else
      warn "Skipping invalid: $idx"
    fi
  done

  [[ $del -gt 0 ]] && ! $DRY && clean_history
  say "Deleted $del sessions"
}

# ── Scheduled job ────────────────────────────────────────────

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
Description=claudeclean: Prune Claude Code sessions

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

# ── Usage ────────────────────────────────────────────────────

usage() {
  printf "%b" "
${B}claudeclean${R}: Prune Claude Code sessions and orphan data

${B}COMMANDS${R}
  clean          Delete unnamed + cap named per project; sweep orphans ${D}(default)${R}
  ls             List all sessions
  rm <id>        Delete session by ID prefix (also purges per-session data)
  pick           Interactive delete
  cron install   Install daily scheduled job
  cron remove    Remove scheduled job

${B}FLAGS${R}
  -n N           Max named sessions per project ${D}(default: 5)${R}
  -d             Dry run (preview only)
  -k             Keep unnamed sessions
  -a             Also clean ephemeral data (paste-cache, cache, debug, old shell-snapshots)
  -v             Verbose
  -h             Help

${B}WHAT GETS CLEANED${R}
  • Unnamed sessions (without ${D}-k${R})
  • Overflow named sessions (newest ${D}-n${R} per project kept)
  • Per-session sidecar dirs: file-history/, session-env/, tasks/, todos/<sid>*
  • Orphan sidecars (no .jsonl anywhere, not currently running)
  • Stale sessions/<pid>.json files (dead pids)
  • .claude.json projects[] entries pointing to deleted dirs
  • history.jsonl rows for deleted sessions
  • Empty project dirs under projects/

${B}WHAT IS PROTECTED${R}
  • Live sessions (pid in ~/.claude/sessions/<pid>.json is alive)
  • Their .jsonl, sidecar dirs, and pidfile
  • Project entries with surviving named sessions, even if path is gone

${B}EXAMPLES${R}
  claudeclean                  # Clean with defaults
  claudeclean -d               # Preview (dry run)
  claudeclean ls               # List all sessions
  claudeclean rm 2acf51        # Delete by prefix (incl. sidecars)
  claudeclean pick             # Interactive picker
  claudeclean -n 3 -a          # Strict + ephemeral
  claudeclean cron install     # Auto-clean daily

"
}

# ── Parse args ───────────────────────────────────────────────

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

if [[ ${#POSITIONAL[@]} -gt 0 ]]; then
  CMD="${POSITIONAL[0]}"
  SUBCMD="${POSITIONAL[1]:-}"
fi

need jq

case "$CMD" in
  clean)              cmd_clean ;;
  ls|list)            cmd_list ;;
  rm|delete)          cmd_delete "$SUBCMD" ;;
  pick|interactive|i) cmd_interactive ;;
  cron)
    case "$SUBCMD" in
      install|on)    cmd_cron_install ;;
      remove|off|rm) cmd_cron_uninstall ;;
      *)             die "Usage: claudeclean cron [install|remove]" ;;
    esac ;;
  *) die "Unknown command: $CMD (try claudeclean -h)" ;;
esac
