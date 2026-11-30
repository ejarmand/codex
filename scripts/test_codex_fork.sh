#!/bin/bash
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
CODEX_FORK="$SCRIPT_DIR/codex-fork"

PASS=0
FAIL=0

TMP_ROOT=$(mktemp -d)
trap 'rm -rf "$TMP_ROOT"' EXIT

export GIT_AUTHOR_NAME="Test Author"
export GIT_AUTHOR_EMAIL="test@example.com"
export GIT_COMMITTER_NAME="Test Committer"
export GIT_COMMITTER_EMAIL="test@example.com"

assert_eq() {
  local expected=$1 actual=$2 msg=$3
  if [[ "$expected" != "$actual" ]]; then
    echo "FAIL: $msg (expected '$expected', got '$actual')" >&2
    return 1
  fi
}

run_test() {
  local name=$1 status
  set +e
  (set -euo pipefail; "$name")
  status=$?
  set -e
  if [[ "$status" -eq 0 ]]; then
    echo "PASS: $name"
    PASS=$((PASS + 1))
  else
    echo "FAIL: $name" >&2
    FAIL=$((FAIL + 1))
  fi
}

# Build a temporary environment with:
# - bare upstream.git containing tags rust-v0.169.0 and rust-v0.170.0
# - bare origin.git initially matching rust-v0.169.0 + one fork commit
# - local repo with shallow rust-v0.169.0 fetched via file:// --depth 1
# Sets UPSTREAM_DIR, ORIGIN_DIR, WORK_DIR.
setup_repos() {
  local case_dir=$1
  mkdir -p "$case_dir"
  UPSTREAM_DIR="$case_dir/upstream.git"
  ORIGIN_DIR="$case_dir/origin.git"
  WORK_DIR="$case_dir/local"
  local seed="$case_dir/seed"

  git init -q --bare "$UPSTREAM_DIR"
  git init -q --bare "$ORIGIN_DIR"

  git init -q -b main "$seed"
  printf 'upstream v1\n' >"$seed/conflict.txt"
  printf 'base\n' >"$seed/keep.txt"
  git -C "$seed" add conflict.txt keep.txt
  git -C "$seed" commit -q -m "Upstream 0.169.0"
  git -C "$seed" tag -a "rust-v0.169.0" -m "rust-v0.169.0"

  printf 'intermediate\n' >"$seed/other.txt"
  git -C "$seed" add other.txt
  git -C "$seed" commit -q -m "Upstream intermediate"

  printf 'upstream v2\n' >"$seed/conflict.txt"
  git -C "$seed" add conflict.txt
  git -C "$seed" commit -q -m "Upstream 0.170.0"
  git -C "$seed" tag -a "rust-v0.170.0" -m "rust-v0.170.0"

  git -C "$seed" push -q "file://$UPSTREAM_DIR" main --tags
  git -C "$seed" push -q "file://$ORIGIN_DIR" main --tags

  git init -q -b ws-keepalive "$WORK_DIR"
  git -C "$WORK_DIR" remote add upstream "file://$UPSTREAM_DIR"
  git -C "$WORK_DIR" remote add origin "file://$ORIGIN_DIR"
  git -C "$WORK_DIR" fetch -q --depth 1 upstream tag "rust-v0.169.0"
  git -C "$WORK_DIR" checkout -q -B ws-keepalive "rust-v0.169.0"
  printf 'fork base\n' >"$WORK_DIR/keep.txt"
  git -C "$WORK_DIR" add keep.txt
  git -C "$WORK_DIR" commit -q -m "Fork keepalive patch"
  git -C "$WORK_DIR" push -q origin ws-keepalive
}

# Helper to create a second shallow clone at rust-v0.170.0 + commit and push to origin.
push_origin_on_tag() {
  local case_dir=$1 tag=$2 msg=$3 content=$4
  local other="$case_dir/other-$RANDOM"
  git init -q -b ws-keepalive "$other"
  git -C "$other" remote add upstream "file://$UPSTREAM_DIR"
  git -C "$other" remote add origin "file://$ORIGIN_DIR"
  git -C "$other" fetch -q --depth 1 upstream tag "$tag"
  git -C "$other" checkout -q -B ws-keepalive "$tag"
  printf '%s\n' "$content" >"$other/keep.txt"
  git -C "$other" add keep.txt
  git -C "$other" commit -q -m "$msg"
  git -C "$other" push -q --force origin ws-keepalive
  git -C "$other" rev-parse HEAD
}

test_version_cmp() {
  # shellcheck source=/dev/null
  source "$CODEX_FORK"
  assert_eq "-1" "$(version_cmp 0.169.0 0.170.0)" "0.169.0 < 0.170.0"
  assert_eq "1" "$(version_cmp 0.170.0 0.169.0)" "0.170.0 > 0.169.0"
  assert_eq "0" "$(version_cmp 0.170.0 0.170.0)" "0.170.0 == 0.170.0"
  assert_eq "-1" "$(version_cmp 0.9.0 0.10.0)" "0.9.0 < 0.10.0"
  assert_eq "-1" "$(version_cmp 0.170.0-alpha.1 0.170.0)" "prerelease < release"
  assert_eq "1" "$(version_cmp 0.170.0 0.170.0-alpha.1)" "release > prerelease"
  assert_eq "-1" "$(version_cmp 0.170.0-alpha.2 0.170.0-alpha.10)" "alpha.2 < alpha.10"
}

test_prepare_branch_same_base_fast_forwards() {
  local dir="$TMP_ROOT/same-base-ff"
  setup_repos "$dir"

  # Simulate a PR merged on GitHub onto origin/ws-keepalive (same base 0.169.0).
  local other="$dir/other"
  git clone -q -b ws-keepalive "file://$ORIGIN_DIR" "$other"
  printf 'pr change\n' >"$other/pr.txt"
  git -C "$other" add pr.txt
  git -C "$other" commit -q -m "Merged PR"
  git -C "$other" push -q origin ws-keepalive
  local expected_head
  expected_head=$(git -C "$other" rev-parse HEAD)

  # shellcheck source=/dev/null
  source "$CODEX_FORK"
  REPO="$WORK_DIR"
  prepare_branch "0.169.0"

  assert_eq "$expected_head" "$(git -C "$WORK_DIR" rev-parse ws-keepalive)" "should fast-forward on same base"
}

test_prepare_branch_same_base_diverged_fails() {
  local dir="$TMP_ROOT/same-base-diverge"
  setup_repos "$dir"

  local other="$dir/other"
  git clone -q -b ws-keepalive "file://$ORIGIN_DIR" "$other"
  printf 'remote\n' >"$other/remote.txt"
  git -C "$other" add remote.txt
  git -C "$other" commit -q -m "Remote commit"
  git -C "$other" push -q origin ws-keepalive

  printf 'local\n' >"$WORK_DIR/local.txt"
  git -C "$WORK_DIR" add local.txt
  git -C "$WORK_DIR" commit -q -m "Local commit"
  local local_head
  local_head=$(git -C "$WORK_DIR" rev-parse ws-keepalive)

  # shellcheck source=/dev/null
  source "$CODEX_FORK"
  REPO="$WORK_DIR"
  if (prepare_branch "0.169.0") 2>/dev/null; then
    echo "expected prepare_branch to fail on diverged same-base branch" >&2
    return 1
  fi
  assert_eq "$local_head" "$(git -C "$WORK_DIR" rev-parse ws-keepalive)" "local HEAD must remain unchanged"
}

test_prepare_branch_local_newer_than_origin_skips_merge() {
  local dir="$TMP_ROOT/local-newer"
  setup_repos "$dir"

  # Rebase local onto shallow unrelated rust-v0.170.0 while origin stays on rust-v0.169.0.
  # shellcheck source=/dev/null
  source "$CODEX_FORK"
  REPO="$WORK_DIR"
  rebase_onto "0.170.0"
  local rebased_head
  rebased_head=$(git -C "$WORK_DIR" rev-parse ws-keepalive)

  # Verify histories are genuinely unrelated.
  if git -C "$WORK_DIR" merge-base ws-keepalive origin/ws-keepalive >/dev/null 2>&1; then
    echo "expected shallow histories to be unrelated" >&2
    return 1
  fi

  prepare_branch "0.170.0"
  assert_eq "$rebased_head" "$(git -C "$WORK_DIR" rev-parse ws-keepalive)" "should keep local rebased HEAD"
  assert_eq "0.170.0" "$(branch_base ws-keepalive)" "base tag should stay 0.170.0"
}

test_prepare_branch_origin_newer_than_local_resets_when_synced() {
  local dir="$TMP_ROOT/origin-newer-synced"
  setup_repos "$dir"

  local origin_head
  origin_head=$(push_origin_on_tag "$dir" "rust-v0.170.0" "Rebased on CI" "fork v2")

  # shellcheck source=/dev/null
  source "$CODEX_FORK"
  REPO="$WORK_DIR"
  prepare_branch "0.170.0"

  assert_eq "$origin_head" "$(git -C "$WORK_DIR" rev-parse ws-keepalive)" "should reset to newer origin/ws-keepalive"
  assert_eq "fork v2" "$(cat "$WORK_DIR/keep.txt")" "worktree should match origin/ws-keepalive"
}

test_prepare_branch_origin_newer_after_manual_fetch_uses_reflog() {
  local dir="$TMP_ROOT/origin-newer-prefetched"
  setup_repos "$dir"

  local origin_head
  origin_head=$(push_origin_on_tag "$dir" "rust-v0.170.0" "Rebased on CI" "fork v2")

  # User ran git fetch origin manually before invoking codex-fork.
  git -C "$WORK_DIR" fetch -q origin ws-keepalive

  # shellcheck source=/dev/null
  source "$CODEX_FORK"
  REPO="$WORK_DIR"
  prepare_branch "0.170.0"

  assert_eq "$origin_head" "$(git -C "$WORK_DIR" rev-parse ws-keepalive)" "should use reflog to confirm local was synced"
}

test_prepare_branch_origin_newer_with_unpushed_local_commits_fails() {
  local dir="$TMP_ROOT/origin-newer-unpushed"
  setup_repos "$dir"

  printf 'unpushed\n' >"$WORK_DIR/unpushed.txt"
  git -C "$WORK_DIR" add unpushed.txt
  git -C "$WORK_DIR" commit -q -m "Unpushed local commit"
  local local_head
  local_head=$(git -C "$WORK_DIR" rev-parse ws-keepalive)

  push_origin_on_tag "$dir" "rust-v0.170.0" "Rebased on CI" "fork v2" >/dev/null

  # shellcheck source=/dev/null
  source "$CODEX_FORK"
  REPO="$WORK_DIR"
  if (prepare_branch "0.170.0") 2>/dev/null; then
    echo "expected prepare_branch to fail when local has unpushed commits" >&2
    return 1
  fi
  assert_eq "$local_head" "$(git -C "$WORK_DIR" rev-parse ws-keepalive)" "unpushed local commit must not be lost"
}

test_prepare_branch_origin_newer_with_dirty_worktree_fails() {
  local dir="$TMP_ROOT/origin-newer-dirty"
  setup_repos "$dir"

  push_origin_on_tag "$dir" "rust-v0.170.0" "Rebased on CI" "fork v2" >/dev/null
  printf 'dirty edit\n' >"$WORK_DIR/keep.txt"
  local local_head
  local_head=$(git -C "$WORK_DIR" rev-parse ws-keepalive)

  # shellcheck source=/dev/null
  source "$CODEX_FORK"
  REPO="$WORK_DIR"
  if (prepare_branch "0.170.0") 2>/dev/null; then
    echo "expected prepare_branch to fail with dirty worktree" >&2
    return 1
  fi
  assert_eq "$local_head" "$(git -C "$WORK_DIR" rev-parse ws-keepalive)" "HEAD must not move"
  assert_eq "dirty edit" "$(cat "$WORK_DIR/keep.txt")" "dirty edit must not be wiped"
}

test_prepare_branch_origin_newer_with_untracked_collision_fails() {
  local dir="$TMP_ROOT/origin-newer-untracked-collision"
  setup_repos "$dir"

  # Origin on rust-v0.170.0 tracks notes.txt; local has an untracked notes.txt.
  local other="$dir/other-notes"
  git init -q -b ws-keepalive "$other"
  git -C "$other" remote add upstream "file://$UPSTREAM_DIR"
  git -C "$other" remote add origin "file://$ORIGIN_DIR"
  git -C "$other" fetch -q --depth 1 upstream tag "rust-v0.170.0"
  git -C "$other" checkout -q -B ws-keepalive "rust-v0.170.0"
  printf 'origin notes\n' >"$other/notes.txt"
  git -C "$other" add notes.txt
  git -C "$other" commit -q -m "Track notes.txt on origin"
  git -C "$other" push -q --force origin ws-keepalive

  printf 'local untracked notes\n' >"$WORK_DIR/notes.txt"
  local local_head
  local_head=$(git -C "$WORK_DIR" rev-parse ws-keepalive)

  # shellcheck source=/dev/null
  source "$CODEX_FORK"
  REPO="$WORK_DIR"
  if (prepare_branch "0.170.0") 2>/dev/null; then
    echo "expected prepare_branch to fail when untracked file would be overwritten" >&2
    return 1
  fi
  assert_eq "$local_head" "$(git -C "$WORK_DIR" rev-parse ws-keepalive)" "HEAD must stay on local commit"
  assert_eq "local untracked notes" "$(cat "$WORK_DIR/notes.txt")" "untracked file must not be overwritten"
}

test_prepare_branch_missing_base_tag_fails() {
  local dir="$TMP_ROOT/missing-tag"
  setup_repos "$dir"

  # Push an orphan branch without any rust-v* tag to origin.
  local other="$dir/orphan"
  git init -q -b ws-keepalive "$other"
  printf 'orphan\n' >"$other/keep.txt"
  git -C "$other" add keep.txt
  git -C "$other" commit -q -m "Untagged commit"
  git -C "$other" remote add origin "file://$ORIGIN_DIR"
  git -C "$other" push -q --force origin ws-keepalive

  # shellcheck source=/dev/null
  source "$CODEX_FORK"
  REPO="$WORK_DIR"
  if (prepare_branch "0.170.0") 2>/dev/null; then
    echo "expected prepare_branch to fail when origin has no rust-v* base tag" >&2
    return 1
  fi
}

test_rebase_onto_squashes_superseded_commits_avoiding_ghost_conflict() {
  local dir="$TMP_ROOT/squash-no-ghost"
  setup_repos "$dir"

  # Commit 1 edits conflict.txt (which rust-v0.170.0 also modifies) AND keep.txt.
  printf 'fork conflict edit\n' >"$WORK_DIR/conflict.txt"
  printf 'fork final\n' >"$WORK_DIR/keep.txt"
  git -C "$WORK_DIR" add conflict.txt keep.txt
  git -C "$WORK_DIR" commit -q -m "Touch conflicting file"

  # Commit 2 reverts conflict.txt back to rust-v0.169.0's version.
  git -C "$WORK_DIR" checkout -q "rust-v0.169.0" -- conflict.txt
  git -C "$WORK_DIR" commit -q -m "Revert conflicting file"

  # shellcheck source=/dev/null
  source "$CODEX_FORK"
  REPO="$WORK_DIR"
  rebase_onto "0.170.0"

  assert_eq "0.170.0" "$(branch_base ws-keepalive)" "should be rebased onto 0.170.0"
  assert_eq "1" "$(git -C "$WORK_DIR" rev-list --count rust-v0.170.0..ws-keepalive)" "net diff should be 1 commit"
  assert_eq "upstream v2" "$(cat "$WORK_DIR/conflict.txt")" "upstream change should survive without conflict"
  assert_eq "fork final" "$(cat "$WORK_DIR/keep.txt")" "net fork change should apply"
}

test_rebase_onto_single_commit_cherry_picks_directly() {
  local dir="$TMP_ROOT/single-commit"
  setup_repos "$dir"

  # shellcheck source=/dev/null
  source "$CODEX_FORK"
  REPO="$WORK_DIR"
  rebase_onto "0.170.0"

  assert_eq "0.170.0" "$(branch_base ws-keepalive)" "should be rebased onto 0.170.0"
  assert_eq "1" "$(git -C "$WORK_DIR" rev-list --count rust-v0.170.0..ws-keepalive)" "should remain 1 commit"
  assert_eq "Fork keepalive patch" "$(git -C "$WORK_DIR" log -1 --format=%s ws-keepalive)" "single commit message should be preserved directly"
}

test_rebase_onto_conflict_aborts_and_restores_old_head() {
  local dir="$TMP_ROOT/conflict-restore"
  setup_repos "$dir"

  printf 'incompatible fork edit\n' >"$WORK_DIR/conflict.txt"
  git -C "$WORK_DIR" add conflict.txt
  git -C "$WORK_DIR" commit -q -m "Conflicting fork edit"
  local old_head
  old_head=$(git -C "$WORK_DIR" rev-parse ws-keepalive)

  # shellcheck source=/dev/null
  source "$CODEX_FORK"
  REPO="$WORK_DIR"
  if (rebase_onto "0.170.0") 2>/dev/null; then
    echo "expected rebase_onto to fail on real conflict" >&2
    return 1
  fi

  assert_eq "$old_head" "$(git -C "$WORK_DIR" rev-parse ws-keepalive)" "old HEAD should be restored"
  if git -C "$WORK_DIR" rev-parse --verify -q CHERRY_PICK_HEAD >/dev/null 2>&1; then
    echo "expected cherry-pick state to be aborted cleanly" >&2
    return 1
  fi
}

test_rebase_onto_zero_net_diff_moves_to_new_tag() {
  local dir="$TMP_ROOT/zero-net-diff"
  setup_repos "$dir"

  # Revert the fork commit so net tree == rust-v0.169.0^{tree}.
  git -C "$WORK_DIR" checkout -q "rust-v0.169.0" -- keep.txt
  git -C "$WORK_DIR" commit -q -m "Revert fork change"

  # shellcheck source=/dev/null
  source "$CODEX_FORK"
  REPO="$WORK_DIR"
  rebase_onto "0.170.0"

  assert_eq "0.170.0" "$(branch_base ws-keepalive)" "should move to 0.170.0"
  assert_eq "0" "$(git -C "$WORK_DIR" rev-list --count rust-v0.170.0..ws-keepalive)" "zero net diff should leave 0 commits ahead"
}

run_test test_version_cmp
run_test test_prepare_branch_same_base_fast_forwards
run_test test_prepare_branch_same_base_diverged_fails
run_test test_prepare_branch_local_newer_than_origin_skips_merge
run_test test_prepare_branch_origin_newer_than_local_resets_when_synced
run_test test_prepare_branch_origin_newer_after_manual_fetch_uses_reflog
run_test test_prepare_branch_origin_newer_with_unpushed_local_commits_fails
run_test test_prepare_branch_origin_newer_with_dirty_worktree_fails
run_test test_prepare_branch_origin_newer_with_untracked_collision_fails
run_test test_prepare_branch_missing_base_tag_fails
run_test test_rebase_onto_squashes_superseded_commits_avoiding_ghost_conflict
run_test test_rebase_onto_single_commit_cherry_picks_directly
run_test test_rebase_onto_conflict_aborts_and_restores_old_head
run_test test_rebase_onto_zero_net_diff_moves_to_new_tag

echo "Summary: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
