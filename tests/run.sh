#!/usr/bin/env bash
# Test suite for claudeclean.
#
# Each test creates a sandboxed CLAUDE_DIR via env override, populates a scenario,
# runs claudeclean, and asserts the resulting state.

set -uo pipefail

cd "$(dirname "$0")"
source ./lib.sh
_init_counters

# ─────────────────────────────────────────────────────────────────────────────
# Section 1: per-project session classification + capping
# ─────────────────────────────────────────────────────────────────────────────

t_unnamed_deleted() {
  register_project "/home/u/proj"
  make_session "/home/u/proj" "11111111-1111-1111-1111-111111111111" "" 1000
  out=$(run_cc clean)
  assert_missing "$CLAUDE_DIR/projects/$(slug /home/u/proj)/11111111-1111-1111-1111-111111111111.jsonl"
}

t_named_kept() {
  register_project "/home/u/proj"
  make_session "/home/u/proj" "22222222-2222-2222-2222-222222222222" "myname" 2000
  out=$(run_cc clean)
  assert_exists "$CLAUDE_DIR/projects/$(slug /home/u/proj)/22222222-2222-2222-2222-222222222222.jsonl"
}

t_overflow_capped() {
  register_project "/home/u/proj"
  for i in 1 2 3 4 5 6 7; do
    sid=$(printf '%08d-0000-0000-0000-000000000000' "$i")
    make_session "/home/u/proj" "$sid" "named-$i" "$((1000 + i))"
  done
  out=$(run_cc clean -n 5)
  pdir="$CLAUDE_DIR/projects/$(slug /home/u/proj)"
  count=$(ls "$pdir" 2>/dev/null | wc -l | xargs)
  assert_eq "$count" "5" "5 most-recent named sessions kept"
  # newest 5 = sids 3..7 (highest timestamps)
  assert_exists "$pdir/00000007-0000-0000-0000-000000000000.jsonl"
  assert_exists "$pdir/00000003-0000-0000-0000-000000000000.jsonl"
  assert_missing "$pdir/00000001-0000-0000-0000-000000000000.jsonl"
  assert_missing "$pdir/00000002-0000-0000-0000-000000000000.jsonl"
}

# ─────────────────────────────────────────────────────────────────────────────
# Section 2: live-session protection
# ─────────────────────────────────────────────────────────────────────────────

t_live_session_protected() {
  # An unnamed session that's currently running must NOT be deleted.
  register_project "/home/u/proj"
  sid="aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
  make_session "/home/u/proj" "$sid" "" 1000
  make_sidecar "$sid"
  mark_live "$sid"   # uses our own pid
  out=$(run_cc clean)
  assert_exists "$CLAUDE_DIR/projects/$(slug /home/u/proj)/$sid.jsonl"
  assert_exists "$CLAUDE_DIR/file-history/$sid"
  assert_exists "$CLAUDE_DIR/session-env/$sid"
}

t_live_session_protected_under_a() {
  # `-a` (ephemeral) must not nuke a live session's per-sid data
  register_project "/home/u/proj"
  sid="bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
  make_session "/home/u/proj" "$sid" "" 1000
  make_sidecar "$sid"
  mark_live "$sid"
  out=$(run_cc clean -a)
  assert_exists "$CLAUDE_DIR/file-history/$sid"
  assert_exists "$CLAUDE_DIR/session-env/$sid"
  assert_exists "$CLAUDE_DIR/todos/${sid}-agent-${sid}.json"
}

# ─────────────────────────────────────────────────────────────────────────────
# Section 3: per-sid data cleanup when session deleted
# ─────────────────────────────────────────────────────────────────────────────

t_unnamed_deleted_purges_sidecars() {
  register_project "/home/u/proj"
  sid="cccccccc-cccc-cccc-cccc-cccccccccccc"
  make_session "/home/u/proj" "$sid" "" 1000
  make_sidecar "$sid"
  out=$(run_cc clean)
  assert_missing "$CLAUDE_DIR/file-history/$sid"
  assert_missing "$CLAUDE_DIR/session-env/$sid"
  assert_missing "$CLAUDE_DIR/tasks/$sid"
  assert_missing "$CLAUDE_DIR/todos/${sid}-agent-${sid}.json"
}

t_rm_purges_sidecars() {
  register_project "/home/u/proj"
  sid="dddddddd-dddd-dddd-dddd-dddddddddddd"
  make_session "/home/u/proj" "$sid" "named" 1000
  make_sidecar "$sid"
  out=$(run_cc rm "${sid:0:8}")
  assert_missing "$CLAUDE_DIR/projects/$(slug /home/u/proj)/$sid.jsonl"
  assert_missing "$CLAUDE_DIR/file-history/$sid"
  assert_missing "$CLAUDE_DIR/session-env/$sid"
}

# ─────────────────────────────────────────────────────────────────────────────
# Section 4: orphan sidecar cleanup (sids with no .jsonl anywhere)
# ─────────────────────────────────────────────────────────────────────────────

t_orphan_sidecars_cleaned() {
  # A file-history dir / session-env dir / todos file for a session that has no .jsonl
  # anywhere and isn't live → orphan, should be removed.
  register_project "/home/u/proj"
  sid="eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee"
  make_sidecar "$sid"   # but no make_session, no live mark
  out=$(run_cc clean)
  assert_missing "$CLAUDE_DIR/file-history/$sid"
  assert_missing "$CLAUDE_DIR/session-env/$sid"
  assert_missing "$CLAUDE_DIR/tasks/$sid"
  assert_missing "$CLAUDE_DIR/todos/${sid}-agent-${sid}.json"
}

t_named_session_sidecars_kept() {
  # A named session that's kept (under cap) → its sidecars must NOT be touched.
  register_project "/home/u/proj"
  sid="ffffffff-ffff-ffff-ffff-ffffffffffff"
  make_session "/home/u/proj" "$sid" "important" 5000
  make_sidecar "$sid"
  out=$(run_cc clean)
  assert_exists "$CLAUDE_DIR/file-history/$sid"
  assert_exists "$CLAUDE_DIR/session-env/$sid"
  assert_exists "$CLAUDE_DIR/todos/${sid}-agent-${sid}.json"
}

# ─────────────────────────────────────────────────────────────────────────────
# Section 5: .claude.json project-entry pruning
# ─────────────────────────────────────────────────────────────────────────────

t_prunes_dead_project_entry() {
  # Project registered for path that doesn't exist on disk and has no sessions → prune.
  register_project "/totally/fake/path/$$"   # unique nonexistent
  out=$(run_cc clean)
  keys=$(jq -r '.projects | keys[]' "$JSON_FILE")
  assert_not_contains "$keys" "/totally/fake/path/$$" "dead project entry pruned from .claude.json"
}

t_keeps_real_project_entry() {
  mkdir -p "$HOME_OVERRIDE/realproj"
  register_project "$HOME_OVERRIDE/realproj"
  out=$(run_cc clean)
  keys=$(jq -r '.projects | keys[]' "$JSON_FILE")
  assert_contains "$keys" "$HOME_OVERRIDE/realproj" "real project entry kept"
}

t_keeps_project_with_sessions_even_if_path_gone() {
  # If the dir is gone but there are still session files, keep (user might want to recover).
  register_project "/poof/gone" "99999999-9999-9999-9999-999999999999"
  make_session "/poof/gone" "99999999-9999-9999-9999-999999999999" "had-name" 1000
  out=$(run_cc clean)
  keys=$(jq -r '.projects | keys[]' "$JSON_FILE")
  assert_contains "$keys" "/poof/gone" "project with surviving named session is kept"
}

# ─────────────────────────────────────────────────────────────────────────────
# Section 6: stale sessions/<pid>.json
# ─────────────────────────────────────────────────────────────────────────────

t_stale_pidfile_pruned() {
  sid="abababab-abab-abab-abab-abababababab"
  mark_stale_pidfile "$sid"
  pidfile=$(ls "$CLAUDE_DIR/sessions/"*.json 2>/dev/null | head -1)
  assert_exists "$pidfile"
  out=$(run_cc clean)
  # After clean, stale pidfile should be gone
  count=$(ls "$CLAUDE_DIR/sessions/" 2>/dev/null | wc -l | xargs)
  assert_eq "$count" "0" "stale sessions/<pid>.json removed"
}

t_live_pidfile_kept() {
  sid="cdcdcdcd-cdcd-cdcd-cdcd-cdcdcdcdcdcd"
  mark_live "$sid"
  out=$(run_cc clean)
  count=$(ls "$CLAUDE_DIR/sessions/" 2>/dev/null | wc -l | xargs)
  assert_eq "$count" "1" "live sessions/<pid>.json preserved"
}

# ─────────────────────────────────────────────────────────────────────────────
# Section 7: dry-run safety
# ─────────────────────────────────────────────────────────────────────────────

t_dry_run_modifies_nothing() {
  register_project "/home/u/proj"
  sid="d1d1d1d1-d1d1-d1d1-d1d1-d1d1d1d1d1d1"
  make_session "/home/u/proj" "$sid" "" 1000
  make_sidecar "$sid"
  before=$(find "$CLAUDE_DIR" -type f | sort | sha256sum)
  out=$(run_cc clean -d)
  out2=$(run_cc clean -d -a)
  after=$(find "$CLAUDE_DIR" -type f | sort | sha256sum)
  assert_eq "$after" "$before" "dry run leaves filesystem identical"
  assert_contains "$out" "dry" "dry-run output indicates dry mode"
}

# ─────────────────────────────────────────────────────────────────────────────
# Section 8: list/pretty-printing
# ─────────────────────────────────────────────────────────────────────────────

t_pretty_path_uses_claude_json() {
  # The encoded slug for /Users/toor/Developer/noIRL/@xantium would naively decode to
  # //xantium because @ also encodes as -. Real path comes from .claude.json keys.
  register_project "/Users/toor/Developer/noIRL/@xantium"
  make_session "/Users/toor/Developer/noIRL/@xantium" "0a0a0a0a-0a0a-0a0a-0a0a-0a0a0a0a0a0a" "" 1000
  out=$(run_cc ls)
  assert_contains "$out" "@xantium" "ls shows real @xantium path, not //xantium"
  assert_not_contains "$out" "//xantium" "no double-slash decoding bug"
}

# ─────────────────────────────────────────────────────────────────────────────
# Section 9: history.jsonl pruning
# ─────────────────────────────────────────────────────────────────────────────

t_history_pruned_for_deleted_sessions() {
  register_project "/home/u/proj"
  sid_keep="ffffffff-ffff-ffff-ffff-fffffffffff1"
  sid_drop="ffffffff-ffff-ffff-ffff-fffffffffff2"
  make_session "/home/u/proj" "$sid_keep" "keep" 1000
  make_session "/home/u/proj" "$sid_drop" "" 1000   # unnamed → will be deleted
  before=$(wc -l < "$CLAUDE_DIR/history.jsonl" | xargs)
  out=$(run_cc clean)
  after=$(wc -l < "$CLAUDE_DIR/history.jsonl" | xargs)
  assert_contains "$(cat "$CLAUDE_DIR/history.jsonl")" "$sid_keep" "kept session history retained"
  assert_not_contains "$(cat "$CLAUDE_DIR/history.jsonl")" "$sid_drop" "dropped session history pruned"
}

# ─────────────────────────────────────────────────────────────────────────────
# Section 10: ephemeral content-keyed dirs (paste-cache, cache)
# ─────────────────────────────────────────────────────────────────────────────

t_ephemeral_cleaned_with_a() {
  echo "stale" > "$CLAUDE_DIR/paste-cache/abc.txt"
  echo "stale" > "$CLAUDE_DIR/cache/changelog.md"
  out=$(run_cc clean -a)
  assert_missing "$CLAUDE_DIR/paste-cache/abc.txt"
  assert_missing "$CLAUDE_DIR/cache/changelog.md"
}

t_ephemeral_untouched_without_a() {
  echo "stale" > "$CLAUDE_DIR/paste-cache/abc.txt"
  out=$(run_cc clean)
  assert_exists "$CLAUDE_DIR/paste-cache/abc.txt"
}

# ─────────────────────────────────────────────────────────────────────────────
# Section 11: edge cases
# ─────────────────────────────────────────────────────────────────────────────

t_empty_project_dir_removed() {
  # A project dir with no .jsonl files should be removed.
  mkdir -p "$CLAUDE_DIR/projects/-home-u-empty"
  out=$(run_cc clean)
  assert_missing "$CLAUDE_DIR/projects/-home-u-empty"
}

t_project_dir_with_named_kept() {
  register_project "/home/u/proj"
  make_session "/home/u/proj" "11000000-0000-0000-0000-000000000001" "named" 1000
  out=$(run_cc clean)
  assert_exists "$CLAUDE_DIR/projects/-home-u-proj"
}

t_keep_unnamed_flag() {
  register_project "/home/u/proj"
  sid="22000000-0000-0000-0000-000000000002"
  make_session "/home/u/proj" "$sid" "" 1000
  out=$(run_cc clean -k)
  assert_exists "$CLAUDE_DIR/projects/-home-u-proj/$sid.jsonl"
}

t_deletes_orphan_only_in_specific_dirs() {
  # Make sure clean_orphan_sidecars doesn't delete unrelated files in those dirs.
  echo "stay" > "$CLAUDE_DIR/file-history/.keep"
  mkdir -p "$CLAUDE_DIR/file-history/notauuid"
  echo "stay" > "$CLAUDE_DIR/file-history/notauuid/x"
  out=$(run_cc clean)
  assert_exists "$CLAUDE_DIR/file-history/.keep"
  assert_exists "$CLAUDE_DIR/file-history/notauuid"
}

t_rm_refuses_live() {
  register_project "/home/u/proj"
  sid="33000000-0000-0000-0000-000000000003"
  make_session "/home/u/proj" "$sid" "named" 1000
  mark_live "$sid"
  out=$(run_cc rm "${sid:0:8}" 2>&1 || true)
  assert_contains "$out" "Refusing" "rm refuses live session"
  assert_exists "$CLAUDE_DIR/projects/$(slug /home/u/proj)/$sid.jsonl"
}

t_rm_ambiguous_prefix() {
  register_project "/home/u/proj"
  make_session "/home/u/proj" "44440000-0000-0000-0000-000000000001" "a" 1000
  make_session "/home/u/proj" "44440000-0000-0000-0000-000000000002" "b" 2000
  out=$(run_cc rm "4444" 2>&1 || true)
  assert_contains "$out" "Ambiguous" "rm rejects ambiguous prefix"
  assert_exists "$CLAUDE_DIR/projects/-home-u-proj/44440000-0000-0000-0000-000000000001.jsonl"
}

t_rm_no_match() {
  out=$(run_cc rm "deadbeef" 2>&1 || true)
  assert_contains "$out" "No session" "rm errors on no match"
}

t_handles_no_history_jsonl() {
  rm -f "$CLAUDE_DIR/history.jsonl"
  register_project "/home/u/proj"
  make_session "/home/u/proj" "55000000-0000-0000-0000-000000000005" "" 1000
  : > "$CLAUDE_DIR/history.jsonl"   # but ensure file exists for reset
  rm -f "$CLAUDE_DIR/history.jsonl"
  out=$(run_cc clean)
  # Should not crash; unnamed should still be deleted (renamed_ids returns empty)
  assert_missing "$CLAUDE_DIR/projects/-home-u-proj/55000000-0000-0000-0000-000000000005.jsonl"
}

t_handles_no_claude_json() {
  rm -f "$JSON_FILE"
  mkdir -p "$CLAUDE_DIR/projects/-home-u-proj"
  sid="66000000-0000-0000-0000-000000000006"
  printf '{"sessionId":"%s","cwd":"/home/u/proj"}\n' "$sid" > "$CLAUDE_DIR/projects/-home-u-proj/$sid.jsonl"
  out=$(run_cc clean 2>&1)
  # Without .claude.json the script should still clean unnamed; just no project pruning.
  assert_missing "$CLAUDE_DIR/projects/-home-u-proj/$sid.jsonl"
}

t_protects_jsonl_referenced_in_json() {
  # Session id that has no .jsonl but is .lastSessionId of a real project. Its sidecars should NOT be swept.
  # (because the user might still expect to resume from history).
  register_project "/home/u/proj" "77000000-0000-0000-0000-000000000007"
  make_sidecar "77000000-0000-0000-0000-000000000007"
  out=$(run_cc clean)
  # Sidecar should be kept because lastSessionId references it.
  assert_exists "$CLAUDE_DIR/file-history/77000000-0000-0000-0000-000000000007"
}

t_history_keep_lines_without_sessionid() {
  # Some history rows have no sessionId field (e.g. system events). Don't drop them.
  register_project "/home/u/proj"
  make_session "/home/u/proj" "88000000-0000-0000-0000-000000000008" "named" 1000
  echo '{"display":"system message","timestamp":1000}' >> "$CLAUDE_DIR/history.jsonl"
  out=$(run_cc clean)
  assert_contains "$(cat "$CLAUDE_DIR/history.jsonl")" "system message" "non-sid history rows preserved"
}

t_idempotent() {
  # Run clean twice; second run should be a no-op (nothing left to do).
  register_project "/home/u/proj"
  make_session "/home/u/proj" "99000000-0000-0000-0000-000000000009" "" 1000
  make_sidecar "99000000-0000-0000-0000-000000000009"
  echo stale > "$CLAUDE_DIR/cache/x"
  run_cc clean -a > /dev/null
  before=$(find "$CLAUDE_DIR" -type f | sort | sha256sum)
  run_cc clean -a > /dev/null
  after=$(find "$CLAUDE_DIR" -type f | sort | sha256sum)
  assert_eq "$after" "$before" "second clean is a no-op"
}

t_path_with_special_chars() {
  # Project paths with @ and spaces shouldn't break encoding/decoding.
  local p="/Users/toor/Developer/IRL/@byme/claudeclean"
  register_project "$p"
  make_session "$p" "aabbccdd-aabb-aabb-aabb-aabbccddeeff" "" 1000
  out=$(run_cc ls)
  assert_contains "$out" "@byme/claudeclean" "ls shows real @byme path"
}

t_shell_snapshots_protected() {
  # A recently-created shell-snapshot should NOT be deleted by -a.
  echo "snap" > "$CLAUDE_DIR/shell-snapshots/snapshot-zsh-now-abc.sh"
  out=$(run_cc clean -a)
  assert_exists "$CLAUDE_DIR/shell-snapshots/snapshot-zsh-now-abc.sh"
}

t_shell_snapshots_old_swept() {
  # Old shell-snapshots (>1h) should be deleted by -a.
  echo "snap" > "$CLAUDE_DIR/shell-snapshots/snapshot-zsh-old-xyz.sh"
  # Make it 2h old
  touch -t "$(date -v-2H +%Y%m%d%H%M)" "$CLAUDE_DIR/shell-snapshots/snapshot-zsh-old-xyz.sh" 2>/dev/null \
    || touch -d "2 hours ago" "$CLAUDE_DIR/shell-snapshots/snapshot-zsh-old-xyz.sh"
  out=$(run_cc clean -a)
  assert_missing "$CLAUDE_DIR/shell-snapshots/snapshot-zsh-old-xyz.sh"
}

# ─────────────────────────────────────────────────────────────────────────────
# Run all
# ─────────────────────────────────────────────────────────────────────────────

main() {
  test_case "unnamed sessions deleted"                    t_unnamed_deleted
  test_case "named sessions kept"                         t_named_kept
  test_case "overflow named capped"                       t_overflow_capped
  test_case "live session protected from clean"           t_live_session_protected
  test_case "live session protected under -a"             t_live_session_protected_under_a
  test_case "deleted unnamed purges sidecars"             t_unnamed_deleted_purges_sidecars
  test_case "rm purges sidecars"                          t_rm_purges_sidecars
  test_case "orphan sidecars cleaned"                     t_orphan_sidecars_cleaned
  test_case "named session sidecars kept"                 t_named_session_sidecars_kept
  test_case "dead .claude.json project entry pruned"      t_prunes_dead_project_entry
  test_case "real .claude.json project entry kept"        t_keeps_real_project_entry
  test_case "project with sessions kept even if path gone" t_keeps_project_with_sessions_even_if_path_gone
  test_case "stale sessions/<pid>.json pruned"            t_stale_pidfile_pruned
  test_case "live sessions/<pid>.json kept"               t_live_pidfile_kept
  test_case "dry run modifies nothing"                    t_dry_run_modifies_nothing
  test_case "pretty path uses .claude.json"               t_pretty_path_uses_claude_json
  test_case "history pruned for deleted sessions"         t_history_pruned_for_deleted_sessions
  test_case "ephemeral cleaned with -a"                   t_ephemeral_cleaned_with_a
  test_case "ephemeral untouched without -a"              t_ephemeral_untouched_without_a

  test_case "empty project dir removed"                   t_empty_project_dir_removed
  test_case "project dir with named kept"                 t_project_dir_with_named_kept
  test_case "keep-unnamed flag honored"                   t_keep_unnamed_flag
  test_case "non-uuid entries in sidecar dirs ignored"    t_deletes_orphan_only_in_specific_dirs
  test_case "rm refuses live session"                     t_rm_refuses_live
  test_case "rm rejects ambiguous prefix"                 t_rm_ambiguous_prefix
  test_case "rm errors on no match"                       t_rm_no_match
  test_case "no history.jsonl tolerated"                  t_handles_no_history_jsonl
  test_case "no .claude.json tolerated"                   t_handles_no_claude_json
  test_case "lastSessionId reference protects sidecar"    t_protects_jsonl_referenced_in_json
  test_case "history rows w/o sessionId preserved"        t_history_keep_lines_without_sessionid
  test_case "second clean is idempotent"                  t_idempotent
  test_case "path with @ and special chars"               t_path_with_special_chars
  test_case "recent shell-snapshot protected"             t_shell_snapshots_protected
  test_case "old shell-snapshot swept by -a"              t_shell_snapshots_old_swept
  summary
}

main "$@"
